// =======================================================
// DATABASE SERVICE WITH SMART MIGRATIONS 🚀
// =======================================================
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;

import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:phorm/phorm.dart';

import 'auto_migrator.dart';
import 'database_adapter.dart';
import 'schema_statements.dart';
import 'sql_function.dart';
import 'sqlite_dialect.dart';

/// Gets the database directory path
Future<String> getDatabasesPath() async {
  if (kIsWeb) {
    // On web the "path" is only a logical database name (backed by
    // IndexedDB); dart:io Platform is not available.
    return '.';
  }
  if (Platform.isAndroid || Platform.isIOS) {
    // coverage:ignore-start
    final dir = await getApplicationDocumentsDirectory();
    return dir.path;
    // coverage:ignore-end
  } else if (Platform.isLinux || Platform.isMacOS || Platform.isWindows) {
    final dir = await getApplicationSupportDirectory();
    return join(dir.path, 'databases');
  } else {
    return '.';
  }
}

/// Main database manager that handles connection lifecycle,
/// version management, and smart migration tracking for SQLite.
class DB implements PhormDatabase {
  /// Database file name (e.g., 'app_database.db')
  final String databaseName;

  /// Current database schema version
  /// Must be >= highest migration version across all tables
  final int version;

  /// List of table configurations including schemas and migrations
  @override
  final List<Table> tables;

  /// Custom SQL functions to register with the database
  final List<SqlFunction> customFunctions;

  /// Optional password for SQLCipher encryption (Native only)
  final String? password;

  /// Internal database instance (lazy-loaded)
  Database? _database;

  /// Guards concurrent calls to [database] getter — prevents double-init race condition.
  Completer<Database>? _initCompleter;

  /// Name of the migrations tracking table
  static const String _migrationsTable = '__phorm_migrations';

  /// Optional logger for the database
  @override
  final PhormLogger? logger;

  /// Whether to log all queries
  final bool logQueries;

  /// Observer invoked for **every** database operation (successful, slow or
  /// failed), independently of [logQueries]. Receives a [QueryEvent] with the
  /// SQL/action label, arguments, duration, slow flag and error (if any).
  ///
  /// Use it to feed metrics, tracing or crash reporting. Keep the callback
  /// fast and non-throwing: it runs synchronously on the query path.
  final QueryObserver? onQuery;

  /// Threshold for logging slow queries
  final Duration slowQueryThreshold;

  /// Whether to use a single instance for the same database path.
  /// Set to false for in-memory databases in tests to ensure isolation.
  final bool singleInstance;

  /// When `true`, the schema of every registered table is synchronized with
  /// the live database on each open: missing tables are created and safe,
  /// additive changes (new columns, indexes, triggers) are applied
  /// automatically via [AutoMigrator] — no version bump required.
  ///
  /// Destructive changes (dropped/renamed columns, type changes, NOT NULL
  /// without a default) are never applied; they are logged with a suggestion
  /// to write an explicit migration.
  final bool autoMigrate;

  /// Row count threshold at which result-set parsing is moved to a background
  /// isolate (to keep the UI thread free of jank).
  ///
  /// Default is 2000 rows. Spawning an isolate and copying rows across the
  /// isolate boundary has a fixed cost, so for smaller result sets inline
  /// parsing on the current thread is both faster and cheaper — inline parsing
  /// of a few thousand typical rows stays well under a 60fps frame budget. See
  /// `benchmark/parse_benchmark.dart` in the `phorm` package for the numbers.
  @override
  final int isolateThreshold;

  /// Internal stream controller for table changes
  final _changeController = StreamController<String>.broadcast();

  /// Subscription to background database change events
  StreamSubscription<String>? _dbChangeSubscription;

  /// Stream of table names that have been modified
  @override
  Stream<String> get changeStream => _changeController.stream;

  /// Active transaction buffer for updatesSync events.
  Set<String>? _activeTransactionBuffer;

  @override
  SqlDialect get dialect => SqliteDialect();

  /// Notifies the database that a table has been modified.
  /// If inside a transaction, notifications are buffered and emitted after commit.
  void notifyTableChange(String tableName) {
    if (_activeTransactionBuffer != null) {
      _activeTransactionBuffer!.add(tableName);
    } else {
      _changeController.add(tableName);
    }
  }

  DB({
    required this.version,
    required this.tables,
    this.databaseName = 'app_database.db',
    this.customFunctions = const [],
    this.password,
    this.logger = const PhormConsoleLogger(),
    this.logQueries = false,
    this.slowQueryThreshold = const Duration(milliseconds: 200),
    this.singleInstance = true,
    this.isolateThreshold = 2000,
    this.autoMigrate = false,
    this.onQuery,
  }) {
    _validateMigrations();
  }

  /// Creates a database with auto-detected version
  factory DB.autoVersion({
    required String databaseName,
    required List<Table> tables,
    List<SqlFunction> customFunctions = const [],
    String? password,
    PhormLogger? logger = const PhormConsoleLogger(),
    bool logQueries = false,
    Duration slowQueryThreshold = const Duration(milliseconds: 200),
    bool singleInstance = true,
    int isolateThreshold = 2000,
    bool autoMigrate = false,
    QueryObserver? onQuery,
  }) {
    // Determine maximum version from all migrations
    final maxVersion = _calculateMaxVersion(tables);

    return DB(
      databaseName: databaseName,
      version: maxVersion,
      tables: tables,
      customFunctions: customFunctions,
      password: password,
      logger: logger,
      logQueries: logQueries,
      slowQueryThreshold: slowQueryThreshold,
      singleInstance: singleInstance,
      isolateThreshold: isolateThreshold,
      autoMigrate: autoMigrate,
      onQuery: onQuery,
    );
  }

  /// Gets the database instance (lazy initialization).
  /// Thread-safe: concurrent callers all await the same Completer.
  Future<Database> get database async {
    if (_database != null) return _database!;

    // If initialization is already in progress, wait for it to complete.
    if (_initCompleter != null) return _initCompleter!.future;

    final completer = Completer<Database>();
    _initCompleter = completer;

    // Start initialization asynchronously to ensure the caller is registered
    // as a listener on the returned future before any errors can be thrown.
    unawaited(() async {
      try {
        final db = await _initDatabase();
        _database = db;
        completer.complete(db);
      } catch (e, st) {
        _initCompleter = null;
        completer.completeError(e, st);
      }
    }());

    return completer.future;
  }

  @override
  Future<DatabaseExecutor> get executor async => database;

  /// Initializes the database connection
  Future<Database> _initDatabase() async {
    final path = await _resolvePath();

    // SQLite does not create intermediate directories; on desktop the
    // default location (.../Application Support/<app>/databases/) may not
    // exist yet and opening would fail with SqliteException(14).
    if (!kIsWeb && path != ':memory:') {
      await Directory(dirname(path)).create(recursive: true);
    }

    logger?.info('Initializing database: $databaseName (v$version)');

    final db = await Database.open(
      path,
      customFunctions: customFunctions,
      password: password,
    );

    try {
      // Cancel old subscription if any and subscribe to database changeStream
      await _dbChangeSubscription?.cancel();
      _dbChangeSubscription = db.changeStream.listen(notifyTableChange);

      await _onConfigure(db);

      final currentVersion = await db.getVersion();

      if (currentVersion > version) {
        throw StateError(
          'Database "$databaseName" has version $currentVersion, but this app '
          'only knows version $version: it was last opened by a newer app. '
          'It was left as it is. Raise `version` to at least $currentVersion, '
          'or call `reset()` to delete the database with all its data.',
        );
      }
      if (currentVersion < version) {
        await _migrate(db);
      }

      if (autoMigrate) {
        await db.transaction(
          (_) => _autoMigrateSchema(db),
          immediate: true,
        );
      }

      return db;
    } catch (e) {
      // Close the database to release resources on failure
      await db.close();
      rethrow;
    }
  }

  /// Validates that all migrations are within the database version
  void _validateMigrations() {
    for (final table in tables) {
      for (final migration in table.migrations) {
        if (migration.targetVersion > version) {
          throw ArgumentError(
            'Table "${table.name}" has migration "${migration.description}" '
            'for version ${migration.targetVersion}, but database version is $version. '
            'Either increase database version or remove the migration.',
          );
        }
      }
    }
  }

  /// Calculates maximum version from all table migrations
  static int _calculateMaxVersion(List<Table> tables) {
    var maxVersion = 1; // Minimum version

    for (final table in tables) {
      for (final migration in table.migrations) {
        if (migration.targetVersion > maxVersion) {
          maxVersion = migration.targetVersion;
        }
      }
    }

    return maxVersion;
  }

  /// Database configuration callback
  Future<void> _onConfigure(Database db) async {
    // Enable foreign keys if needed
    await db.execute('PRAGMA foreign_keys = ON');
    // Another process or isolate may be upgrading the same file: wait for it
    // instead of failing with "database is locked".
    await db.execute('PRAGMA busy_timeout = 5000');
  }

  /// Where the database is: a file path, or only a name on the web.
  Future<String> _resolvePath() async {
    if (databaseName == ':memory:' ||
        kIsWeb ||
        databaseName.startsWith('/') ||
        databaseName.contains(r':\')) {
      return databaseName;
    }
    return join(await getDatabasesPath(), databaseName);
  }

  /// Creates the database or brings it up to [version].
  ///
  /// Everything, the version number included, is one transaction: whatever
  /// goes wrong, the file stays as it was and the next open starts over.
  Future<void> _migrate(Database db) async {
    try {
      await db.transaction((_) => _createOrUpgrade(db), immediate: true);
    } on _ForeignKeysInTheWay {
      // A migration rebuilds a table that others refer to. With foreign keys
      // on, DROP TABLE would delete the rows that refer to it. They can only
      // be switched off outside a transaction, hence the second attempt.
      await db.execute('PRAGMA foreign_keys = OFF');
      await db.transaction((_) async {
        final before = await _orphans(db);
        await _createOrUpgrade(db, foreignKeys: false);
        final after = await _orphans(db);
        if (before == null || after == null) return;
        for (final MapEntry(key: (child, parent), value: count)
            in after.entries) {
          if (count > (before[(child, parent)] ?? 0)) {
            throw StateError(
              'The migrations leave rows in "$child" that refer to missing '
              'rows of "$parent". Nothing was changed.',
            );
          }
        }
      }, immediate: true);
      await db.execute('PRAGMA foreign_keys = ON');
    }
  }

  /// How many rows refer to a missing one, by their table and the table they
  /// refer to; `null` if the foreign keys are declared in a way that SQLite
  /// cannot check.
  Future<Map<(String, String), int>?> _orphans(Database db) async {
    try {
      final rows = await db.rawQuery(
        'SELECT c."table" AS child, c.parent AS parent, count(*) AS n '
        'FROM pragma_foreign_key_check c WHERE EXISTS (SELECT 1 '
        "FROM sqlite_master m WHERE m.type = 'table' "
        'AND lower(m.name) = lower(c.parent)) GROUP BY 1, 2',
      );
      return {
        for (final row in rows)
          (row['child']! as String, row['parent']! as String): row['n']! as int,
      };
    } on Object catch (e, st) {
      logger?.error('Foreign keys could not be checked', e, st);
      return null;
    }
  }

  Future<bool> _tableExists(Database db, String name) async {
    final found = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' "
      'AND lower(name) = lower(?)',
      [name],
    );
    return found.isNotEmpty;
  }

  /// Runs inside the transaction of [_migrate].
  Future<void> _createOrUpgrade(Database db, {bool foreignKeys = true}) async {
    // Read again under the write lock: another process may have just upgraded
    // the same file.
    final from = await db.getVersion();
    if (from >= version) return;

    logger?.info(
      from == 0
          ? 'Creating new database (v$version)'
          : 'Upgrading database from v$from to v$version',
    );

    if (from == 0) await _removeUnfinished(db);
    await _createMigrationsTable(db);

    final existing = <Table>[];
    for (final table in tables) {
      if (await _tableExists(db, table.name)) {
        existing.add(table);
        // Auto-generated pivot tables may be new; migrations may fill them.
        await _createIfMissing(db, table, pivots: true);
      } else {
        await _createTable(db, table);
      }
    }

    await _applyPendingMigrations(
      db,
      from,
      version,
      _MigrationExecutor(
        db,
        logger: logger,
        isNew: existing.isEmpty,
        foreignKeys: foreignKeys,
      ),
    );

    // Indexes come last: they may be on columns the migrations have added.
    for (final table in existing) {
      await _createIfMissing(db, table, pivots: false);
    }

    await db.execute('PRAGMA user_version = $version');
    logger?.info('Database is now at v$version');
  }

  /// Versions of phorm before 1.11.1 created the tables one by one and could
  /// be interrupted, leaving a file that no longer opened. Such tables are
  /// empty and no migration is recorded: they are dropped to start afresh.
  Future<void> _removeUnfinished(Database db) async {
    if (!await _tableExists(db, _migrationsTable)) return;
    if ((await db.query(_migrationsTable, limit: 1)).isNotEmpty) return;

    final left = <Table>[];
    for (final table in tables) {
      if (!await _tableExists(db, table.name)) continue;
      if ((await db.query(table.name, limit: 1)).isNotEmpty) return;
      left.add(table);
    }
    for (final table in left) {
      logger?.info('Dropping unfinished empty table: ${table.name}');
      await db.execute('DROP TABLE "${table.name}"');
    }
  }

  /// Synchronizes every registered table's schema with the live database:
  /// creates missing tables and applies safe additive changes (new columns,
  /// indexes, triggers) via [AutoMigrator]. Runs on every open when
  /// [autoMigrate] is enabled, so purely additive model changes need no
  /// version bump.
  Future<void> _autoMigrateSchema(Database db) async {
    final migrator = AutoMigrator(logger: logger);

    for (final table in tables) {
      if (!await _tableExists(db, table.name)) {
        logger?.info('autoMigrate: new table detected: ${table.name}');
        await _createTable(db, table);
        continue;
      }

      await migrator.syncTable(
        db,
        table,
        splitStatements(table.schema),
      );
    }
  }

  /// Creates the migrations tracking table
  Future<void> _createMigrationsTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_migrationsTable (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        table_name TEXT NOT NULL,
        migration_version INTEGER NOT NULL,
        migration_hash TEXT NOT NULL,
        description TEXT,
        applied_at TEXT NOT NULL,
        UNIQUE(table_name, migration_version, migration_hash)
      )
    ''');

    // Create index for faster lookups
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_migrations_lookup 
      ON $_migrationsTable(table_name, migration_version)
    ''');
  }

  /// Creates a single table with its schema
  Future<void> _createTable(Database db, Table table) async {
    try {
      logger?.info('Creating table: ${table.name}');

      for (final statement in splitStatements(table.schema)) {
        // A schema may carry extra CREATE TABLE statements (e.g. an
        // auto-generated pivot table from @ManyToMany(createPivot: true)).
        // Surface those so the developer knows a pivot was created too.
        final target = createdTableName(statement);
        if (target != null && target != table.name) {
          logger?.info(
            'Also creating pivot table: $target (from ${table.name} relationships)',
          );
        }
        await db.execute(statement);
      }
    } catch (e, stackTrace) {
      logger?.error('Failed to create table ${table.name}', e, stackTrace);
      rethrow;
    }
  }

  /// Executes the `IF NOT EXISTS` statements from the schema of a table that
  /// already exists: those that create [pivots], or all others.
  ///
  /// So a `@ManyToMany(createPivot: true)` relationship or an index can be
  /// added to an existing model in a later version.
  Future<void> _createIfMissing(
    Database db,
    Table table, {
    required bool pivots,
  }) async {
    for (final statement in splitStatements(table.schema)) {
      if (!isIdempotent(statement)) continue;
      final target = createdTableName(statement);
      if ((target != null) != pivots) continue;
      if (target != null && target != table.name) {
        logger?.info(
          'Also creating pivot table: $target (from ${table.name} relationships)',
        );
      }
      await db.execute(statement);
    }
  }

  /// Marks all migrations as applied (for initial database creation)
  Future<void> synchronizeHistory() async {
    final db = await database;
    final allMigrations = tables.expand((t) => t.migrations).toList();

    await db.transaction((txn) async {
      for (final migration in allMigrations) {
        // Ensure no duplicate records before insert
        final exists = await txn.query(
          _migrationsTable,
          where: 'table_name = ? AND migration_version = ?',
          whereArgs: [migration.table.name, migration.targetVersion],
        );

        if (exists.isEmpty) {
          final hash = _calculateMigrationHash(migration);
          await txn.insert(_migrationsTable, {
            'table_name': migration.table.name,
            'migration_version': migration.targetVersion,
            'migration_hash': hash,
            'description': '${migration.description} (Synced)',
            'applied_at': DateTime.now().toUtc().toIso8601String(),
          });
        }
      }
    });
  }

  /// Applies pending migrations between versions
  Future<void> _applyPendingMigrations(
    Database db,
    int fromVersion,
    int toVersion,
    _MigrationExecutor executor,
  ) async {
    // Collect all migrations in the version range
    final pendingMigrations = <_PendingMigration>[];

    for (final table in tables) {
      for (final migration in table.migrations) {
        if (migration.targetVersion > fromVersion &&
            migration.targetVersion <= toVersion) {
          pendingMigrations.add(_PendingMigration(table, migration));
        }
      }
    }

    if (pendingMigrations.isEmpty) {
      logger?.info('No pending migrations found');
      return;
    }

    // Sort by version and priority
    pendingMigrations.sort((a, b) {
      final versionCompare = a.migration.targetVersion.compareTo(
        b.migration.targetVersion,
      );
      if (versionCompare != 0) return versionCompare;
      return a.migration.priority.compareTo(b.migration.priority);
    });

    logger?.info('Found ${pendingMigrations.length} pending migrations');

    // Read once: two migrations of this run may look the same (the hash covers
    // only version, description and priority), and both must run.
    final applied = {
      for (final row in await db.query(_migrationsTable))
        (row['table_name'], row['migration_hash']),
    };
    for (final pending in pendingMigrations) {
      await _applySingleMigration(
        db,
        pending.table,
        pending.migration,
        executor,
        applied,
      );
    }
  }

  /// Applies a single migration with idempotency check
  Future<void> _applySingleMigration(
    Database db,
    Table table,
    TableMigration migration,
    _MigrationExecutor executor,
    Set<(Object?, Object?)> applied,
  ) async {
    final hash = _calculateMigrationHash(migration);

    // Check if already applied
    if (applied.contains((table.name, hash))) {
      logger?.info('Skipping (already applied): ${migration.description}');
      return;
    }

    logger?.info(
      'Applying: ${migration.description} (v${migration.targetVersion})',
    );

    try {
      // Execute migration
      await executor.run(table, migration);

      // Record as applied
      await db.insert(_migrationsTable, {
        'table_name': table.name,
        'migration_version': migration.targetVersion,
        'migration_hash': hash,
        'description': migration.description,
        'applied_at': DateTime.now().toUtc().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.ignore);

      logger?.info('Migration Success');
    } on _ForeignKeysInTheWay {
      rethrow;
    } catch (e, stackTrace) {
      logger?.error(
        'Migration Failed: ${migration.description}',
        e,
        stackTrace,
      );
      rethrow;
    }
  }

  /// Calculates a unique hash for a migration
  String _calculateMigrationHash(TableMigration migration) {
    // Create a deterministic string representation
    final content = {
      'table': migration.table.name,
      'version': migration.targetVersion,
      'description': migration.description,
      'priority': migration.priority,
    };

    // Convert to JSON and hash
    final jsonString = jsonEncode(content);
    return _simpleHash(jsonString);
  }

  /// Simple string hashing function
  String _simpleHash(String input) {
    var hash = 0;
    for (var i = 0; i < input.length; i++) {
      hash = (hash << 5) - hash + input.codeUnitAt(i);
      hash = hash & hash; // Convert to 32-bit integer
    }
    return hash.abs().toString();
  }

  /// Gets a list of all applied migrations
  Future<List<Map<String, dynamic>>> getAppliedMigrations() async {
    final db = await database;
    return db.query(_migrationsTable, orderBy: 'applied_at DESC');
  }

  /// Gets the current database version from the file
  Future<int> getCurrentFileVersion() async {
    if (databaseName == ':memory:') return 0;
    final path = await _resolvePath();

    try {
      if (!kIsWeb) {
        final file = File(path);
        if (!await file.exists()) return 0;
      }

      final db = await Database.open(path, password: password);
      final version = await db.getVersion();
      await db.close();
      return version;
    } on Object catch (_) {
      return 0; // Database doesn't exist
    }
  }

  /// Resets the database (for testing only)
  Future<void> reset() async {
    if (_database != null) {
      await _database!.close();
      _database = null;
    }
    _initCompleter = null;

    if (databaseName == ':memory:') {
      return;
    }

    if (kIsWeb) return; // No filesystem to clean up on web.

    final path = await _resolvePath();
    // A journal left by a crash belongs to the file and must go with it.
    for (final suffix in ['', '-journal', '-wal', '-shm']) {
      try {
        final file = File('$path$suffix');
        if (await file.exists()) await file.delete();
      } on Object catch (_) {
        // Ignore if file doesn't exist
      }
    }
  }

  /// Closes the database connection
  @override
  Future<void> close() async {
    await _changeController.close();
    await _dbChangeSubscription?.cancel();
    if (_database != null) {
      await _database!.close();
      _database = null;
    }
    _initCompleter = null;
  }

  /// Executes a list of seeders to populate the database.
  Future<void> seed(List<Seeder> seeders) async {
    logger?.info('Starting database seeding (${seeders.length} seeders)...');
    for (final seeder in seeders) {
      logger?.info('Running seeder: ${seeder.runtimeType}');
      await seeder.run(this);
    }
    logger?.info('Seeding completed successfully');
  }

  /// Helper to execute an action and log its performance
  @override
  Future<T> logAction<T>(
    String sql,
    List<Object?>? arguments,
    Future<T> Function() action,
  ) async {
    if (!logQueries &&
        onQuery == null &&
        PhormInstrumentation.instance == null) {
      return action();
    }
    final stopwatch = Stopwatch()..start();
    try {
      final result = await action();
      stopwatch.stop();
      final isSlow = stopwatch.elapsed >= slowQueryThreshold;
      if (logQueries) {
        if (isSlow) {
          logger?.slowQuery(sql, arguments, stopwatch.elapsed);
        } else {
          logger?.query(sql, arguments, stopwatch.elapsed);
        }
      }
      final event = QueryEvent(
        sql: sql,
        arguments: arguments,
        duration: stopwatch.elapsed,
        isSlow: isSlow,
      );
      onQuery?.call(event);
      PhormInstrumentation.instance?.queryExecuted(this, event);
      return result;
    } catch (e, st) {
      stopwatch.stop();
      if (logQueries) {
        logger?.error('Query Failed: $sql', e, st);
      }
      final event = QueryEvent(
        sql: sql,
        arguments: arguments,
        duration: stopwatch.elapsed,
        error: e,
        stackTrace: st,
      );
      onQuery?.call(event);
      PhormInstrumentation.instance?.queryExecuted(this, event);
      rethrow;
    }
  }

  /// Executes a transaction with the provided action.
  @override
  Future<R> transaction<R>(
    Future<R> Function(DatabaseExecutor txn) action,
  ) async {
    final dbInstance = await database;

    return dbInstance.transaction(
      action,
      onBegin: () => _activeTransactionBuffer = <String>{},
      onEnd: ({required committed}) {
        final changed = _activeTransactionBuffer;
        _activeTransactionBuffer = null;
        // Nothing has changed if it was rolled back.
        if (committed && changed != null && !_changeController.isClosed) {
          changed.forEach(_changeController.add);
        }
      },
    );
  }
}

/// Helper class for tracking pending migrations
class _PendingMigration {
  final Table table;
  final TableMigration migration;

  _PendingMigration(this.table, this.migration);
}

/// Wrapper for Database to satisfy [PhormDatabaseExecutor].
class PhormDatabaseExecutorWrapper implements PhormDatabaseExecutor {
  final Database _executor;
  PhormDatabaseExecutorWrapper(this._executor);

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) =>
      _executor.execute(sql, arguments);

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
  }) => _executor.query(
    table,
    distinct: distinct,
    columns: columns,
    where: where,
    whereArgs: whereArgs,
    groupBy: groupBy,
    having: having,
    orderBy: orderBy,
    limit: limit,
    offset: offset,
  );

  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) =>
      _executor.delete(table, where: where, whereArgs: whereArgs);

  @override
  Future<int> update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
  }) => _executor.update(table, values, where: where, whereArgs: whereArgs);

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    String? conflictAlgorithm,
  }) => _executor.insert(
    table,
    values,
    nullColumnHack: nullColumnHack,
    conflictAlgorithm: conflictAlgorithm != null
        ? ConflictAlgorithm.values.firstWhere(
            (e) => e.name == conflictAlgorithm,
            orElse: () => ConflictAlgorithm.abort,
          )
        : null,
  );
}

/// Thrown by [_MigrationExecutor] to have the migrations run again with
/// foreign keys off.
class _ForeignKeysInTheWay implements Exception {}

/// What migrations run their statements on.
///
/// The schema of a table is usually that of the current model, so a table
/// created by this run — or by `autoMigrate` before — already has what its
/// migrations are about to add. Such statements are skipped.
class _MigrationExecutor extends PhormDatabaseExecutorWrapper {
  _MigrationExecutor(
    super._executor, {
    required this.logger,
    required this.isNew,
    required this.foreignKeys,
  });

  final PhormLogger? logger;

  /// Whether all tables were created just now, so there is no data to migrate.
  final bool isNew;

  /// Whether foreign keys are on.
  final bool foreignKeys;

  /// Tables whose schema turned out to be ahead of their migrations.
  final _ahead = <String>{};

  bool _inTheWay = false;

  static RegExp _pattern(String sql) => RegExp(
    '^\\s*${sql.replaceAll('#', sqlName).replaceAll(' ', r'\s+')}',
    caseSensitive: false,
  );

  static final _add = _pattern('ALTER TABLE # ADD (?:COLUMN )?#');
  static final _drop = _pattern('ALTER TABLE # DROP (?:COLUMN )?#');
  static final _rename = _pattern(
    'ALTER TABLE # RENAME (?:COLUMN )?# TO #',
  );
  static final _index = _pattern('CREATE (?:UNIQUE )?INDEX # ON #');
  static final _dropTable = _pattern('DROP TABLE (?:IF EXISTS )?#');

  Future<void> run(Table table, TableMigration migration) async {
    try {
      await _executor.transaction((_) => migration.migrate(this, table));
    } catch (e) {
      // It moves data out of a column that only older versions had.
      final missing =
          '$e'.contains('no such column') ||
          '$e'.contains('has no column named');
      if (!isNew || !_ahead.contains(table.name.toLowerCase()) || !missing) {
        rethrow;
      }
      logger?.info(
        'Skipped on a new database, which has no such data: '
        '${migration.description} ($e)',
      );
    }
    // In case the migration has caught the exception.
    if (_inTheWay) throw _ForeignKeysInTheWay();
  }

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) async {
    final statements = splitStatements(sql);
    if (statements.isEmpty) return;
    if (statements.length > 1 && (arguments == null || arguments.isEmpty)) {
      for (final statement in statements) {
        await execute(statement);
      }
      return;
    }

    final statement = statements.first;
    if (await _isDone(statement)) {
      logger?.info('Already in the schema, skipped: $statement');
      return;
    }
    if (_dropTable.firstMatch(statement) case final match?) {
      await _beforeDrop(match[1]!);
    }
    await super.execute(sql, arguments);
  }

  Future<bool> _isDone(String statement) async {
    final String table;
    final bool done;
    if (_add.firstMatch(statement) case final match?) {
      table = match[1]!;
      done = (await _columns(table)).contains(match[2]!.toLowerCase());
    } else if (_drop.firstMatch(statement) case final match?) {
      table = match[1]!;
      final columns = await _columns(table);
      done = columns.isNotEmpty && !columns.contains(match[2]!.toLowerCase());
    } else if (_rename.firstMatch(statement) case final match?) {
      table = match[1]!;
      final columns = await _columns(table);
      done =
          !columns.contains(match[2]!.toLowerCase()) &&
          columns.contains(match[3]!.toLowerCase());
    } else if (_index.firstMatch(statement) case final match?) {
      table = match[2]!;
      final found = await _executor.rawQuery(
        "SELECT sql FROM sqlite_master WHERE type = 'index' "
        'AND lower(name) = lower(?)',
        [match[1]],
      );
      final sql = found.firstOrNull?['sql'] as String?;
      done = sql != null && _normalized(sql) == _normalized(statement);
    } else {
      return false;
    }
    if (done) _ahead.add(table.toLowerCase());
    return done;
  }

  Future<Set<String>> _columns(String table) async => {
    for (final row in await _executor.rawQuery(
      'PRAGMA table_xinfo("$table")',
    ))
      (row['name']! as String).toLowerCase(),
  };

  static String _normalized(String sql) => sql
      .toLowerCase()
      .replaceFirst(RegExp(r'if\s+not\s+exists'), '')
      .replaceAll(RegExp(r'["`\[\]\s]'), '');

  /// With foreign keys on, `DROP TABLE` first deletes all rows, and with them
  /// those that refer to them from other tables.
  Future<void> _beforeDrop(String table) async {
    if (!foreignKeys) return;
    final children = await _executor.rawQuery(
      'SELECT 1 FROM sqlite_master m, pragma_foreign_key_list(m.name) f '
      "WHERE m.type = 'table' AND lower(f.\"table\") = lower(?) LIMIT 1",
      [table],
    );
    if (children.isEmpty) return;
    _inTheWay = true;
    throw _ForeignKeysInTheWay();
  }
}
