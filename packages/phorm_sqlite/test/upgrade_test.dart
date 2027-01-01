import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart';
import 'package:phorm_sqlite/phorm_sqlite.dart';

/// Opening a database of an older version of the app, and opening one whose
/// creation or upgrade was cut short. Everything runs on real files.
void main() {
  late Directory dir;
  late String path;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('phorm_upgrade_');
    path = join(dir.path, 'app.db');
  });
  tearDown(() => dir.delete(recursive: true));

  DB open(List<Table> tables, {int? version, bool auto = false, String? at}) =>
      version == null
      ? DB.autoVersion(
          databaseName: at ?? path,
          tables: tables,
          autoMigrate: auto,
          logger: null,
        )
      : DB(
          databaseName: at ?? path,
          version: version,
          tables: tables,
          autoMigrate: auto,
          logger: null,
        );

  /// Opens, runs [body] and closes again, as one run of the app does.
  Future<R> session<R>(DB db, Future<R> Function(Database raw) body) async {
    try {
      return await body(await db.database.timeout(const Duration(seconds: 5)));
    } finally {
      await db.close();
    }
  }

  Future<List<String>> columns(Database raw, String table) async => [
    for (final c in await raw.rawQuery('PRAGMA table_info($table)'))
      c['name']! as String,
  ];

  /// Version 1 of the app, with a user who has two posts.
  Future<void> oldApp() => session(
    open([_users(), _posts()], version: 1),
    (raw) async {
      await raw.insert('users', {'id': 1, 'name': 'Ann'});
      await raw.insert('posts', {'id': 1, 'user_id': 1});
      await raw.insert('posts', {'id': 2, 'user_id': 1});
    },
  );

  const usersV2 =
      'CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT); '
      'CREATE INDEX IF NOT EXISTS users_email_idx ON users(email)';

  group(
    'The schema is that of the current model, as the generator makes it:',
    () {
      Table<_Row> users() => _users(usersV2)
          .migrate()
          .addColumn(name: 'email', type: 'TEXT', version: 2)
          .createIndex(
            name: 'users_email_idx',
            columns: ['email'],
            version: 2,
          )
          .build();

      test('a new install opens', () async {
        await session(open([users()]), (raw) async {
          expect(await columns(raw, 'users'), ['id', 'name', 'email']);
          expect(await raw.getVersion(), 2);
        });
      });

      test('an upgrade adds the column before its index', () async {
        await oldApp();
        await session(open([users(), _posts()]), (raw) async {
          expect(await columns(raw, 'users'), ['id', 'name', 'email']);
          expect(await raw.query('users'), hasLength(1));
          expect(await raw.query('posts'), hasLength(2));
        });
      });

      test('a column autoMigrate has already added is no obstacle', () async {
        await oldApp();
        await session(
          open([_users(usersV2), _posts()], version: 1, auto: true),
          (raw) async => expect(await columns(raw, 'users'), contains('email')),
        );
        await session(
          open([users(), _posts()]),
          (raw) async => expect(await raw.getVersion(), 2),
        );
      });

      test('a new install opens after a rename', () async {
        final renamed =
            _users('CREATE TABLE users (id INTEGER PRIMARY KEY, full TEXT)')
                .migrate()
                .renameColumn(oldName: 'name', newName: 'full', version: 2)
                .build();
        await session(
          open([renamed]),
          (raw) async => expect(await columns(raw, 'users'), ['id', 'full']),
        );
      });

      test('a different index of the same name is still an error', () async {
        await oldApp();
        final table = _users()
            .migrate()
            .createIndex(name: 'i', columns: ['name'], version: 2)
            .createIndex(name: 'i', columns: ['id'], version: 3)
            .build();
        await expectLater(
          session(open([table, _posts()]), (_) async {}),
          throwsA(isA<Exception>()),
        );
      });
    },
  );

  test(
    'a new install skips moving data out of a column it never had',
    () async {
      final users =
          _users('CREATE TABLE users (id INTEGER PRIMARY KEY, full TEXT)')
              .migrate()
              .addColumn(name: 'full', type: 'TEXT', version: 2)
              .custom(
                description: 'Move name to full',
                version: 2,
                migrate: (db, t) => db.execute('UPDATE users SET full = name'),
              )
              .raw('ALTER TABLE users DROP COLUMN name', version: 3)
              .build();
      await session(
        open([users]),
        (raw) async => expect(await columns(raw, 'users'), ['id', 'full']),
      );
      // The same migrations do move the data of an existing user.
      final other = join(dir.path, 'other.db');
      await session(
        open([_users()], version: 1, at: other),
        (raw) => raw.insert('users', {'id': 1, 'name': 'Ann'}),
      );
      await session(
        open([users], at: other),
        (raw) async => expect(await raw.query('users'), [
          {'id': 1, 'full': 'Ann'},
        ]),
      );
    },
  );

  test('a mistake in a migration is not skipped on a new install', () async {
    final users = _users()
        .migrate()
        .raw('UPDATE users SET nmae = 1', version: 2)
        .build();
    await expectLater(
      session(open([users]), (_) async {}),
      throwsA(isA<Exception>()),
    );
  });

  test('two migrations that look the same both run', () async {
    final base = _users();
    TableMigration<_Row> insert(int id) => TableMigration<_Row>(
      table: base,
      targetVersion: 2,
      description: 'Add a user',
      migrate: (db, t) => db.insert('users', {'id': id}),
    );
    final users = Table<_Row>(
      name: base.name,
      schema: base.schema,
      type: _Row,
      fromJson: _Row.new,
      timestamps: false,
      migrations: [insert(1), insert(2)],
    );
    await session(
      open([users]),
      (raw) async => expect(await raw.query('users'), hasLength(2)),
    );
  });

  test('opened from two places at once, it is upgraded once', () async {
    await oldApp();
    DB db() => open([
      _users()
          .migrate()
          .custom(
            description: 'Slow',
            version: 2,
            migrate: (db, t) async {
              await db.insert('users', {'name': 'Bob'});
              await Future<void>.delayed(const Duration(milliseconds: 200));
            },
          )
          .build(),
      _posts(),
    ]);
    await Future.wait([
      for (var i = 0; i < 3; i++)
        session(
          db(),
          (raw) async => expect(await raw.query('users'), hasLength(2)),
        ),
    ]);
  });

  test('migrate() keeps the fast row reader of the table', () {
    _Row Function(List<Object?>) bind(Map<String, int> columns) =>
        (row) => _Row({});
    final table = Table<_Row>(
      name: 't',
      schema: 'CREATE TABLE t (id INTEGER)',
      type: _Row,
      fromJson: _Row.new,
      timestamps: false,
      rowBinder: bind,
    );
    expect(table.migrate().build().rowBinder, same(table.rowBinder));
  });

  group('Upgrades', () {
    Table<_Row> evolved() => _users()
        .migrate()
        .addColumn(name: 'email', type: 'TEXT', version: 2)
        .custom(
          description: 'Fill email',
          version: 3,
          migrate: (db, t) =>
              db.execute("UPDATE users SET email = lower(name) || '@x.y'"),
        )
        .renameColumn(oldName: 'name', newName: 'full_name', version: 4)
        .createIndex(
          name: 'u_email',
          columns: ['email'],
          version: 5,
          unique: true,
        )
        .build();

    for (var from = 1; from <= 5; from++) {
      test('from version $from lead to the same database, data kept', () async {
        // The app as it was in version [from].
        final all = evolved();
        final then = Table<_Row>(
          name: all.name,
          schema: all.schema,
          type: all.type,
          fromJson: all.fromJson,
          timestamps: false,
          columns: all.columns,
          migrations: [
            for (final m in all.migrations)
              if (m.targetVersion <= from) m,
          ],
        );
        await session(open([then, _posts()], version: from), (raw) async {
          final name = from >= 4 ? 'full_name' : 'name';
          await raw.insert('users', {
            'id': 1,
            name: 'Ann',
            if (from >= 3) 'email': 'ann@x.y',
          });
          await raw.insert('posts', {'id': 1, 'user_id': 1});
        });

        for (var run = 0; run < 2; run++) {
          await session(open([evolved(), _posts()]), (raw) async {
            expect(await raw.getVersion(), 5);
            expect(await raw.query('users'), [
              {'id': 1, 'full_name': 'Ann', 'email': 'ann@x.y'},
            ]);
            expect(await raw.query('posts'), hasLength(1));
            expect(await raw.query('__phorm_migrations'), hasLength(4));
          });
        }
      });
    }

    test('that fail change nothing, and succeed once corrected', () async {
      await oldApp();
      Table<_Row> users({required bool broken}) => _users()
          .migrate()
          .addColumn(name: 'email', type: 'TEXT', version: 2)
          .custom(
            description: 'Fill',
            version: 3,
            migrate: (db, t) async {
              await db.execute("UPDATE users SET name = 'changed'");
              if (broken) throw StateError('broken migration');
            },
          )
          .build();
      // A table new in this version must not be left behind either.
      final extra = _table('extra', 'CREATE TABLE extra (id INTEGER)');

      await expectLater(
        session(open([users(broken: true), _posts(), extra]), (_) async {}),
        throwsStateError,
      );
      await session(open([_users(), _posts()], version: 1), (raw) async {
        expect(await raw.getVersion(), 1);
        expect(await columns(raw, 'users'), ['id', 'name']);
        expect((await raw.query('users')).single['name'], 'Ann');
        expect(await columns(raw, 'extra'), isEmpty);
      });
      await session(
        open([users(broken: false), _posts(), extra]),
        (raw) async {
          expect(await raw.getVersion(), 3);
          expect((await raw.query('users')).single['name'], 'changed');
        },
      );
    });

    test('may fill a join table that is new in the same version', () async {
      await oldApp();
      final users =
          _users(
                'CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT); '
                'CREATE TABLE IF NOT EXISTS user_tags (user_id INTEGER, tag TEXT)',
              )
              .migrate()
              .custom(
                description: 'Tag',
                version: 2,
                migrate: (db, t) => db.execute(
                  "INSERT INTO user_tags SELECT id, 'old' FROM users",
                ),
              )
              .build();
      await session(
        open([users, _posts()]),
        (raw) async => expect(await raw.query('user_tags'), hasLength(1)),
      );
    });
  });

  group('Rebuilding a table that others refer to', () {
    Future<void> rebuild(PhormDatabaseExecutor db, {String where = '1'}) async {
      await db.execute('CREATE TABLE users_new (id INTEGER PRIMARY KEY)');
      await db.execute(
        'INSERT INTO users_new SELECT id FROM users WHERE $where',
      );
      await db.execute('DROP TABLE users');
      await db.execute('ALTER TABLE users_new RENAME TO users');
    }

    test('keeps the rows of the others', () async {
      await oldApp();
      final users = _users()
          .migrate()
          .custom(
            description: 'Drop name',
            version: 2,
            migrate: (db, t) => rebuild(db),
          )
          .build();
      await session(open([users, _posts()]), (raw) async {
        expect(await columns(raw, 'users'), ['id']);
        expect(await raw.query('posts'), hasLength(2));
        // Foreign keys are on again.
        await raw.delete('users');
        expect(await raw.query('posts'), isEmpty);
      });
    });

    test(
      'is refused and undone when it leaves rows without a parent',
      () async {
        await oldApp();
        final users = _users()
            .migrate()
            .custom(
              description: 'Lose users',
              version: 2,
              migrate: (db, t) => rebuild(db, where: '0'),
            )
            .build();
        await expectLater(
          session(open([users, _posts()]), (_) async {}),
          throwsA(isA<StateError>()),
        );
        await session(open([_users(), _posts()], version: 1), (raw) async {
          expect(await raw.query('users'), hasLength(1));
          expect(await raw.query('posts'), hasLength(2));
        });
      },
    );

    test('a plain DELETE in a migration still cascades', () async {
      await oldApp();
      final users = _users()
          .migrate()
          .custom(
            description: 'Delete',
            version: 2,
            migrate: (db, t) => db.execute('DELETE FROM users'),
          )
          .build();
      await session(
        open([users, _posts()]),
        (raw) async => expect(await raw.query('posts'), isEmpty),
      );
    });
  });

  group('The app is killed', () {
    /// What is on the disk right now: what a killed process leaves behind.
    Future<String> snapshot(String name) async {
      final to = join(dir.path, name);
      for (final suffix in ['', '-journal', '-wal']) {
        final file = File('$path$suffix');
        if (file.existsSync()) await file.copy('$to$suffix');
      }
      return to;
    }

    test('at every step of an upgrade: the next start completes it', () async {
      await oldApp();
      final left = <String>[];
      Table<_Row> users({required bool record}) {
        var builder = _users().migrate();
        for (var v = 2; v <= 4; v++) {
          builder = builder
              .addColumn(name: 'c$v', type: 'TEXT', version: v)
              .custom(
                description: 'Fill c$v',
                version: v,
                migrate: (db, t) async {
                  await db.execute("UPDATE users SET c$v = 'v$v'");
                  // Enough to make SQLite write to the file before the commit.
                  await db.execute('''
                    WITH RECURSIVE n(i) AS (
                      SELECT $v * 100000 UNION ALL
                      SELECT i + 1 FROM n WHERE i < $v * 100000 + 20000)
                    INSERT INTO users (id, name) SELECT i, hex(randomblob(100))
                    FROM n''');
                  if (record) left.add(await snapshot('killed_$v.db'));
                },
              );
        }
        return builder.build();
      }

      await session(
        open([users(record: true), _posts()]),
        (raw) async => left.add(await snapshot('killed_after.db')),
      );
      expect(left, hasLength(4));

      for (final copy in left) {
        await session(
          open([users(record: false), _posts()], at: copy),
          (raw) async {
            expect(await raw.getVersion(), 4);
            expect(
              (await raw.query('users', where: 'id = 1')).single,
              {'id': 1, 'name': 'Ann', 'c2': 'v2', 'c3': 'v3', 'c4': 'v4'},
            );
            final n = await raw.rawQuery('SELECT count(*) AS n FROM users');
            expect(n.single['n'], 1 + 3 * 20001);
            expect(await raw.query('posts'), hasLength(2));
            final ok = await raw.rawQuery('PRAGMA integrity_check');
            expect(ok.single.values.single, 'ok');
          },
        );
      }
    });

    test('a first start that failed half-way is no obstacle', () async {
      final broken = _table('posts', 'CREATE TABLE posts (id INTEGER,,)');
      await expectLater(
        session(open([_users(), broken], version: 1), (_) async {}),
        throwsA(isA<Exception>()),
      );
      await session(open([_users(), _posts()], version: 1), (raw) async {
        expect(await raw.getVersion(), 1);
        expect(await columns(raw, 'posts'), isNotEmpty);
      });
    });

    test('what an older phorm left half-created is completed', () async {
      // It created the tables one by one and wrote the version at the end.
      final raw = await Database.open(path);
      await raw.execute(
        'CREATE TABLE __phorm_migrations (id INTEGER PRIMARY KEY AUTOINCREMENT, '
        'table_name TEXT NOT NULL, migration_version INTEGER NOT NULL, '
        'migration_hash TEXT NOT NULL, description TEXT, applied_at TEXT NOT NULL)',
      );
      await raw.execute(
        'CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)',
      );
      await raw.close();

      await session(open([_users(), _posts()], version: 1), (raw) async {
        expect(await raw.getVersion(), 1);
        expect(await columns(raw, 'posts'), isNotEmpty);
      });
    });
  });

  test('an older app refuses a newer database and leaves it alone', () async {
    await session(
      open([_users(), _posts()], version: 3),
      (raw) => raw.insert('users', {'id': 1, 'name': 'Ann'}),
    );
    await expectLater(
      session(open([_users(), _posts()], version: 2), (_) async {}),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', contains('3')),
      ),
    );
    await session(
      open([_users(), _posts()], version: 3),
      (raw) async => expect(await raw.query('users'), hasLength(1)),
    );
  });

  test('the version of a file is read by an absolute path too', () async {
    await oldApp();
    final db = open([_users()], version: 1);
    expect(await db.getCurrentFileVersion(), 1);
    await db.close();
  });

  group('Schemas with awkward names:', () {
    test('a column called "end" does not swallow the table', () async {
      final events = _table(
        'events',
        'CREATE TABLE events (id INTEGER, start TEXT, end TEXT); '
            'CREATE INDEX events_end ON events("end")',
      );
      await session(
        open([events], version: 1),
        (raw) async =>
            expect(await columns(raw, 'events'), ['id', 'start', 'end']),
      );
    });

    test('a semicolon in a default, and a CASE in a trigger', () async {
      final t = _table('t', '''
        CREATE TABLE t (id INTEGER, sep TEXT DEFAULT ';', kind TEXT);
        -- one; comment
        CREATE TRIGGER t_kind AFTER INSERT ON t BEGIN
          UPDATE t SET kind = CASE WHEN id > 1 THEN 'big' ELSE 'small' END
            WHERE id = NEW.id;
          UPDATE t SET kind = kind || '!' WHERE id = NEW.id;
        END;
        CREATE INDEX t_kind_idx ON t(kind);
      ''');
      await session(open([t], version: 1), (raw) async {
        await raw.insert('t', {'id': 2});
        expect(await raw.query('t'), [
          {'id': 2, 'sep': ';', 'kind': 'big!'},
        ]);
        final index = await raw.query(
          'sqlite_master',
          where: "name = 't_kind_idx'",
        );
        expect(index, hasLength(1));
      });
    });

    test('autoMigrate adds checked, unique_code and check_in', () async {
      Table<_Row> t(String more) =>
          _table('t', 'CREATE TABLE t (id INTEGER PRIMARY KEY$more)');
      await session(
        open([t('')], version: 1),
        (raw) => raw.insert('t', {'id': 1}),
      );
      await session(
        open(
          [t(', checked INTEGER, unique_code TEXT, check_in TEXT')],
          version: 1,
          auto: true,
        ),
        (raw) async => expect(
          await columns(raw, 't'),
          ['id', 'checked', 'unique_code', 'check_in'],
        ),
      );
    });

    test('autoMigrate skips what SQLite cannot add, and opens', () async {
      Table<_Row> t(String more) =>
          _table('t', 'CREATE TABLE t (id INTEGER PRIMARY KEY$more)');
      await session(
        open([t('')], version: 1),
        (raw) => raw.insert('t', {'id': 1}),
      );
      await session(
        open(
          [
            _table(
              't',
              'CREATE TABLE t (id INTEGER PRIMARY KEY, '
                  'made TEXT DEFAULT CURRENT_TIMESTAMP, note TEXT); '
                  'CREATE INDEX t_made ON t(made)',
            ),
          ],
          version: 1,
          auto: true,
        ),
        (raw) async => expect(await columns(raw, 't'), ['id', 'note']),
      );
    });
  });
}

Table<_Row> _table(String name, String schema) => Table<_Row>(
  type: _Row,
  name: name,
  schema: schema,
  timestamps: false,
  fromJson: _Row.new,
);

Table<_Row> _users([
  String schema = 'CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)',
]) => _table('users', schema);

Table<_Row> _posts() => _table(
  'posts',
  'CREATE TABLE posts (id INTEGER PRIMARY KEY, '
      'user_id INTEGER REFERENCES users(id) ON DELETE CASCADE)',
);

class _Row extends Model {
  _Row(this.json);

  final Map<String, dynamic> json;

  @override
  Map<String, dynamic> toJson() => json;
}
