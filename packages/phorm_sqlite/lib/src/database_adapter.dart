import 'dart:async';
import 'package:meta/meta.dart';
import 'package:phorm/phorm.dart';
import 'package:sqlite3/common.dart' show SqliteException;
import 'database_isolate.dart';
import 'sql_function.dart';
import 'transaction_gate.dart';

/// What a [Database] and a [Transaction] have in common: statements that wait
/// until no transaction they are not part of is open.
abstract class _SqliteExecutor
    implements DatabaseExecutor, ColumnarQueryExecutor {
  Database get _db;

  /// The transaction this executor was handed out for.
  TransactionScope? get _own => null;

  Future<T> _guarded<T>(
    Future<T> Function() action, {
    required String table,
    Iterable<String>? columns,
  }) => _wrapException(
    () => _db._enter(_own, alone: false, (_) => action()),
    table: table,
    columns: columns,
  );

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) => _guarded(
    () => _db._isolate.execute(sql, arguments),
    table: _parseTableFromSql(sql),
    columns: _parseInsertColumns(sql),
  );

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) => _guarded(
    () => _db._isolate.query(sql, arguments),
    table: _parseTableFromSql(sql),
  );

  @override
  Future<ColumnarRows> rawQueryColumnar(
    String sql, [
    List<Object?>? arguments,
  ]) => _guarded(
    () async {
      final (columns, rows) = await _db._isolate.queryColumnar(sql, arguments);
      return ColumnarRows(columns, rows);
    },
    table: _parseTableFromSql(sql),
  );

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) {
    final sql = StringBuffer('SELECT ');
    if (distinct ?? false) sql.write('DISTINCT ');
    sql
      ..write(columns?.join(', ') ?? '*')
      ..write(' FROM $table');
    if (where != null) sql.write(' WHERE $where');
    if (groupBy != null) sql.write(' GROUP BY $groupBy');
    if (having != null) sql.write(' HAVING $having');
    if (orderBy != null) sql.write(' ORDER BY $orderBy');
    if (limit != null) sql.write(' LIMIT $limit');
    if (offset != null) sql.write(' OFFSET $offset');
    return _guarded(
      () => _db._isolate.query(sql.toString(), whereArgs),
      table: table,
    );
  }

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) {
    return _guarded(
      () => _db._isolate.insert(
        table,
        values,
        conflict: conflictAlgorithm == null
            ? null
            : _conflictToString(conflictAlgorithm),
      ),
      table: table,
      columns: values.keys,
    );
  }

  @override
  Future<int> update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
    ConflictAlgorithm? conflictAlgorithm,
  }) => _guarded(
    () =>
        _db._isolate.update(table, values, where: where, whereArgs: whereArgs),
    table: table,
    columns: values.keys,
  );

  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) =>
      _guarded(
        () => _db._isolate.delete(table, where: where, whereArgs: whereArgs),
        table: table,
      );

  @override
  Batch batch() => SqliteBatch._(this);

  String _conflictToString(ConflictAlgorithm algorithm) {
    switch (algorithm) {
      case ConflictAlgorithm.rollback:
        return 'ROLLBACK';
      case ConflictAlgorithm.abort:
        return 'ABORT';
      case ConflictAlgorithm.fail:
        return 'FAIL';
      case ConflictAlgorithm.ignore:
        return 'IGNORE';
      case ConflictAlgorithm.replace:
        return 'REPLACE';
    }
  }
}

/// SQLite database implementation of the DatabaseExecutor interface.
class Database extends _SqliteExecutor {
  final DatabaseIsolate _isolate;
  final String path;
  final _gate = TransactionGate();

  Database._(this._isolate, this.path);

  @override
  Database get _db => this;

  /// Stream of table names that have been modified
  Stream<String> get changeStream => _isolate.changeStream;

  static Future<Database> open(
    String path, {
    List<SqlFunction>? customFunctions,
    String? password,
  }) async {
    final isolate = createDatabaseIsolate();
    if (customFunctions != null && customFunctions.isNotEmpty) {
      isolate.registerFunctions(customFunctions);
    }
    await isolate.start();
    await isolate.open(path, password: password);
    return Database._(isolate, path);
  }

  /// Runs [action] inside a transaction.
  ///
  /// Transactions that have nothing to do with each other run one after the
  /// other, and statements from outside wait for the open one to end.
  ///
  /// A call made from within [action] is nested: it becomes a savepoint that
  /// is released on success or rolled back on failure — so a failed inner
  /// transaction undoes only its own writes, while the outer transaction
  /// decides independently whether to commit.
  ///
  /// [onBegin] and [onEnd] are called for an outermost transaction only, while
  /// nothing else can touch the database yet. With [immediate] it takes the
  /// write lock at once, so what it reads stays true until it writes.
  Future<T> transaction<T>(
    Future<T> Function(Transaction txn) action, {
    @internal void Function()? onBegin,
    @internal void Function({required bool committed})? onEnd,
    @internal bool immediate = false,
  }) => _runTransaction(
    null,
    action,
    onBegin: onBegin,
    onEnd: onEnd,
    immediate: immediate,
  );

  Future<T> _runTransaction<T>(
    TransactionScope? own,
    Future<T> Function(Transaction txn) action, {
    void Function()? onBegin,
    void Function({required bool committed})? onEnd,
    bool immediate = false,
  }) => _enter(own, alone: true, (parent) async {
    final scope = TransactionScope(parent);
    final outermost = parent == null;
    final savepoint = outermost ? null : 'phorm_sp_${scope.depth}';

    await _isolate.execute(
      outermost
          ? (immediate ? 'BEGIN IMMEDIATE' : 'BEGIN')
          : 'SAVEPOINT $savepoint',
    );
    if (outermost) onBegin?.call();
    try {
      final result = await runZoned(
        () => action(Transaction._(this, scope)),
        zoneValues: {this: scope},
      );
      // Alone: something started in [action] but not awaited is let finish.
      await scope.gate.alone(() {
        scope.isOpen = false;
        return _isolate.execute(outermost ? 'COMMIT' : 'RELEASE $savepoint');
      });
      if (outermost) onEnd?.call(committed: true);
      return result;
    } catch (_) {
      await scope.gate.alone(() {
        scope.isOpen = false;
        return _undo(savepoint);
      });
      if (outermost) onEnd?.call(committed: false);
      rethrow;
    }
  });

  /// Rolls back to [savepoint], or the whole transaction without one.
  Future<void> _undo(String? savepoint) async {
    try {
      if (savepoint == null) {
        await _isolate.execute('ROLLBACK');
      } else {
        await _isolate.execute('ROLLBACK TO $savepoint');
        await _isolate.execute('RELEASE $savepoint');
      }
    } catch (_) {
      // Some errors (a full disk, ON CONFLICT ROLLBACK) make SQLite undo the
      // whole transaction by itself, and there is nothing left to roll back.
      // The caller is about to get the error that caused it; this one would
      // only hide it.
    }
  }

  /// Runs [action] in the transaction it belongs to, if any, and in turn.
  Future<T> _enter<T>(
    TransactionScope? own,
    Future<T> Function(TransactionScope? scope) action, {
    required bool alone,
  }) {
    final scope = _scopeFor(own);
    // By far the most common case: no transaction, so none that could end.
    if (scope == null) {
      return alone
          ? _gate.alone(() => action(null))
          : _gate.together(() => action(null));
    }
    return _enterOpen(own, action, alone: alone);
  }

  Future<T> _enterOpen<T>(
    TransactionScope? own,
    Future<T> Function(TransactionScope? scope) action, {
    required bool alone,
  }) async {
    while (true) {
      final scope = _scopeFor(own);
      final gate = scope?.gate ?? _gate;
      var ended = false;
      Future<T?> run() async {
        // The transaction may have ended while this was waiting in it.
        ended = !(scope?.isOpen ?? true);
        return ended ? null : await action(scope);
      }

      final result = await (alone ? gate.alone(run) : gate.together(run));
      if (!ended) return result as T;
    }
  }

  /// The open transaction that a call made here and now is part of.
  ///
  /// The zone knows it even when the `txn` was not passed along. Within a
  /// nested transaction the innermost one counts, also for the outer `txn`.
  TransactionScope? _scopeFor(TransactionScope? own) {
    var current = Zone.current[this] as TransactionScope?;
    while (current != null && !current.isOpen) {
      current = current.parent;
    }
    if (own == null || !own.isOpen) return current;
    return (current?.isWithin(own) ?? false) ? current : own;
  }

  Future<int> getVersion() => _isolate.getVersion();

  Future<void> setVersion(int version) => _isolate.setVersion(version);

  Future<void> close() => _isolate.stop();
}

/// SQLite Transaction wrapper implementing DatabaseExecutor from `phorm`.
class Transaction extends _SqliteExecutor {
  Transaction._(this._db, this._own);

  @override
  final Database _db;

  @override
  final TransactionScope _own;
}

/// SQLite Batch implementation of the Batch interface from `phorm`.
class SqliteBatch implements Batch {
  final _SqliteExecutor _executor;
  final _operations = <_BatchOp>[];

  SqliteBatch._(this._executor);

  @override
  void insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) {
    _operations.add(_BatchOp.insert(table, values, conflictAlgorithm));
  }

  @override
  void update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
    ConflictAlgorithm? conflictAlgorithm,
  }) {
    _operations.add(
      _BatchOp.update(table, values, where, whereArgs, conflictAlgorithm),
    );
  }

  @override
  void delete(String table, {String? where, List<Object?>? whereArgs}) {
    _operations.add(_BatchOp.delete(table, where, whereArgs));
  }

  @override
  void execute(String sql, [List<Object?>? arguments]) {
    _operations.add(_BatchOp.execute(sql, arguments));
  }

  @override
  void rawInsert(String sql, [List<Object?>? arguments]) {
    _operations.add(_BatchOp.rawInsert(sql, arguments));
  }

  @override
  void rawUpdate(String sql, [List<Object?>? arguments]) {
    _operations.add(_BatchOp.execute(sql, arguments));
  }

  @override
  void rawDelete(String sql, [List<Object?>? arguments]) {
    _operations.add(_BatchOp.execute(sql, arguments));
  }

  @override
  Future<List<Object?>> commit({bool? noResult, bool? continueOnError}) async {
    // Fast path: a batch of plain insert/update/delete operations is sent to
    // the database isolate as a single message and executed there as one
    // unit — instead of one isolate round-trip per operation, which
    // dominates the cost of large batches. Only taken when per-operation
    // results are not requested.
    final db = _executor._db;
    if ((noResult ?? false) && !(continueOnError ?? false)) {
      final ops = _toIsolateOperations();
      if (ops != null) {
        // SQLite has no transactions inside transactions: in an open one the
        // batch runs in a savepoint, and a failure undoes only its own writes.
        await db._enter(
          _executor._own,
          alone: false,
          (scope) => db._isolate.sendBatchCommand(ops, nested: scope != null),
        );
        return [];
      }
    }

    return db._runTransaction(_executor._own, (txn) async {
      final results = <Object?>[];
      for (final op in _operations) {
        try {
          results.add(await op.execute(txn));
        } catch (e) {
          if (!(continueOnError ?? false)) rethrow;
          results.add(e);
        }
      }
      return (noResult ?? false) ? [] : results;
    });
  }

  /// Maps the queued operations to isolate [BatchOperation]s, or returns
  /// `null` when the batch contains something the single-message protocol
  /// cannot express (raw SQL other than a parameterised `rawInsert`, or a
  /// conflict algorithm other than REPLACE).
  ///
  /// Consecutive inserts into the same table with the same column set are
  /// coalesced into a columnar [BatchInsertMany]: the column names cross the
  /// isolate boundary once and the isolate reuses a single prepared
  /// statement for all rows.
  List<BatchOperation>? _toIsolateOperations() {
    final ops = <BatchOperation>[];

    String? runTable;
    List<String>? runColumns;
    var runReplace = false;
    List<List<Object?>> runRows = [];

    void flushRun() {
      if (runColumns == null) return;
      if (runRows.length == 1) {
        ops.add(
          BatchInsert(
            runTable!,
            Map<String, Object?>.fromIterables(runColumns!, runRows.first),
            runReplace,
          ),
        );
      } else {
        ops.add(BatchInsertMany(runTable!, runColumns!, runRows, runReplace));
      }
      runTable = null;
      runColumns = null;
      runRows = [];
    }

    bool sameColumns(List<String> a, Iterable<String> b) {
      var i = 0;
      for (final key in b) {
        if (i >= a.length || a[i] != key) return false;
        i++;
      }
      return i == a.length;
    }

    for (final op in _operations) {
      switch (op.type) {
        case 'insert'
            when op.conflictAlgorithm == null ||
                op.conflictAlgorithm == ConflictAlgorithm.replace:
          final replace = op.conflictAlgorithm == ConflictAlgorithm.replace;
          final values = op.values!;
          if (runColumns != null &&
              runTable == op.table &&
              runReplace == replace &&
              sameColumns(runColumns!, values.keys)) {
            runRows.add(values.values.toList());
          } else {
            flushRun();
            runTable = op.table;
            runColumns = values.keys.toList();
            runReplace = replace;
            runRows = [values.values.toList()];
          }
        case 'update' when op.conflictAlgorithm == null:
          flushRun();
          ops.add(BatchUpdate(op.table!, op.values!, op.where, op.whereArgs));
        case 'rawInsert' when op.arguments?.isNotEmpty ?? false:
          flushRun();
          final last = ops.isEmpty ? null : ops.last;
          if (last is BatchRawMany && last.sql == op.sql) {
            last.rows.add(op.arguments!);
          } else {
            ops.add(BatchRawMany(op.sql!, [op.arguments!]));
          }
        case 'delete':
          flushRun();
          ops.add(BatchDelete(op.table!, op.where, op.whereArgs));
        default:
          return null;
      }
    }
    flushRun();
    return ops;
  }
}

class _BatchOp {
  final String type;
  final String? table;
  final Map<String, Object?>? values;
  final String? where;
  final List<Object?>? whereArgs;
  final ConflictAlgorithm? conflictAlgorithm;
  final String? sql;
  final List<Object?>? arguments;

  _BatchOp.insert(this.table, this.values, this.conflictAlgorithm)
    : type = 'insert',
      where = null,
      whereArgs = null,
      sql = null,
      arguments = null;

  _BatchOp.update(
    this.table,
    this.values,
    this.where,
    this.whereArgs,
    this.conflictAlgorithm,
  ) : type = 'update',
      sql = null,
      arguments = null;

  _BatchOp.delete(this.table, this.where, this.whereArgs)
    : type = 'delete',
      values = null,
      conflictAlgorithm = null,
      sql = null,
      arguments = null;

  _BatchOp.execute(this.sql, this.arguments)
    : type = 'execute',
      table = null,
      values = null,
      where = null,
      whereArgs = null,
      conflictAlgorithm = null;

  _BatchOp.rawInsert(this.sql, this.arguments)
    : type = 'rawInsert',
      table = null,
      values = null,
      where = null,
      whereArgs = null,
      conflictAlgorithm = null;

  Future<Object?> execute(DatabaseExecutor db) async {
    switch (type) {
      case 'insert':
        return db.insert(
          table!,
          values!,
          conflictAlgorithm: conflictAlgorithm,
        );
      case 'update':
        return db.update(
          table!,
          values!,
          where: where,
          whereArgs: whereArgs,
          conflictAlgorithm: conflictAlgorithm,
        );
      case 'delete':
        return db.delete(table!, where: where, whereArgs: whereArgs);
      case 'execute':
      case 'rawInsert':
        await db.execute(sql!, arguments);
        return null;
      // coverage:ignore-start
      default:
        throw StateError('Unknown batch operation type: $type');
      // coverage:ignore-end
    }
  }
}

Future<T> _wrapException<T>(
  Future<T> Function() action, {
  required String table,
  Iterable<String>? columns,
}) async {
  try {
    return await action();
  } on SqliteException catch (e) {
    final message = e.message;
    if (message.contains('CHECK constraint failed')) {
      final parts = message.split('CHECK constraint failed:');
      String? constraint;
      if (parts.length > 1) {
        constraint = parts[1].trim();
      }

      String? column;
      if (constraint != null && columns != null) {
        final sortedKeys = columns.toList()
          ..sort((a, b) => b.length.compareTo(a.length));
        for (final key in sortedKeys) {
          if (constraint.contains(key)) {
            column = key;
            break;
          }
        }
      }

      if (column == null && constraint != null) {
        var clean = constraint;
        if (clean.endsWith('_check')) {
          clean = clean.substring(0, clean.length - 6);
        }
        if (clean.endsWith('_length')) {
          clean = clean.substring(0, clean.length - 7);
        }
        if (clean.startsWith('${table}_')) {
          clean = clean.substring(table.length + 1);
        }
        column = clean;
      }

      throw PhormCHECKValidatorException(
        table: table,
        column: column ?? '',
        message: message,
        constraint: constraint,
      );
    }
    rethrow;
  }
}

/// The columns of `INSERT INTO table (a, b) …`, to name the one a CHECK is on.
List<String>? _parseInsertColumns(String sql) => RegExp(
  r'^INSERT\s[^(]*\(([^)]*)\)',
  caseSensitive: false,
).firstMatch(sql)?.group(1)?.replaceAll('"', '').split(', ');

String _parseTableFromSql(String sql) {
  final insertMatch = RegExp(
    r'INSERT\s+(?:OR\s+\w+\s+)?INTO\s+"?(\w+)',
    caseSensitive: false,
  ).firstMatch(sql);
  if (insertMatch != null) return insertMatch.group(1)!;

  final updateMatch = RegExp(
    r'UPDATE\s+(\w+)',
    caseSensitive: false,
  ).firstMatch(sql);
  if (updateMatch != null) return updateMatch.group(1)!;

  final deleteMatch = RegExp(
    r'DELETE\s+FROM\s+(\w+)',
    caseSensitive: false,
  ).firstMatch(sql);
  if (deleteMatch != null) return deleteMatch.group(1)!;

  return '';
}
