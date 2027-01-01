import 'package:flutter_test/flutter_test.dart';
import 'package:phorm_sqlite/phorm_sqlite.dart';

/// Upserting a parent used to run `INSERT OR REPLACE`, which deletes the row
/// first and cascades into its children. These tests keep that from returning.
void main() {
  late DB db;
  late PhormCore<_User> users;
  late PhormCore<_Tag> tags;

  setUp(() async {
    db = DB(
      databaseName: ':memory:',
      version: 1,
      singleInstance: false,
      tables: [
        Table<_User>(
          type: _User,
          name: 'users',
          schema: '''
            CREATE TABLE users (
              id TEXT PRIMARY KEY,
              name TEXT CHECK (name <> 'bad'),
              email TEXT UNIQUE,
              note TEXT,
              created_at TEXT, updated_at TEXT, deleted_at TEXT
            )''',
          fromJson: _User.fromJson,
          paranoid: true,
          columns: const ['id', 'name', 'email', 'note'],
        ),
        Table<_Post>(
          type: _Post,
          name: 'posts',
          schema: '''
            CREATE TABLE posts (
              id INTEGER PRIMARY KEY,
              user_id TEXT REFERENCES users(id) ON DELETE CASCADE
            )''',
          fromJson: _Post.fromJson,
          timestamps: false,
          columns: const ['id', 'user_id'],
        ),
        Table<_Tag>(
          type: _Tag,
          name: 'tags',
          schema:
              'CREATE TABLE tags (id INTEGER PRIMARY KEY AUTOINCREMENT, '
              '"order" TEXT, created_at TEXT, updated_at TEXT)',
          fromJson: _Tag.fromJson,
          columns: const ['id', 'order'],
        ),
      ],
    );
    users = db.service<_User>();
    tags = db.service<_Tag>();

    final raw = await db.database;
    await raw.insert('users', {
      'id': 'u1',
      'name': 'John',
      'email': 'john@x.y',
      'note': 'keep me',
      'created_at': '2020-01-01T00:00:00.000Z',
      'updated_at': '2020-01-01T00:00:00.000Z',
    });
    await raw.insert('posts', {'id': 1, 'user_id': 'u1'});
    await raw.insert('posts', {'id': 2, 'user_id': 'u1'});
  });

  tearDown(() => db.close());

  Future<List<Map<String, Object?>>> rows(String table) async =>
      (await db.database).query(table, orderBy: 'id');

  // Every guarantee holds for one item and for a batch alike.
  final ways = <String, Future<void> Function(_User)>{
    'upsert': (u) => users.upsert(u),
    'upsertBatch': (u) => users.upsertBatch([u]),
  };
  for (final MapEntry(key: name, value: upsert) in ways.entries) {
    group(name, () {
      test('keeps the related rows of an existing parent', () async {
        await upsert(_User('u1', 'Johnny'));
        expect((await rows('users')).single['name'], 'Johnny');
        expect(await rows('posts'), hasLength(2));
      });

      test('inserts a new row with both stamps', () async {
        await upsert(_User('u2', 'Ann'));
        final row = (await rows('users')).last;
        expect(row['name'], 'Ann');
        expect(row['created_at'], isNotNull);
        expect(row['updated_at'], isNotNull);
      });

      test('keeps created_at and columns the item does not carry', () async {
        await upsert(_User('u1', 'Johnny'));
        final row = (await rows('users')).single;
        expect(row['created_at'], '2020-01-01T00:00:00.000Z');
        expect(row['updated_at'], isNot('2020-01-01T00:00:00.000Z'));
        expect(row['note'], 'keep me');
      });

      test('restores a soft-deleted record', () async {
        await users.delete('u1');
        expect(await users.readOne('u1'), isNull);
        await upsert(_User('u1', 'Johnny'));
        expect((await users.readOne('u1'))?.name, 'Johnny');
      });

      test('a unique value already taken throws and deletes nothing', () async {
        await expectLater(
          upsert(_User('u2', 'Ann', email: 'john@x.y')),
          throwsA(isA<Exception>()),
        );
        expect((await rows('users')).single['id'], 'u1');
        expect(await rows('posts'), hasLength(2));
      });
    });
  }

  test('a large batch updates and inserts, keeping related rows', () async {
    await users.upsertBatch([
      for (var i = 1; i <= 500; i++) _User('u$i', 'n$i'),
    ]);
    expect(await rows('users'), hasLength(500));
    expect(await rows('posts'), hasLength(2));
  });

  test('items with different columns go into one batch', () async {
    await users.upsertBatch([
      _User('u1', 'Johnny'),
      _User('u2', 'Ann', email: 'ann@x.y'),
      _User('u3', 'Bob'),
    ]);
    expect(
      [for (final r in await rows('users')) (r['name'], r['email'])],
      [('Johnny', 'john@x.y'), ('Ann', 'ann@x.y'), ('Bob', null)],
    );
  });

  test('a batch that fails half-way writes nothing', () async {
    await expectLater(
      users.upsertBatch([_User('u1', 'Changed'), _User('u2', 'bad')]),
      throwsA(isA<Exception>()),
    );
    expect((await rows('users')).single['name'], 'John');
  });

  test('an autoincrement key is assigned, and a reserved word works', () async {
    await tags.upsert(_Tag(null, 'a'));
    await tags.upsertBatch([_Tag(null, 'b'), _Tag(1, 'c')]);
    expect(
      [for (final r in await rows('tags')) (r['id'], r['order'])],
      [
        (1, 'c'),
        (2, 'b'),
      ],
    );
  });

  test('upsert inside a transaction rolls back with it', () async {
    await expectLater(
      db.transaction((txn) async {
        await users.upsert(_User('u1', 'Johnny'), executor: txn);
        throw StateError('abort');
      }),
      throwsStateError,
    );
    expect((await rows('users')).single['name'], 'John');
  });

  test('watchers hear about an upsert', () async {
    final names = users.watchOne('u1').map((u) => u?.name);
    final heard = expectLater(names, emitsInOrder(['John', 'Johnny']));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await users.upsert(_User('u1', 'Johnny'));
    await heard;
  });
}

class _User extends Model {
  _User(this.id, this.name, {this.email});

  factory _User.fromJson(Map<String, dynamic> json) => _User(
    json['id'] as String,
    json['name'] as String,
    email: json['email'] as String?,
  );

  final String id;
  final String name;
  final String? email;

  @override
  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    if (email != null) 'email': email,
  };
}

class _Post extends Model {
  _Post(this.id);

  factory _Post.fromJson(Map<String, dynamic> json) => _Post(json['id'] as int);

  final int id;

  @override
  Map<String, dynamic> toJson() => {'id': id};
}

class _Tag extends Model {
  _Tag(this.id, this.order);

  factory _Tag.fromJson(Map<String, dynamic> json) =>
      _Tag(json['id'] as int?, json['order'] as String);

  final int? id;
  final String order;

  @override
  Map<String, dynamic> toJson() => {'id': id, 'order': order};
}
