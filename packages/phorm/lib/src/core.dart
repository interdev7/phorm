import 'dart:async';
import 'dart:isolate';

import 'package:meta/meta.dart';
import 'package:phorm/phorm.dart';
import 'package:phorm/src/join_query_builder.dart';

/// Callback signature for reporting errors together with their stack trace.
typedef ErrorCallback = void Function(Object, StackTrace);

/// Contract implemented by [PhormCore]: query building and transactions.
abstract interface class IPhormCore<T extends Model> {
  /// Builds the single-query JSON-aggregation SELECT for [T] and its
  /// relationships. See [PhormCore.buildJoinQuery].
  String getBuildJoinQuery({
    List<String>? columns,
    Attributes? attributes,
    List<Includable>? include,
    WhereBuilder? where,
    SortBuilder? sort,
    int? limit,
    int? offset,
    bool includeTotalCount = false,
    bool explainQueryPlan = false,
    bool distinct = false,
    List<String>? groupBy,
    WhereBuilder? having,
  });

  /// Runs [action] inside a database transaction.
  Future<R> transaction<R>(Future<R> Function(DatabaseExecutor txn) action);
}

// =======================================================
// PHORM CORE v1.0 🚀
// =======================================================
///
/// A flexible, generic CRUD service for SQLite databases in Flutter/Dart.
/// Supports soft deletes, automatic timestamps, batch operations,
/// advanced querying, and schema management. Extend this class for your models (T extends Model).
///
/// **Key Features:**
/// - Lazy database initialization
/// - Automatic `created_at` / `updated_at` handling
/// - Soft delete via `deleted_at` timestamp
/// - Bulk operations in transactions for performance
/// - Integration with [WhereBuilder] and [SortBuilder] for complex queries
/// - Optional indexes and custom onCreate/onUpgrade hooks
class PhormCore<T extends Model> implements IPhormCore<T> {
  /// Creates a new PhormCore instance.
  ///
  /// **Example:**
  /// ```dart
  /// final userService = PhormCore<User>(table: userTable, dbManager: db);
  /// ```
  PhormCore({required this.dbManager, required this.table});

  /// Starts a fluent query chain.
  ///
  /// **Example:**
  /// ```dart
  /// await userService.where(PostTable.title.like('%Hello%')).get();
  /// ```
  PhormQuery<T> where(PhormCondition condition) {
    return PhormQuery<T>(this).where(condition);
  }

  /// Starts an empty fluent query chain (all records).
  PhormQuery<T> get query => PhormQuery<T>(this);

  /// The database manager instance for this service.
  final PhormDatabase dbManager;

  /// The table configuration (name, schema, fromJson, primary key, soft delete)
  final Table<T> table;

  // -------------------------------------------------------
  // DATABASE
  // -------------------------------------------------------

  /// Getter for the underlying [DatabaseExecutor] instance.
  ///
  /// **Usage Note:** Avoid direct access; use CRUD methods instead.
  Future<DatabaseExecutor> get database => dbManager.executor;

  // -------------------------------------------------------
  // TIMESTAMPS ⏰
  // -------------------------------------------------------

  /// Filters data to match table columns and adds automatic timestamps.
  Map<String, dynamic> _prepareDataForDb(
    Map<String, dynamic> json, {
    bool isInsert = false,
  }) {
    final result = <String, dynamic>{};

    for (final col in table.columns) {
      if (json.containsKey(col)) {
        result[col] = json[col];
      }
    }

    if (json.containsKey('deleted_at')) {
      result['deleted_at'] = json['deleted_at'];
    }

    if (!table.timestamps) return result;

    final now = DateTime.now().toUtc().toIso8601String();
    if (isInsert) {
      // Strip autoincrement PK when 0 or null — let SQLite assign it.
      if (table.autoIncrement) {
        final pkValue = result[table.primaryKey];
        if (pkValue == null || pkValue == 0) {
          result.remove(table.primaryKey);
        }
      }

      if (json['created_at'] != null) {
        result['created_at'] = json['created_at'];
      } else {
        result['created_at'] = now;
      }
    } else {
      // Do not update created_at when updating an existing record
      result.remove('created_at');
    }
    result['updated_at'] = now;
    return result;
  }

  /// Safely builds the primary key WHERE clause using the active SQL dialect.
  String _pkWhereClause() {
    final escapedPk = dbManager.dialect.escapeIdentifier(table.primaryKey);
    final placeholder = dbManager.dialect.compilePlaceholder(1);
    return '$escapedPk = $placeholder';
  }

  // -------------------------------------------------------
  // CRUD 📝
  // -------------------------------------------------------

  /// Inserts a single item asynchronously.
  /// Automatically sets timestamps.
  /// Returns the row ID.
  ///
  /// **Example:**
  /// ```dart
  /// final id = await userService.insert(User(id: '1', name: 'John'));
  /// print('Inserted ID: $id');
  /// ```
  Future<int> insert(T item, {DatabaseExecutor? executor}) async {
    final db = executor ?? await database;
    final json = _prepareDataForDb(item.toJson(), isInsert: true);
    final res = await dbManager.logAction('INSERT INTO ${table.name}', [
      json,
    ], () => db.insert(table.name, json));
    return res;
  }

  /// Updates a single item asynchronously by primary key.
  /// Automatically updates `updated_at`.
  ///
  /// **Example:**
  /// ```dart
  /// final rows = await userService.update(User(id: '1', name: 'John Updated'));
  /// print('Updated rows: $rows');
  /// ```
  Future<int> update(T item, {DatabaseExecutor? executor}) async {
    final db = executor ?? await database;
    final json = _prepareDataForDb(item.toJson());
    final res = await dbManager.logAction(
      'UPDATE ${table.name}',
      [json, item.toJson()[table.primaryKey]],
      () => db.update(
        table.name,
        json,
        where: _pkWhereClause(),
        whereArgs: [item.toJson()[table.primaryKey]],
      ),
    );
    return res;
  }

  /// Builds upserts that update an existing row **in place**.
  ///
  /// `INSERT OR REPLACE` deletes the old row first, which fires
  /// `ON DELETE CASCADE` and takes the related rows with it. This statement
  /// never deletes anything.
  ///
  /// The returned function keeps its last statement: the items of a batch
  /// nearly always have the same columns, so the SQL is put together once.
  (String, List<Object?>) Function(T item) _upsertBuilder() {
    List<String>? lastColumns;
    bool? lastStamped;
    var sql = '';

    return (item) {
      final json = item.toJson();
      final data = _prepareDataForDb(json, isInsert: true);
      // A stamp made up for a new row says nothing about an existing one.
      final stamped = table.timestamps && json['created_at'] == null;

      if (stamped != lastStamped || !_sameKeys(lastColumns, data)) {
        lastColumns = data.keys.toList();
        lastStamped = stamped;
        sql = _upsertSql(lastColumns!, keepCreatedAt: stamped);
      }
      return (sql, data.values.toList());
    };
  }

  static bool _sameKeys(List<String>? columns, Map<String, dynamic> data) {
    if (columns == null || columns.length != data.length) return false;
    var i = 0;
    for (final key in data.keys) {
      if (columns[i++] != key) return false;
    }
    return true;
  }

  String _upsertSql(List<String> columns, {required bool keepCreatedAt}) {
    final dialect = dbManager.dialect;
    String esc(String name) => dialect.escapeIdentifier(name);

    final placeholders = [
      for (var i = 1; i <= columns.length; i++) dialect.compilePlaceholder(i),
    ];
    final updates = [
      for (final column in columns)
        if (column != table.primaryKey &&
            !(keepCreatedAt && column == 'created_at'))
          '${esc(column)} = excluded.${esc(column)}',
      // Upserting a soft-deleted record brings it back.
      if (table.paranoid && !columns.contains('deleted_at'))
        '${esc('deleted_at')} = NULL',
    ];
    final action =
        updates.isEmpty ? 'DO NOTHING' : 'DO UPDATE SET ${updates.join(', ')}';

    return 'INSERT INTO ${esc(table.name)} (${columns.map(esc).join(', ')}) '
        'VALUES (${placeholders.join(', ')}) '
        'ON CONFLICT (${esc(table.primaryKey)}) $action';
  }

  /// Inserts [item], or updates the row that already has its primary key.
  ///
  /// The existing row is updated in place, so related rows are untouched.
  /// Columns missing from `toJson()` and an automatic `created_at` keep their
  /// stored values; a soft-deleted record is restored. A conflict on any other
  /// unique column throws instead of deleting the row that holds the value.
  ///
  /// **Example:**
  /// ```dart
  /// await userService.upsert(User(id: '1', name: 'John'));
  /// ```
  Future<void> upsert(T item, {DatabaseExecutor? executor}) async {
    final db = executor ?? await database;
    final (sql, args) = _upsertBuilder()(item);
    await dbManager.logAction(
      'UPSERT ${table.name}',
      args,
      () => db.execute(sql, args),
    );
  }

  // -------------------------------------------------------
  // NESTED WRITES 🌳
  // -------------------------------------------------------

  /// Inserts [item] together with its related child models in a single
  /// transaction — the write-side counterpart of eager loading.
  ///
  /// [children] maps a relationship (by related table name, as in `include`)
  /// to the child models to insert. For `HasMany`/`HasOne` each child's
  /// foreign key is set to the parent's local key automatically. For
  /// `ManyToMany` the related models are inserted and pivot rows are created.
  /// `BelongsTo` relationships are rejected — insert the parent first instead.
  ///
  /// Returns the parent's insert row id. If any insert fails, the whole
  /// transaction is rolled back.
  ///
  /// **Example:**
  /// ```dart
  /// await Users.insertWith(user, {
  ///   'posts': [post1, post2],
  ///   'tags': [tagA], // ManyToMany: inserts tagA + pivot row
  /// });
  /// ```
  Future<int> insertWith(
    T item,
    Map<String, List<Model>> children, {
    DatabaseExecutor? executor,
  }) async {
    if (executor != null) return _insertWith(executor, item, children);
    return transaction((txn) => _insertWith(txn, item, children));
  }

  Future<int> _insertWith(
    DatabaseExecutor txn,
    T item,
    Map<String, List<Model>> children,
  ) async {
    final parentRowId = await insert(item, executor: txn);
    final parentJson = item.toJson();

    for (final entry in children.entries) {
      final relName = entry.key;
      final rel =
          table.relationships.where((r) {
            final model = r.model;
            if (model is String) return model == relName;
            if (model is Type) return _findTable(model)?.name == relName;
            return false;
          }).firstOrNull;
      if (rel == null) {
        throw ArgumentError(
          'insertWith: table "${table.name}" has no relationship to '
          '"$relName". Available: '
          '${table.relationships.map((r) => r.model).join(', ')}.',
        );
      }
      if (rel is BelongsTo) {
        throw ArgumentError(
          'insertWith: "$relName" is a BelongsTo relationship — the parent '
          'row must exist before ${table.name}; insert it first.',
        );
      }

      final relatedTable = _findTable(rel.model);
      if (relatedTable == null) {
        throw ArgumentError(
          'insertWith: related table for "$relName" is not registered '
          'in the database.',
        );
      }

      // Parent side of the link; for a fresh autoincrement PK fall back to
      // the row id returned by the insert.
      Object? parentKey = parentJson[rel.localKey];
      if ((parentKey == null || parentKey == 0) &&
          rel.localKey == table.primaryKey &&
          table.autoIncrement) {
        parentKey = parentRowId;
      }
      if (parentKey == null) {
        throw ArgumentError(
          'insertWith: parent value for "${rel.localKey}" is null — cannot '
          'link "$relName" children.',
        );
      }

      final childCore = PhormCore<Model>(
        dbManager: dbManager,
        table: relatedTable,
      );

      if (rel is ManyToMany) {
        for (final child in entry.value) {
          final childRowId = await childCore.insert(child, executor: txn);
          Object? childKey = child.toJson()[rel.relatedLocalKey];
          if ((childKey == null || childKey == 0) &&
              rel.relatedLocalKey == relatedTable.primaryKey &&
              relatedTable.autoIncrement) {
            childKey = childRowId;
          }
          final pivotRow = {
            rel.foreignKey: parentKey,
            rel.relatedKey: childKey,
          };
          await dbManager.logAction('INSERT INTO ${rel.pivotTable}', [
            pivotRow,
          ], () => txn.insert(rel.pivotTable, pivotRow));
        }
      } else {
        // HasMany / HasOne: stamp the foreign key onto each child.
        for (final child in entry.value) {
          final json = childCore._prepareDataForDb(
            child.toJson(),
            isInsert: true,
          );
          json[rel.foreignKey] = parentKey;
          await dbManager.logAction('INSERT INTO ${relatedTable.name}', [
            json,
          ], () => txn.insert(relatedTable.name, json));
        }
      }
    }

    return parentRowId;
  }

  // -------------------------------------------------------
  // DELETE / SOFT DELETE 🗑️
  // -------------------------------------------------------

  /// Deletes a single item asynchronously.
  /// If soft delete enabled, sets `deleted_at`.
  ///
  /// **Example:**
  /// ```dart
  /// await userService.delete('1'); // soft delete
  /// ```
  Future<int> delete(
    Object id, {
    bool force = false,
    DatabaseExecutor? executor,
  }) async {
    final db = executor ?? await database;
    if (!table.paranoid || force) {
      final res = await dbManager.logAction('DELETE FROM ${table.name}', [
        id,
      ], () => db.delete(table.name, where: _pkWhereClause(), whereArgs: [id]));
      return res;
    }
    final res = await dbManager.logAction(
      'SOFT DELETE ${table.name}',
      [id],
      () => db.update(
        table.name,
        _prepareDataForDb({
          'deleted_at': DateTime.now().toUtc().toIso8601String(),
        }),
        where: _pkWhereClause(),
        whereArgs: [id],
      ),
    );
    return res;
  }

  /// Restores a soft-deleted item asynchronously.
  ///
  /// **Example:**
  /// ```dart
  /// await userService.restore('1');
  /// ```
  Future<int> restore(Object id, {DatabaseExecutor? executor}) async {
    if (!table.paranoid) throw StateError('Soft delete not enabled');
    final db = executor ?? await database;
    final res = await db.update(
      table.name,
      _prepareDataForDb({'deleted_at': null}),
      where: _pkWhereClause(),
      whereArgs: [id],
    );
    return res;
  }

  // -------------------------------------------------------
  // BULK OPERATIONS 📦
  // -------------------------------------------------------

  /// Inserts multiple items in a batch asynchronously.
  ///
  /// Like every batch, it is all or nothing and returns the number of items
  /// it was given. With the `txn` of an open transaction as [executor] it is
  /// part of that transaction; if it fails, only its own writes are undone.
  Future<int> insertBatch(List<T> items, {DatabaseExecutor? executor}) async {
    if (items.isEmpty) return 0;
    final db = executor ?? await database;
    final count = await dbManager.logAction(
      'INSERT BATCH ${table.name}',
      [items.length],
      () async {
        final batch = db.batch();
        for (final item in items) {
          batch.insert(
            table.name,
            _prepareDataForDb(item.toJson(), isInsert: true),
          );
        }
        await batch.commit(noResult: true);
        return items.length;
      },
    );
    return count;
  }

  /// Updates multiple items in a batch asynchronously.
  Future<int> updateBatch(List<T> items, {DatabaseExecutor? executor}) async {
    if (items.isEmpty) return 0;
    final db = executor ?? await database;
    final count = await dbManager.logAction(
      'UPDATE BATCH ${table.name}',
      [items.length],
      () async {
        final batch = db.batch();
        for (final item in items) {
          batch.update(
            table.name,
            _prepareDataForDb(item.toJson()),
            where: _pkWhereClause(),
            whereArgs: [item.toJson()[table.primaryKey]],
          );
        }
        await batch.commit(noResult: true);
        return items.length;
      },
    );
    return count;
  }

  /// Upserts multiple items in a batch asynchronously.
  ///
  /// Each item behaves as in [upsert]; if one fails, none are written.
  Future<int> upsertBatch(List<T> items, {DatabaseExecutor? executor}) async {
    if (items.isEmpty) return 0;
    final db = executor ?? await database;
    final count = await dbManager.logAction(
      'UPSERT BATCH ${table.name}',
      [items.length],
      () async {
        final batch = db.batch();
        final build = _upsertBuilder();
        for (final item in items) {
          final (sql, args) = build(item);
          batch.rawInsert(sql, args);
        }
        await batch.commit(noResult: true);
        return items.length;
      },
    );
    return count;
  }

  /// Deletes multiple items in a batch asynchronously.
  Future<int> deleteBatch(
    List<Object> ids, {
    bool force = false,
    DatabaseExecutor? executor,
  }) async {
    if (ids.isEmpty) return 0;
    final db = executor ?? await database;
    final count = await dbManager.logAction(
      'DELETE BATCH ${table.name}',
      [ids.length],
      () async {
        final batch = db.batch();
        if (!table.paranoid || force) {
          for (final id in ids) {
            batch.delete(table.name, where: _pkWhereClause(), whereArgs: [id]);
          }
        } else {
          for (final id in ids) {
            batch.update(
              table.name,
              _prepareDataForDb({
                'deleted_at': DateTime.now().toUtc().toIso8601String(),
              }),
              where: _pkWhereClause(),
              whereArgs: [id],
            );
          }
        }
        await batch.commit(noResult: true);
        return ids.length;
      },
    );
    return count;
  }

  /// Restores multiple soft-deleted items in a batch asynchronously.
  Future<int> restoreBatch(
    List<Object> ids, {
    DatabaseExecutor? executor,
  }) async {
    if (!table.paranoid) {
      throw StateError('Restore not supported on non-paranoid tables.');
    }
    if (ids.isEmpty) return 0;
    final db = executor ?? await database;
    final count = await dbManager.logAction(
      'RESTORE BATCH ${table.name}',
      [ids.length],
      () async {
        final batch = db.batch();
        for (final id in ids) {
          batch.update(
            table.name,
            _prepareDataForDb({'deleted_at': null}),
            where: _pkWhereClause(),
            whereArgs: [id],
          );
        }
        await batch.commit(noResult: true);
        return ids.length;
      },
    );
    return count;
  }

  // -------------------------------------------------------
  // READ 🔍
  // -------------------------------------------------------

  /// Reads a single item asynchronously by primary key.
  ///
  /// **Example:**
  /// ```dart
  /// final user = await userService.readOne('1', include: ['posts']);
  /// ```
  Future<T?> readOne(
    Object id, {
    List<String>? columns,
    Attributes? attributes,
    bool withDeleted = false,
    List<Includable>? include,
    DatabaseExecutor? executor,
  }) async {
    final db = executor ?? await database;
    final where = WhereBuilder().eq(table.primaryKey, id);
    if (table.paranoid && !withDeleted) {
      where.isNull('${table.name}.deleted_at');
    }

    final sql = buildJoinQuery(
      columns: columns,
      attributes: attributes,
      include: include,
      where: where,
      limit: 1,
    );

    final result = await dbManager.logAction(
      sql,
      where.args,
      () => db.rawQuery(sql, where.args),
    );
    if (result.isEmpty) return null;

    final row = _unflattenRow(Map<String, dynamic>.from(result.first));

    return table.fromJson(row);
  }

  Table? _findTable(dynamic model) {
    if (model is String) {
      return dbManager.tables.where((t) => t.name == model).firstOrNull;
    }
    if (model is Type) {
      return dbManager.tables.where((t) => t.type == model).firstOrNull;
    }
    return null;
  }

  /// Unflattens a database row that contains aliased columns from JOINs.
  /// Converts 'table__column' into {'table': {'column': value}}.
  static Map<String, dynamic> _unflattenRow(Map<String, dynamic> row) {
    final result = <String, dynamic>{};
    row.forEach((key, value) {
      if (key.contains('__')) {
        final parts = key.split('__');
        var current = result;
        for (var i = 0; i < parts.length - 1; i++) {
          final part = parts[i];
          current =
              current.putIfAbsent(part, () => <String, dynamic>{})
                  as Map<String, dynamic>;
        }
        current[parts.last] = _tryParseJson(value);
      } else {
        result[key] = _tryParseJson(value);
      }
    });
    return result;
  }

  static dynamic _tryParseJson(dynamic value) {
    if (value is String && (value.startsWith('[') || value.startsWith('{'))) {
      try {
        return jsonDecode(value);
      } on FormatException {
        return value;
      }
    }
    return value;
  }

  /// Builds a single SQL query for relationships using JOINs and JSON aggregation.
  ///
  /// Delegates to [JoinQueryBuilder]; kept here as the public entry point.
  @visibleForTesting
  String buildJoinQuery({
    List<String>? columns,
    Attributes? attributes,
    List<Includable>? include,
    WhereBuilder? where,
    SortBuilder? sort,
    int? limit,
    int? offset,
    bool includeTotalCount = false,
    bool explainQueryPlan = false,
    bool distinct = false,
    List<String>? groupBy,
    WhereBuilder? having,
  }) {
    return JoinQueryBuilder(dbManager: dbManager, table: table).build(
      columns: columns,
      attributes: attributes,
      include: include,
      where: where,
      sort: sort,
      limit: limit,
      offset: offset,
      includeTotalCount: includeTotalCount,
      explainQueryPlan: explainQueryPlan,
      distinct: distinct,
      groupBy: groupBy,
      having: having,
    );
  }

  /// Checks existence by primary key.
  /// Corrected: properly returns true/false.
  ///
  /// **Example:**
  /// ```dart
  /// final exists = await userService.exists('1');
  /// ```
  Future<bool> exists(
    Object id, {
    bool withDeleted = false,
    DatabaseExecutor? executor,
  }) async {
    final db = executor ?? await database;
    final where = WhereBuilder().eq(table.primaryKey, id);
    if (table.paranoid && !withDeleted) {
      where.isNull('${table.name}.deleted_at');
    }
    final result = await dbManager.logAction(
      'EXISTS in ${table.name}',
      [id, ...where.args],
      () => db.query(
        table.name,
        columns: [table.primaryKey],
        where: where.build(dbManager.dialect),
        whereArgs: where.args,
        limit: 1,
      ),
    );
    return result.isNotEmpty;
  }

  // -------------------------------------------------------
  // AGGREGATES 📊
  // -------------------------------------------------------

  Future<num> _aggregate(
    String function,
    String column, {
    WhereBuilder? where,
    DatabaseExecutor? executor,
  }) async {
    final db = executor ?? await database;
    final d = dbManager.dialect;
    final effectiveWhere = where?.copy() ?? WhereBuilder();
    if (table.paranoid && !effectiveWhere.hasConditionOn('deleted_at')) {
      effectiveWhere.isNull('${table.name}.deleted_at');
    }

    // Escape the column name unless it's a wildcard (*)
    final escColumn = column == '*' ? '*' : d.escapeIdentifier(column);
    final escTable = d.escapeIdentifier(table.name);
    var sql = 'SELECT $function($escColumn) as val FROM $escTable';

    // Add joins if WhereBuilder uses related tables
    if (effectiveWhere.isNotEmpty) {
      final joinTableNames = <String>{};
      for (final col in effectiveWhere.usedColumns) {
        if (col.contains('.')) joinTableNames.add(col.split('.').first);
      }
      for (final relName in joinTableNames) {
        final rel =
            table.relationships
                .where(
                  (r) =>
                      (r.model is String
                          ? r.model == relName
                          : (dbManager.tables
                                  .where((t) => t.type == r.model)
                                  .firstOrNull
                                  ?.name ==
                              relName)),
                )
                .firstOrNull;

        if (rel != null) {
          final relatedTable = _findTable(rel.model);
          if (relatedTable != null) {
            final escRelated = d.escapeIdentifier(relatedTable.name);
            if (rel is HasMany || rel is HasOne) {
              final escForeign = d.escapeIdentifier(
                '${relatedTable.name}.${rel.foreignKey}',
              );
              final escLocal = d.escapeIdentifier(
                '${table.name}.${rel.localKey}',
              );
              sql += ' LEFT JOIN $escRelated ON $escForeign = $escLocal';
            } else if (rel is BelongsTo) {
              final escRelatedLocal = d.escapeIdentifier(
                '${relatedTable.name}.${rel.localKey}',
              );
              final escForeign = d.escapeIdentifier(
                '${table.name}.${rel.foreignKey}',
              );
              sql += ' LEFT JOIN $escRelated ON $escRelatedLocal = $escForeign';
            }
          }
        }
      }

      sql += ' WHERE ${effectiveWhere.build(d)}';
    }

    final result = await dbManager.logAction(
      sql,
      effectiveWhere.args,
      () => db.rawQuery(sql, effectiveWhere.args),
    );
    if (result.isEmpty) return 0;
    return (result.first['val'] as num?) ?? 0;
  }

  /// Calculates the total count of rows matching the given condition.
  ///
  /// **Example:**
  /// ```dart
  /// final total = await userService.count(where: WhereBuilder().gt('age', 18));
  /// ```
  Future<int> count({
    Object? column,
    WhereBuilder? where,
    DatabaseExecutor? executor,
  }) async {
    final colStr = column?.toString() ?? '*';
    final result = await _aggregate(
      'COUNT',
      colStr,
      where: where,
      executor: executor,
    );
    return result.toInt();
  }

  /// Calculates the sum of a specific column.
  ///
  /// **Example:**
  /// ```dart
  /// final totalPoints = await scoreService.sum('points');
  /// ```
  Future<num> sum(
    Object column, {
    WhereBuilder? where,
    DatabaseExecutor? executor,
  }) => _aggregate('SUM', column.toString(), where: where, executor: executor);

  /// Calculates the average of a specific column.
  ///
  /// **Example:**
  /// ```dart
  /// final averageAge = await userService.avg('age');
  /// ```
  Future<num> avg(
    Object column, {
    WhereBuilder? where,
    DatabaseExecutor? executor,
  }) => _aggregate('AVG', column.toString(), where: where, executor: executor);

  /// Finds the minimum value of a specific column.
  ///
  /// **Example:**
  /// ```dart
  /// final minScore = await scoreService.min('score');
  /// ```
  Future<num> min(
    Object column, {
    WhereBuilder? where,
    DatabaseExecutor? executor,
  }) => _aggregate('MIN', column.toString(), where: where, executor: executor);

  /// Finds the maximum value of a specific column.
  ///
  /// **Example:**
  /// ```dart
  /// final maxScore = await scoreService.max('score');
  /// ```
  Future<num> max(
    Object column, {
    WhereBuilder? where,
    DatabaseExecutor? executor,
  }) => _aggregate('MAX', column.toString(), where: where, executor: executor);

  // -------------------------------------------------------
  // READ ALL 🔍
  // -------------------------------------------------------

  /// Executes the join query and returns the raw (unparsed) rows.
  ///
  /// This is the row-level counterpart of [readAll]: the same soft-delete
  /// handling and SQL building, but no model mapping — useful for grouped or
  /// aggregate queries (`groupBy`/`having`) whose rows are not full models.
  Future<List<Map<String, Object?>>> readRows({
    bool includeTotalCount = false,
    int? limit = 20,
    int offset = 0,
    WhereBuilder? where,
    SortBuilder? sort,
    List<String>? columns,
    Attributes? attributes,
    bool withDeleted = false,
    bool onlyDeleted = false,
    List<Includable>? include,
    DatabaseExecutor? executor,
    bool distinct = false,
    List<String>? groupBy,
    WhereBuilder? having,
  }) async {
    final db = executor ?? await database;
    final effectiveWhere = where?.copy() ?? WhereBuilder();

    if (table.paranoid) {
      if (onlyDeleted) {
        effectiveWhere.isNotNull('${table.name}.deleted_at');
      } else if (!withDeleted && !effectiveWhere.hasConditionOn('deleted_at')) {
        effectiveWhere.isNull('${table.name}.deleted_at');
      }
    }

    final sql = buildJoinQuery(
      columns: columns,
      attributes: attributes,
      include: include,
      where: effectiveWhere,
      sort: sort,
      limit: limit,
      offset: offset,
      includeTotalCount: includeTotalCount,
      distinct: distinct,
      groupBy: groupBy,
      having: having,
    );

    // HAVING arguments bind after the WHERE arguments, matching the
    // placeholder order produced by the shared ParamIndex in buildJoinQuery.
    final args = [...effectiveWhere.args, ...?having?.args];

    return dbManager.logAction(sql, args, () => db.rawQuery(sql, args));
  }

  /// Columnar variant of [readRows]: returns the result set as column names
  /// plus positional value rows when the executor supports it, or `null`
  /// when it doesn't. Same soft-delete and argument semantics as [readRows].
  Future<ColumnarRows?> _readRowsColumnar({
    bool includeTotalCount = false,
    int? limit = 20,
    int offset = 0,
    WhereBuilder? where,
    SortBuilder? sort,
    List<String>? columns,
    Attributes? attributes,
    bool withDeleted = false,
    bool onlyDeleted = false,
    DatabaseExecutor? executor,
    bool distinct = false,
    List<String>? groupBy,
    WhereBuilder? having,
  }) async {
    final db = executor ?? await database;
    if (db is! ColumnarQueryExecutor) return null;
    final columnarDb = db as ColumnarQueryExecutor;

    final effectiveWhere = where?.copy() ?? WhereBuilder();
    if (table.paranoid) {
      if (onlyDeleted) {
        effectiveWhere.isNotNull('${table.name}.deleted_at');
      } else if (!withDeleted && !effectiveWhere.hasConditionOn('deleted_at')) {
        effectiveWhere.isNull('${table.name}.deleted_at');
      }
    }

    final sql = buildJoinQuery(
      columns: columns,
      attributes: attributes,
      where: effectiveWhere,
      sort: sort,
      limit: limit,
      offset: offset,
      includeTotalCount: includeTotalCount,
      distinct: distinct,
      groupBy: groupBy,
      having: having,
    );
    final args = [...effectiveWhere.args, ...?having?.args];

    return dbManager.logAction(
      sql,
      args,
      () => columnarDb.rawQueryColumnar(sql, args),
    );
  }

  /// Shared query execution for [readAll] and [readAllWithCount].
  Future<({List<T> data, int count})> _fetchRows({
    required bool includeTotalCount,
    int? limit = 20,
    int offset = 0,
    WhereBuilder? where,
    SortBuilder? sort,
    List<String>? columns,
    Attributes? attributes,
    bool withDeleted = false,
    bool onlyDeleted = false,
    List<Includable>? include,
    DatabaseExecutor? executor,
    bool distinct = false,
    List<String>? groupBy,
    WhereBuilder? having,
  }) async {
    // Columnar fast path: without includes there are no aliased join columns
    // to unflatten, so rows can be mapped straight from positional values —
    // skipping the intermediate per-row map of the executor boundary.
    if (include == null || include.isEmpty) {
      final columnar = await _readRowsColumnar(
        includeTotalCount: includeTotalCount,
        limit: limit,
        offset: offset,
        where: where,
        sort: sort,
        columns: columns,
        attributes: attributes,
        withDeleted: withDeleted,
        onlyDeleted: onlyDeleted,
        executor: executor,
        distinct: distinct,
        groupBy: groupBy,
        having: having,
      );
      if (columnar != null) {
        return _parseColumnar(columnar, includeTotalCount: includeTotalCount);
      }
    }

    final rows = await readRows(
      includeTotalCount: includeTotalCount,
      limit: limit,
      offset: offset,
      where: where,
      sort: sort,
      columns: columns,
      attributes: attributes,
      withDeleted: withDeleted,
      onlyDeleted: onlyDeleted,
      include: include,
      executor: executor,
      distinct: distinct,
      groupBy: groupBy,
      having: having,
    );

    List<T> data;
    try {
      final threshold = dbManager.isolateThreshold;
      if (rows.length > threshold) {
        // Use isolate for large datasets to keep UI thread responsive
        // We pass only necessary data to a static method to avoid capturing 'this' or local scope
        data = await _parseInIsolate<T>(rows, table.fromJson, table.name);
      } else {
        data =
            rows.map((r) {
              final unflattened = _unflattenRow(Map<String, dynamic>.from(r));
              return table.fromJson(unflattened);
            }).toList();
      }
    } catch (e, stack) {
      dbManager.logger?.error('Error parsing results', e, stack);
      rethrow;
    }

    final count =
        rows.isNotEmpty ? (rows.first['total_count'] as int? ?? 0) : 0;

    return (data: data, count: count);
  }

  /// Maps a columnar result set into models, using a background isolate for
  /// large sets (columnar data is much cheaper to copy across than maps).
  Future<({List<T> data, int count})> _parseColumnar(
    ColumnarRows columnar, {
    required bool includeTotalCount,
  }) async {
    final rows = columnar.rows;
    List<T> data;
    try {
      final binder = table.rowBinder;
      if (rows.length > dbManager.isolateThreshold) {
        data =
            binder != null
                ? await _bindColumnarInIsolate<T>(
                  columnar.columns,
                  rows,
                  binder,
                )
                : await _parseColumnarInIsolate<T>(
                  columnar.columns,
                  rows,
                  table.fromJson,
                );
      } else {
        data =
            binder != null
                ? _bindColumnarRows<T>(columnar.columns, rows, binder)
                : _parseColumnarRows<T>(columnar.columns, rows, table.fromJson);
      }
    } catch (e, stack) {
      dbManager.logger?.error('Error parsing results', e, stack);
      rethrow;
    }

    var count = 0;
    if (includeTotalCount && rows.isNotEmpty) {
      final countIndex = columnar.columns.indexOf('total_count');
      if (countIndex != -1) {
        count = rows.first[countIndex] as int? ?? 0;
      }
    }
    return (data: data, count: count);
  }

  /// Positional mapping via a generated [PhormRowBinder]: column indices are
  /// resolved once, then each row is built by direct list reads — no per-row
  /// map, no string-keyed lookups.
  static List<T> _bindColumnarRows<T extends Model>(
    List<String> columns,
    List<List<Object?>> rows,
    PhormRowBinder<T> binder,
  ) {
    final columnIndex = <String, int>{
      for (var c = 0; c < columns.length; c++) columns[c]: c,
    };
    final fromRow = binder(columnIndex);
    return List.generate(rows.length, (r) => fromRow(rows[r]), growable: false);
  }

  /// Isolate bridge for [_bindColumnarRows] (see [_parseColumnarInIsolate]
  /// for why this must be a static generic method).
  static Future<List<T>> _bindColumnarInIsolate<T extends Model>(
    List<String> columns,
    List<List<Object?>> rows,
    PhormRowBinder<T> binder,
  ) {
    return Isolate.run(() => _bindColumnarRows<T>(columns, rows, binder));
  }

  /// Static bridge so the [Isolate.run] closure captures only sendable
  /// arguments (a closure referencing the class type parameter would
  /// implicitly capture `this`, including the database manager).
  static Future<List<T>> _parseColumnarInIsolate<T extends Model>(
    List<String> columns,
    List<List<Object?>> rows,
    T Function(Map<String, dynamic>) fromJson,
  ) {
    return Isolate.run(() => _parseColumnarRows<T>(columns, rows, fromJson));
  }

  /// Builds one model per positional row; JSON-looking strings are decoded
  /// the same way as in the map-based path (nested object columns).
  static List<T> _parseColumnarRows<T extends Model>(
    List<String> columns,
    List<List<Object?>> rows,
    T Function(Map<String, dynamic>) fromJson,
  ) {
    final width = columns.length;
    return List.generate(rows.length, (r) {
      final row = rows[r];
      final map = <String, dynamic>{};
      for (var c = 0; c < width; c++) {
        map[columns[c]] = _tryParseJson(row[c]);
      }
      return fromJson(map);
    }, growable: false);
  }

  /// Internal helper for parsing rows in a background isolate.
  /// This is a static method to ensure it doesn't capture the instance state (this).
  static Future<List<T>> _parseInIsolate<T extends Model>(
    List<Map<String, Object?>> rows,
    T Function(Map<String, dynamic>) fromJson,
    String tableName,
  ) async {
    return Isolate.run(() {
      return rows.map((r) {
        final unflattened = _unflattenRow(Map<String, dynamic>.from(r));
        return fromJson(unflattened);
      }).toList();
    }, debugName: 'PHORM_IsolateParsing_$tableName');
  }

  /// Returns a page of items without a total count.
  ///
  /// Use [readAllWithCount] when you need the total number of matching rows
  /// for pagination UI.
  ///
  /// **Example:**
  /// ```dart
  /// final result = await userService.readAll(
  ///   where: WhereBuilder().eq('city', 'Sofia'),
  ///   limit: 20,
  ///   sort: SortBuilder().asc('first_name'),
  /// );
  /// for (final user in result.data) { ... }
  /// ```
  Future<Result<T>> readAll({
    int? limit = 20,
    int offset = 0,
    WhereBuilder? where,
    SortBuilder? sort,
    List<String>? columns,
    Attributes? attributes,
    bool withDeleted = false,
    bool onlyDeleted = false,
    List<Includable>? include,
    DatabaseExecutor? executor,
    bool distinct = false,
  }) async {
    final fetched = await _fetchRows(
      includeTotalCount: false,
      distinct: distinct,
      limit: limit,
      offset: offset,
      where: where,
      sort: sort,
      columns: columns,
      attributes: attributes,
      withDeleted: withDeleted,
      onlyDeleted: onlyDeleted,
      include: include,
      executor: executor,
    );
    return Result(data: fetched.data);
  }

  /// Returns a page of items **with** the total count of matching rows.
  ///
  /// Uses a single SQL query with `COUNT(*) OVER()` — no extra round-trip.
  /// The returned [ResultWithCount.count] reflects the total number of rows
  /// matching the [where] clause, regardless of [limit]/[offset].
  ///
  /// **Example:**
  /// ```dart
  /// final result = await userService.readAllWithCount(
  ///   where: WhereBuilder().eq('city', 'Sofia'),
  ///   limit: 20,
  ///   offset: 0,
  /// );
  /// print('Showing ${result.data.length} of ${result.count}');
  /// ```
  Future<ResultWithCount<T>> readAllWithCount({
    int? limit = 20,
    int offset = 0,
    WhereBuilder? where,
    SortBuilder? sort,
    List<String>? columns,
    Attributes? attributes,
    bool withDeleted = false,
    bool onlyDeleted = false,
    List<Includable>? include,
    DatabaseExecutor? executor,
    bool distinct = false,
  }) async {
    final fetched = await _fetchRows(
      includeTotalCount: true,
      distinct: distinct,
      limit: limit,
      offset: offset,
      where: where,
      sort: sort,
      columns: columns,
      attributes: attributes,
      withDeleted: withDeleted,
      onlyDeleted: onlyDeleted,
      include: include,
      executor: executor,
    );
    return ResultWithCount(data: fetched.data, count: fetched.count);
  }

  /// Executes operations in a transaction.
  ///
  /// **Example:**
  /// ```dart
  /// await userService.transaction((txn) async {
  ///   await txn.insert('users', {'id': '1', 'name': 'John'});
  ///   await txn.update('users', {'name': 'John Updated'}, where: 'id = ?', whereArgs: ['1']);
  /// });
  /// ```
  @override
  Future<R> transaction<R>(
    Future<R> Function(DatabaseExecutor txn) action,
  ) async {
    return dbManager.transaction(action);
  }

  /// **Internal Helper: Extract tables from Includable list**
  Set<String> _extractIncludedTables(List<Includable>? includes) {
    final tables = <String>{};
    if (includes == null) return tables;
    for (final inc in includes) {
      tables.add(inc.getTableName(dbManager.tables));
      if (inc.include != null) {
        tables.addAll(_extractIncludedTables(inc.include));
      }
    }
    return tables;
  }

  // -------------------------------------------------------
  // WATCHERS (STREAMS) 📡
  // -------------------------------------------------------

  /// Watches a single record by ID.
  /// Re-emits when the table or any specified dependencies change.
  ///
  /// **Parameters:**
  /// - `id`: The primary key of the record.
  /// - `include`: Relationships to eager load.
  /// - `attributes`: Column selection filter.
  /// - `withDeleted`: Whether to include soft-deleted record.
  /// - `dependencies`: Extra table names to watch for changes.
  Stream<T?> watchOne(
    Object id, {
    List<Includable>? include,
    Attributes? attributes,
    bool withDeleted = false,
    List<String>? dependencies,
  }) => _watch(
    'watchOne',
    {table.name, ..._extractIncludedTables(include), ...?dependencies},
    primaryKey: id,
    () => readOne(
      id,
      include: include,
      attributes: attributes,
      withDeleted: withDeleted,
    ),
  );

  /// Watches all records matching the filters.
  /// Re-emits when the table or any specified dependencies change.
  ///
  /// **Parameters:**
  /// - `where`: Filter conditions.
  /// - `sort`: Ordering.
  /// - `limit`: Max rows.
  /// - `offset`: Skip rows.
  /// - `include`: Relationships to eager load.
  /// - `attributes`: Column selection filter.
  /// - `withDeleted`: Whether to include soft-deleted records.
  /// - `onlyDeleted`: Return only soft-deleted records.
  /// - `dependencies`: Extra table names to watch for changes.
  Stream<List<T>> watchAll({
    WhereBuilder? where,
    SortBuilder? sort,
    int? limit,
    int? offset,
    List<Includable>? include,
    Attributes? attributes,
    bool withDeleted = false,
    bool onlyDeleted = false,
    List<String>? dependencies,
  }) => _watch(
    'watchAll',
    {table.name, ..._extractIncludedTables(include), ...?dependencies},
    () async {
      final result = await readAll(
        where: where,
        sort: sort,
        limit: limit ?? 20,
        offset: offset ?? 0,
        include: include,
        attributes: attributes,
        withDeleted: withDeleted,
        onlyDeleted: onlyDeleted,
      );
      return result.data;
    },
  );

  /// Emits what [read] returns, now and after every change of [tables].
  ///
  /// Changes that arrive while it is reading or paused lead to one more read,
  /// not to one each. Cancelling takes effect at once.
  Stream<R> _watch<R>(
    String kind,
    Set<String> tables,
    Future<R> Function() read, {
    Object? primaryKey,
  }) {
    late final StreamController<R> controller;
    StreamSubscription<String>? changes;
    int? watchId;
    var stale = true;
    var reading = false;
    var sourceDone = false;

    void finish() {
      unawaited(changes?.cancel());
      changes = null;
      _reportStreamDestroyed(watchId);
      watchId = null;
    }

    Future<void> refresh() async {
      if (reading) return;
      reading = true;
      try {
        while (stale && controller.hasListener && !controller.isPaused) {
          stale = false;
          final value = await read();
          if (!controller.hasListener) return;
          controller.add(value);
          _reportStreamEmitted(watchId);
        }
      } on Object catch (e, st) {
        if (!controller.hasListener) return;
        controller.addError(e, st);
        sourceDone = true;
      } finally {
        reading = false;
      }
      if (sourceDone && !controller.isClosed && !controller.isPaused) {
        finish();
        unawaited(controller.close());
      }
    }

    controller = StreamController<R>(
      onListen: () {
        watchId = _reportStreamCreated(kind, tables, primaryKey);
        // Before the first read, so that no change falls between the two.
        changes = dbManager.changeStream.listen(
          (changed) {
            if (!tables.contains(changed)) return;
            stale = true;
            unawaited(refresh());
          },
          onDone: () {
            sourceDone = true;
            unawaited(refresh());
          },
        );
        unawaited(refresh());
      },
      onResume: () => unawaited(refresh()),
      onCancel: finish,
    );
    return controller.stream;
  }

  /// Reports watch stream creation to [PhormInstrumentation], if attached.
  /// Returns the claimed watch id, or `null` when no tooling listens.
  int? _reportStreamCreated(
    String kind,
    Set<String> tablesToWatch,
    Object? primaryKey,
  ) {
    final instrumentation = PhormInstrumentation.instance;
    if (instrumentation == null) return null;
    final watchId = PhormInstrumentation.nextWatchId();
    instrumentation.streamCreated(
      StreamWatchEvent(
        id: watchId,
        kind: kind,
        table: table.name,
        dependencies: tablesToWatch.toList(growable: false),
        primaryKey: primaryKey,
      ),
    );
    return watchId;
  }

  void _reportStreamEmitted(int? watchId) {
    if (watchId != null) PhormInstrumentation.instance?.streamEmitted(watchId);
  }

  void _reportStreamDestroyed(int? watchId) {
    if (watchId != null) {
      PhormInstrumentation.instance?.streamDestroyed(watchId);
    }
  }

  @override
  String getBuildJoinQuery({
    List<String>? columns,
    Attributes? attributes,
    List<Includable>? include,
    WhereBuilder? where,
    SortBuilder? sort,
    int? limit,
    int? offset,
    bool includeTotalCount = false,
    bool explainQueryPlan = false,
    bool distinct = false,
    List<String>? groupBy,
    WhereBuilder? having,
  }) {
    return buildJoinQuery(
      columns: columns,
      attributes: attributes,
      include: include,
      where: where,
      sort: sort,
      limit: limit,
      offset: offset,
      includeTotalCount: includeTotalCount,
      explainQueryPlan: explainQueryPlan,
      distinct: distinct,
      groupBy: groupBy,
      having: having,
    );
  }
}
