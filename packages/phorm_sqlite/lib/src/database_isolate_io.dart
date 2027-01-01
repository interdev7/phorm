// Native IO implementation of DatabaseIsolate.
// Uses dart:isolate to run sqlite3 in a background thread so that
// long-running SQL operations don't block the main/UI thread.
import 'dart:async';
import 'dart:isolate';

import 'package:sqlite3/sqlite3.dart';

import 'database_isolate_common.dart';
import 'sql_function.dart';

// ---------------------------------------------------------------------------
// Function registry (lives in the isolate memory space)
// ---------------------------------------------------------------------------

class _FunctionRegistry {
  static final Map<String, SqlFunction> _functions = {};

  static void registerAll(List<SqlFunction> functions) {
    for (final fn in functions) {
      _functions[fn.name] = fn;
    }
  }

  static void applyToDatabase(Database db) {
    for (final fn in _functions.values) {
      db.createFunction(
        functionName: fn.name,
        argumentCount: AllowedArgumentCount(fn.argumentCount),
        function: fn.function,
        deterministic: fn.deterministic,
      );
    }
  }
}

// ---------------------------------------------------------------------------
// Response / message wrappers for isolate communication
// ---------------------------------------------------------------------------

class _DatabaseResponse {
  final Object? result;
  final Object? error;
  final StackTrace? stackTrace;

  const _DatabaseResponse({this.result, this.error, this.stackTrace});

  bool get isError => error != null;
}

class _IsolateMessage {
  final DatabaseCommand command;
  final SendPort responsePort;
  const _IsolateMessage(this.command, this.responsePort);
}

// ---------------------------------------------------------------------------
// Concrete native DatabaseIsolate
// ---------------------------------------------------------------------------

/// Native implementation of [DatabaseIsolate].
/// Runs sqlite3 in a background Dart isolate so UI never stalls.
class NativeDatabaseIsolate implements DatabaseIsolate {
  Isolate? _isolate;
  SendPort? _sendPort;
  final _initCompleter = Completer<void>();
  final List<SqlFunction> _customFunctions = [];

  final _changeController = StreamController<String>.broadcast();
  StreamSubscription<dynamic>? _changeSubscription;

  @override
  Stream<String> get changeStream => _changeController.stream;

  Future<void> get _initialized => _initCompleter.future;

  @override
  void registerFunctions(List<SqlFunction> functions) {
    _customFunctions.addAll(functions);
  }

  @override
  Future<void> start() async {
    if (_isolate != null) return;

    final receivePort = ReceivePort();
    final changeReceivePort = ReceivePort();

    _isolate = await Isolate.spawn<Map<String, dynamic>>(_isolateEntryPoint, {
      'port': receivePort.sendPort,
      'changePort': changeReceivePort.sendPort,
      'functions': _customFunctions,
    }, debugName: 'PHORM_DatabaseIsolate');

    _sendPort = await receivePort.first as SendPort;

    _changeSubscription = changeReceivePort.listen((message) {
      if (message is String) _changeController.add(message);
    });

    _initCompleter.complete();
  }

  Future<T> _sendCommand<T>(DatabaseCommand command) async {
    await _initialized;
    if (_sendPort == null) throw StateError('Isolate not started');

    final responsePort = ReceivePort();
    _sendPort!.send(_IsolateMessage(command, responsePort.sendPort));

    final response = await responsePort.first as _DatabaseResponse;
    if (response.isError) {
      Error.throwWithStackTrace(
        response.error!,
        response.stackTrace ?? StackTrace.current,
      );
    }
    return response.result as T;
  }

  @override
  Future<void> open(String path, {String? password}) =>
      _sendCommand(OpenCommand(path, password: password));

  @override
  Future<void> close() => _sendCommand(const CloseCommand());

  @override
  Future<void> execute(String sql, [List<Object?>? args]) =>
      _sendCommand(ExecuteCommand(sql, args));

  @override
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?>? args,
  ]) async {
    final (columns, rows) = await queryColumnar(sql, args);
    return List.generate(rows.length, (i) {
      final row = rows[i];
      return <String, Object?>{
        for (var c = 0; c < columns.length; c++) columns[c]: row[c],
      };
    }, growable: false);
  }

  @override
  Future<(List<String>, List<List<Object?>>)> queryColumnar(
    String sql, [
    List<Object?>? args,
  ]) async {
    final packed = await _sendCommand<List<Object?>>(QueryCommand(sql, args));
    final columns = (packed[0]! as List).cast<String>();
    final rows = (packed[1]! as List).cast<List<Object?>>();
    return (columns, rows);
  }

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? conflict,
  }) => _sendCommand<int>(InsertCommand(table, values, conflict: conflict));

  @override
  Future<int> update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
  }) => _sendCommand<int>(UpdateCommand(table, values, where, whereArgs));

  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) =>
      _sendCommand<int>(DeleteCommand(table, where, whereArgs));

  @override
  Future<T> transaction<T>(List<DatabaseCommand> commands) =>
      _sendCommand<T>(TransactionCommand(commands));

  @override
  Future<int> sendBatchCommand(
    List<BatchOperation> operations, {
    bool nested = false,
  }) => _sendCommand<int>(BatchCommand(operations, nested: nested));

  @override
  Future<int> getVersion() => _sendCommand<int>(const GetVersionCommand());

  @override
  Future<void> setVersion(int version) =>
      _sendCommand(SetVersionCommand(version));

  @override
  Future<void> stop() async {
    if (_isolate == null) return;
    await close();
    await _changeSubscription?.cancel();
    await _changeController.close();
    _isolate!.kill(priority: Isolate.immediate);
    _isolate = null;
    _sendPort = null;
  }

  @override
  BatchBuilder createBatch() {
    return BatchBuilder(this);
  }
}

// ---------------------------------------------------------------------------
// Factory function — used by database_isolate.dart (conditional import)
// ---------------------------------------------------------------------------

/// Creates the native isolate-based [DatabaseIsolate].
DatabaseIsolate createDatabaseIsolate() => NativeDatabaseIsolate();

// ---------------------------------------------------------------------------
// Isolate entry point (top-level so it can be spawned)
// ---------------------------------------------------------------------------

void _isolateEntryPoint(Map<String, dynamic> args) {
  final mainPort = args['port'] as SendPort;
  final changePort = args['changePort'] as SendPort;
  final functions = args['functions'] as List<SqlFunction>;

  _FunctionRegistry.registerAll(functions);

  final receivePort = ReceivePort();
  mainPort.send(receivePort.sendPort);

  Database? db;
  StreamSubscription<SqliteUpdate>? updatesSub;
  final notifier = _ChangeNotifier(changePort);

  receivePort.listen((message) {
    if (message is! _IsolateMessage) return;

    try {
      final result = _handle(
        message.command,
        db,
        (d) => db = d,
        notifier,
        updatesSub,
        (s) => updatesSub = s,
      );
      message.responsePort.send(_DatabaseResponse(result: result));
    } on Object catch (e, st) {
      message.responsePort.send(_DatabaseResponse(error: e, stackTrace: st));
    }
  });
}

// ---------------------------------------------------------------------------
// Change notifier (runs inside the isolate)
// ---------------------------------------------------------------------------

/// Forwards table-change notifications to the main isolate.
///
/// During a batch or transaction the SQLite update hook fires **per row**;
/// sending one cross-isolate message per row dominates the cost of large
/// batches. While buffering is active, changed table names are collected in
/// a set and flushed as one message per distinct table after COMMIT.
class _ChangeNotifier {
  _ChangeNotifier(this._port);

  final SendPort _port;
  Set<String>? _buffer;

  void notify(String table) {
    final buffer = _buffer;
    if (buffer != null) {
      buffer.add(table);
    } else {
      _port.send(table);
    }
  }

  void startBuffering() => _buffer ??= <String>{};

  void flush() {
    final buffer = _buffer;
    _buffer = null;
    if (buffer == null) return;
    buffer.forEach(_port.send);
  }
}

// ---------------------------------------------------------------------------
// Command dispatcher (runs inside the isolate)
// ---------------------------------------------------------------------------

Object? _handle(
  DatabaseCommand command,
  Database? db,
  void Function(Database?) setDb,
  _ChangeNotifier notifier,
  StreamSubscription<SqliteUpdate>? updatesSub,
  void Function(StreamSubscription<SqliteUpdate>?) setSub,
) {
  switch (command) {
    case OpenCommand(:final path, :final password):
      if (db != null) {
        unawaited(updatesSub?.cancel());
        setSub(null);
        db.close();
      }
      final newDb = sqlite3.open(path);
      if (password != null) {
        newDb.execute("PRAGMA key = '${password.replaceAll("'", "''")}'");
      }
      _FunctionRegistry.applyToDatabase(newDb);
      setSub(newDb.updatesSync.listen((u) => notifier.notify(u.tableName)));
      setDb(newDb);
      return null;

    case CloseCommand():
      unawaited(updatesSub?.cancel());
      setSub(null);
      db?.close();
      setDb(null);
      return null;

    case ExecuteCommand(:final sql, :final args):
      if (db == null) throw StateError('Database not opened');
      final na = normalizeArgs(args);
      if (na == null || na.isEmpty) {
        db.execute(sql);
      } else {
        final stmt = db.prepare(sql);
        try {
          stmt.execute(na);
        } finally {
          stmt.close();
        }
      }
      return null;

    case QueryCommand(:final sql, :final args):
      if (db == null) throw StateError('Database not opened');
      final na = normalizeArgs(args);
      final ResultSet rs;
      if (na == null || na.isEmpty) {
        rs = db.select(sql);
      } else {
        final stmt = db.prepare(sql);
        try {
          rs = stmt.select(na);
        } finally {
          stmt.close();
        }
      }
      // Columnar transfer: column names cross the isolate boundary once and
      // rows as plain value lists — far cheaper to copy than per-row maps
      // (which would duplicate every key string for every row). The caller
      // side rebuilds maps sharing the same key instances.
      return [rs.columnNames, rs.rows];

    case InsertCommand(:final table, :final values, :final conflict):
      if (db == null) throw StateError('Database not opened');
      final nv = normalizeMap(values);
      final cols = nv.keys.toList();
      final ph = List.filled(cols.length, '?').join(', ');
      final or = conflict == null ? '' : ' OR $conflict';
      final stmt = db.prepare(
        'INSERT$or INTO $table (${cols.join(', ')}) VALUES ($ph)',
      );
      try {
        stmt.execute(cols.map((c) => nv[c]).toList());
      } finally {
        stmt.close();
      }
      return db.lastInsertRowId;

    case UpdateCommand(
      :final table,
      :final values,
      :final where,
      :final whereArgs,
    ):
      if (db == null) throw StateError('Database not opened');
      final nv = normalizeMap(values);
      final nw = normalizeArgs(whereArgs);
      final setClauses = nv.keys.map((k) => '$k = ?').join(', ');
      final sql =
          'UPDATE $table SET $setClauses'
          '${where != null ? ' WHERE $where' : ''}';
      final stmt = db.prepare(sql);
      try {
        stmt.execute([...nv.values, ...?nw]);
      } finally {
        stmt.close();
      }
      return db.updatedRows;

    case DeleteCommand(:final table, :final where, :final whereArgs):
      if (db == null) throw StateError('Database not opened');
      final nw = normalizeArgs(whereArgs);
      final sql =
          'DELETE FROM $table'
          '${where != null ? ' WHERE $where' : ''}';
      final stmt = db.prepare(sql);
      try {
        stmt.execute(nw ?? []);
      } finally {
        stmt.close();
      }
      return db.updatedRows;

    case BatchCommand(:final operations, :final nested):
      if (db == null) throw StateError('Database not opened');
      notifier.startBuffering();
      try {
        runAtomically(db, nested: nested, () {
          for (final op in operations) {
            _handleBatch(db, op);
          }
        });
      } finally {
        notifier.flush();
      }
      return operations.length;

    case TransactionCommand(:final commands):
      if (db == null) throw StateError('Database not opened');
      notifier.startBuffering();
      db.execute('BEGIN');
      try {
        Object? last;
        for (final cmd in commands) {
          last = _handle(cmd, db, (_) {}, notifier, updatesSub, (_) {});
        }
        db.execute('COMMIT');
        return last;
      } catch (e) {
        db.execute('ROLLBACK');
        rethrow;
      } finally {
        notifier.flush();
      }

    case GetVersionCommand():
      if (db == null) throw StateError('Database not opened');
      return db.select('PRAGMA user_version').first['user_version'] as int;

    case SetVersionCommand(:final version):
      if (db == null) throw StateError('Database not opened');
      db.execute('PRAGMA user_version = $version');
      return null;
  }
}

void _handleBatch(Database db, BatchOperation op) {
  switch (op) {
    case BatchInsert(:final table, :final values, :final replace):
      final nv = normalizeMap(values);
      final cols = nv.keys.toList();
      final ph = List.filled(cols.length, '?').join(', ');
      final verb = replace ? 'INSERT OR REPLACE' : 'INSERT';
      final stmt = db.prepare(
        '$verb INTO $table (${cols.join(', ')}) VALUES ($ph)',
      );
      try {
        stmt.execute(cols.map((c) => nv[c]).toList());
      } finally {
        stmt.close();
      }

    case BatchInsertMany(
      :final table,
      :final columns,
      :final rows,
      :final replace,
    ):
      final ph = List.filled(columns.length, '?').join(', ');
      final verb = replace ? 'INSERT OR REPLACE' : 'INSERT';
      final stmt = db.prepare(
        '$verb INTO $table (${columns.join(', ')}) VALUES ($ph)',
      );
      try {
        for (final row in rows) {
          stmt.execute(normalizeArgs(row)!);
        }
      } finally {
        stmt.close();
      }

    case BatchRawMany(:final sql, :final rows):
      final stmt = db.prepare(sql);
      try {
        for (final row in rows) {
          stmt.execute(normalizeArgs(row)!);
        }
      } finally {
        stmt.close();
      }

    case BatchUpdate(
      :final table,
      :final values,
      :final where,
      :final whereArgs,
    ):
      final nv = normalizeMap(values);
      final nw = normalizeArgs(whereArgs);
      final set = nv.keys.map((k) => '$k = ?').join(', ');
      final sql =
          'UPDATE $table SET $set'
          '${where != null ? ' WHERE $where' : ''}';
      final stmt = db.prepare(sql);
      try {
        stmt.execute([...nv.values, ...?nw]);
      } finally {
        stmt.close();
      }

    case BatchDelete(:final table, :final where, :final whereArgs):
      final nw = normalizeArgs(whereArgs);
      final sql =
          'DELETE FROM $table'
          '${where != null ? ' WHERE $where' : ''}';
      final stmt = db.prepare(sql);
      try {
        stmt.execute(nw ?? []);
      } finally {
        stmt.close();
      }
  }
}
