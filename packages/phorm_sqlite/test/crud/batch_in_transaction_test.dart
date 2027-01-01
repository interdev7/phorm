import 'dart:async';

import 'common.dart';

User _user(String id, {String name = 'Batch'}) => User(
  id: id,
  firstName: name,
  lastName: 'Txn',
  email: '$id@test.com',
  phone: '+359888000000',
  gender: 'M',
  city: 'City',
  country: 'Country',
  isActive: true,
  isVerified: false,
);

/// SQLite has no transactions inside transactions, and a batch used to start
/// one of its own: every batch given an `executor: txn` threw.
void main() {
  group('Batches of a service in a transaction:', () {
    late PhormCore<User> users;

    setUp(() async {
      users = await createTestService();
      // The shared helper fills the table; these tests count what is in it.
      await (await users.database).delete('users');
    });
    tearDown(() => users.dbManager.close());

    Future<Set<String>> ids({bool withDeleted = false}) async => {
      for (final u in (await users.readAll(withDeleted: withDeleted)).data)
        u.id,
    };

    // What each batch does to the stored rows `a` and `b`, and what is there
    // afterwards.
    final batches =
        <String, (Future<int> Function(DatabaseExecutor?), Set<String>)>{
          'insertBatch': (
            (txn) => users.insertBatch([_user('c'), _user('d')], executor: txn),
            {'a', 'b', 'c', 'd'},
          ),
          'updateBatch': (
            (txn) => users.updateBatch([
              _user('a', name: 'New'),
              _user('b', name: 'New'),
            ], executor: txn),
            {'a', 'b'},
          ),
          'upsertBatch': (
            (txn) => users.upsertBatch([
              _user('a', name: 'New'),
              _user('c', name: 'New'),
            ], executor: txn),
            {'a', 'b', 'c'},
          ),
          'deleteBatch': (
            (txn) => users.deleteBatch(['a', 'b'], executor: txn),
            {},
          ),
          'deleteBatch(force)': (
            (txn) => users.deleteBatch(['a', 'b'], force: true, executor: txn),
            {},
          ),
        };

    for (final MapEntry(key: name, value: (run, after)) in batches.entries) {
      test('$name commits with the transaction and counts its items', () async {
        await users.insertBatch([_user('a'), _user('b')]);
        await users.dbManager.transaction((txn) async {
          expect(await run(txn), 2);
        });
        expect(await ids(), after);
        if (name.startsWith('up')) {
          expect((await users.readOne('a'))!.firstName, 'New');
        }
      });

      test('$name is undone when the transaction fails', () async {
        await users.insertBatch([_user('a'), _user('b')]);
        await expectLater(
          users.dbManager.transaction((txn) async {
            await run(txn);
            throw StateError('abort');
          }),
          throwsStateError,
        );
        expect(await ids(), {'a', 'b'});
        expect((await users.readOne('a'))!.firstName, 'Batch');
      });

      test('$name counts its items outside a transaction too', () async {
        await users.insertBatch([_user('a'), _user('b')]);
        expect(await run(null), 2);
      });
    }

    test('restoreBatch works in a transaction', () async {
      await users.insertBatch([_user('a'), _user('b')]);
      await users.deleteBatch(['a', 'b']);
      await users.dbManager.transaction((txn) async {
        expect(await users.restoreBatch(['a', 'b'], executor: txn), 2);
      });
      expect(await ids(), {'a', 'b'});
    });

    test('a failed batch undoes only itself', () async {
      await users.dbManager.transaction((txn) async {
        await users.insert(_user('before'), executor: txn);
        await expectLater(
          // The second one repeats a key, after the first has been written.
          users.insertBatch([_user('x'), _user('before')], executor: txn),
          throwsA(isA<Exception>()),
        );
        await users.insertBatch([_user('after')], executor: txn);
      });
      expect(await ids(), {'before', 'after'});
    });

    test('a batch works in a nested transaction', () async {
      await users.dbManager.transaction((txn) async {
        await users.insertBatch([_user('outer')], executor: txn);
        await expectLater(
          users.dbManager.transaction((inner) async {
            await users.insertBatch([_user('inner')], executor: inner);
            throw StateError('inner only');
          }),
          throwsStateError,
        );
        await users.insertBatch([_user('outer2')], executor: txn);
      });
      expect(await ids(), {'outer', 'outer2'});
    });

    test(
      'watchers hear once, after the commit, and never of a rollback',
      () async {
        final heard = <Set<String>>[];
        final sub = users.watchAll().listen(
          (list) => heard.add({for (final u in list) u.id}),
        );
        Future<void> settle() =>
            Future<void>.delayed(const Duration(milliseconds: 80));
        await settle();

        await expectLater(
          users.dbManager.transaction((txn) async {
            await users.insertBatch([_user('lost')], executor: txn);
            throw StateError('abort');
          }),
          throwsStateError,
        );
        await settle();
        expect(heard, [<String>{}], reason: 'the rollback is not news');

        await users.dbManager.transaction((txn) async {
          await users.insertBatch([_user('a'), _user('b')], executor: txn);
          await users.insertBatch([_user('c')], executor: txn);
        });
        await settle();
        expect(heard, [
          <String>{},
          {'a', 'b', 'c'},
        ]);
        // Not awaited: a watcher notices it is cancelled at the next change.
        unawaited(sub.cancel());
      },
    );
  });

  group('A raw batch in a transaction:', () {
    late Database db;

    setUp(() async {
      db = await Database.open(':memory:');
      await db.execute('CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)');
    });
    tearDown(() => db.close());

    Future<List<Object?>> ids() async => [
      for (final r in await db.query('t', orderBy: 'id')) r['id'],
    ];

    test('returns its results, and undoes only itself on failure', () async {
      await db.transaction((txn) async {
        final ok = txn.batch()
          ..insert('t', {'id': 1})
          ..update('t', {'v': 'x'}, where: 'id = ?', whereArgs: [1]);
        expect(await ok.commit(), [1, 1]);

        final bad = txn.batch()
          ..insert('t', {'id': 2})
          ..insert('t', {'id': 1});
        await expectLater(
          bad.commit(),
          throwsA(predicate((e) => '$e'.contains('UNIQUE'))),
        );
        await txn.insert('t', {'id': 3});
      });
      expect(await ids(), [1, 3]);
    });

    test('continueOnError keeps what succeeded', () async {
      await db.transaction((txn) async {
        final batch = txn.batch()
          ..insert('t', {'id': 1})
          ..insert('t', {'id': 1})
          ..insert('t', {'id': 2});
        final results = await batch.commit(continueOnError: true);
        expect(results, [1, isA<Exception>(), 2]);
      });
      expect(await ids(), [1, 2]);
    });

    test('the real error is reported, not a failed rollback', () async {
      // Outside a transaction this used to say "cannot rollback".
      final batch = db.batch()
        ..insert('t', {'id': 1})
        ..insert('t', {'id': 1});
      await expectLater(
        batch.commit(),
        throwsA(predicate((e) => '$e'.contains('UNIQUE'))),
      );

      // ON CONFLICT ROLLBACK: SQLite itself ends the whole transaction.
      await expectLater(
        db.transaction((txn) async {
          final batch = txn.batch()
            ..insert('t', {'id': 1})
            ..insert('t', {
              'id': 1,
            }, conflictAlgorithm: ConflictAlgorithm.rollback);
          await batch.commit();
        }),
        throwsA(predicate((e) => '$e'.contains('UNIQUE'))),
      );
      expect(await ids(), isEmpty);

      // And the connection is still good.
      await db.transaction((txn) => txn.insert('t', {'id': 9}));
      expect(await ids(), [9]);
    });
  });
}
