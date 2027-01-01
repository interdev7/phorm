import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:phorm_sqlite/phorm_sqlite.dart';

/// Two transactions of different screens used to share one: the second took
/// the first for its parent, reported success and was lost with its rollback.
void main() {
  late Database db;

  setUp(() async {
    db = await Database.open(':memory:');
    await db.execute('CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)');
  });
  tearDown(() => db.close());

  Future<void> pause([int ms = 20]) =>
      Future<void>.delayed(Duration(milliseconds: ms));

  Future<List<Object?>> ids() async => [
    for (final r in await db.query('t', orderBy: 'id')) r['id'],
  ];

  /// A transaction that writes [id], stays open for a while and rolls back.
  Future<void> failing(int id) => expectLater(
    db.transaction((txn) async {
      await txn.insert('t', {'id': id});
      await pause(40);
      throw StateError('rolled back');
    }),
    throwsStateError,
  );

  group('What is not part of a transaction survives its rollback:', () {
    final writes = <String, Future<Object?> Function()>{
      'another transaction': () =>
          db.transaction((txn) => txn.insert('t', {'id': 2})),
      'a single insert': () => db.insert('t', {'id': 2}),
      'a raw statement': () => db.execute('INSERT INTO t (id) VALUES (2)'),
      'a batch': () =>
          (db.batch()..insert('t', {'id': 2})).commit(noResult: true),
      'a batch with results': () =>
          (db.batch()..insert('t', {'id': 2})).commit(),
    };
    for (final MapEntry(key: name, value: write) in writes.entries) {
      for (final gap in [0, 10]) {
        test('$name, $gap ms later', () async {
          final first = failing(1);
          if (gap > 0) await pause(gap);
          await write();
          await first;
          expect(await ids(), [2]);
        });
      }
    }
  });

  test('a query from outside does not see what is not committed', () async {
    final first = failing(1);
    await pause(10);
    expect(await ids(), isEmpty);
    await first;
  });

  test('transactions run in the order they came', () async {
    final log = <String>[];
    await Future.wait([
      for (var i = 0; i < 5; i++)
        db.transaction((txn) async {
          log.add('$i in');
          await pause(5 - i);
          log.add('$i out');
        }),
    ]);
    expect(log, [
      for (var i = 0; i < 5; i++) ...['$i in', '$i out'],
    ]);
  });

  test(
    'a call without the executor is still part of its transaction',
    () async {
      await expectLater(
        db.transaction((txn) async {
          await db.insert('t', {'id': 1});
          await (db.batch()..insert('t', {'id': 2})).commit(noResult: true);
          expect(await ids(), [1, 2]);
          throw StateError('abort');
        }),
        throwsStateError,
      );
      expect(await ids(), isEmpty);
    },
  );

  test('nested transactions side by side do not mix', () async {
    await db.transaction((txn) async {
      await Future.wait([
        failing(1),
        db.transaction((inner) => inner.insert('t', {'id': 2})),
        // And the statements of the outer one are kept out of them.
        txn.insert('t', {'id': 3}),
      ]);
    });
    expect(await ids(), [2, 3]);
  });

  test('the outer executor works inside a nested transaction', () async {
    await db.transaction((txn) async {
      await expectLater(
        db.transaction((inner) async {
          await txn.insert('t', {'id': 1});
          throw StateError('inner');
        }),
        throwsStateError,
      );
      await txn.insert('t', {'id': 2});
    });
    expect(await ids(), [2]);
  });

  test('a nested transaction nobody awaits is finished first', () async {
    await db.transaction((txn) async {
      unawaited(
        db.transaction((inner) async {
          await inner.insert('t', {'id': 1});
          await pause();
          await inner.insert('t', {'id': 2});
        }),
      );
      await txn.query('t');
    });
    expect(await ids(), [1, 2]);
  });

  test('what a transaction leaves running later stands on its own', () async {
    late Future<void> later;
    await db.transaction((txn) async {
      later = pause().then((_) async {
        await txn.insert('t', {'id': 1});
        await db.transaction((own) => own.insert('t', {'id': 2}));
      });
    });
    final other = failing(9);
    await later;
    await other;
    expect(await ids(), [1, 2]);
  });

  test('hundreds at once: exactly the successful ones remain', () async {
    Future<void> one(int i) async {
      await pause(i % 7);
      if (i % 4 == 0) {
        await db.insert('t', {'id': i});
        return;
      }
      try {
        await db.transaction((txn) async {
          await txn.insert('t', {'id': i});
          if (i % 4 == 1) {
            await db.transaction((n) => n.insert('t', {'id': 1000 + i}));
          }
          if (i % 4 == 2) throw const _Abort();
        });
      } on _Abort {
        // Every fourth one fails on purpose.
      }
    }

    await Future.wait([for (var i = 1; i <= 400; i++) one(i)]);
    expect(await ids(), [
      for (var i = 1; i <= 400; i++)
        if (i % 4 != 2) i,
      for (var i = 1; i <= 400; i++)
        if (i % 4 == 1) 1000 + i,
    ]);
  });

  test('inserts at the same time each get their own row id', () async {
    final got = await Future.wait([
      for (var i = 1; i <= 50; i++) db.insert('t', {'v': '$i'}),
    ]);
    final rows = await db.query('t');
    expect(
      {for (final r in rows) r['v']: r['id']},
      {
        for (var i = 1; i <= 50; i++) '$i': got[i - 1],
      },
    );
  });

  group('Through DB and a service:', () {
    late DB manager;
    late PhormCore<_Row> service;

    setUp(() {
      manager = DB(
        databaseName: ':memory:',
        version: 1,
        singleInstance: false,
        tables: [
          Table<_Row>(
            type: _Row,
            name: 'r',
            schema:
                "CREATE TABLE r (id INTEGER PRIMARY KEY, v TEXT CHECK (v <> 'bad'))",
            timestamps: false,
            fromJson: (json) => _Row(json['id'] as int, json['v'] as String),
            columns: const ['id', 'v'],
          ),
        ],
      );
      service = manager.service<_Row>();
    });
    tearDown(() => manager.close());

    test('a rollback in the queue is not news, a commit is', () async {
      await service.count();
      final news = <String>[];
      final sub = manager.changeStream.listen(news.add);

      Future<void> run(int id, {required bool fail}) async {
        try {
          await manager.transaction((txn) async {
            await service.insert(_Row(id, 'a'), executor: txn);
            await pause(10);
            if (fail) throw const _Abort();
          });
        } on _Abort {
          // Expected.
        }
      }

      await Future.wait([
        run(1, fail: false),
        run(2, fail: true),
        run(3, fail: false),
      ]);
      await pause();
      expect(news, ['r', 'r']);
      await sub.cancel();
    });

    test('watchers can be cancelled without waiting for a change', () async {
      for (final stream in [service.watchAll(), service.watchOne(1)]) {
        final first = Completer<void>();
        final sub = stream.listen((_) => first.complete());
        await first.future;
        await sub.cancel().timeout(const Duration(seconds: 1));
      }
    });

    test('a CHECK that fails in upsert names the table and column', () async {
      await expectLater(
        service.upsert(_Row(1, 'bad')),
        throwsA(
          isA<PhormCHECKValidatorException>()
              .having((e) => e.table, 'table', 'r')
              .having((e) => e.column, 'column', 'v'),
        ),
      );
    });
  });
}

class _Abort implements Exception {
  const _Abort();
}

class _Row extends Model {
  _Row(this.id, this.v);

  final int id;
  final String v;

  @override
  Map<String, dynamic> toJson() => {'id': id, 'v': v};
}
