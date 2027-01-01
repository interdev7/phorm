# DB Manager & Migrations

The `DB` class (provided by the **`phorm_sqlite`** package) manages the database connection lifecycle and schema migrations. It is built on top of `sqlite3` with an isolate-based architecture for non-blocking database operations, and adds a smart, idempotent migration tracking system using an internal `__phorm_migrations` table.

---

## Creating a DB Instance

To use the database manager, import `phorm_sqlite`:

```dart
import 'package:phorm_sqlite/phorm_sqlite.dart';
```

### Manual Version

```dart
final db = DB(
  databaseName: 'my_app.db',  // Stored at platform's default path
  version: 3,                  // Must be >= all migration versions
  tables: [usersTable, ordersTable],
);
```

> [!WARNING]
> If any table has a migration with `targetVersion > version`, `DB` throws `ArgumentError` at construction time. Always increment `version` when adding new migrations.

### Auto Version (Recommended)

Automatically determines the `version` as the maximum across all table migrations.

```dart
final db = DB.autoVersion(
  databaseName: 'my_app.db',
  tables: [usersTable, ordersTable],
);
// db.version == max(migration.targetVersion across all tables)
```

### In-Memory (for Testing)

```dart
final db = DB(
  databaseName: ':memory:',
  version: 1,
  tables: [usersTable],
);
```

---

## Lazy Initialization

The database connection is established **lazily** on first access. You don't need to call any `init()` method explicitly. The first operation on any `PhormCore` service triggers the database open.

```dart
// No manual init needed — triggers on first use
final user = await userService.readOne('id');
```

During initialization, the `DB` class:

1. Creates the `__phorm_migrations` tracking table.
2. Creates all registered tables from their `schema` strings.
3. Applies any pending migrations.

All of it is a single transaction, the version number included. If a migration
fails or the app is killed half-way, the file stays as it was and the next open
starts over.

<p align="center">
  <img src="../assets/diagrams/diagram_3.png" width="60%" alt="Phorm Architecture" />
</p>

---

## Migration System

PHORM uses a **versioned, idempotent migration system**. Each migration is tracked by a hash in the `__phorm_migrations` table and will never be applied twice.

### Defining Migrations

Migrations are defined using `MigrationBuilder` on a `Table` object.

```dart
final usersTable = Table<User>(
  name: 'users',
  schema: 'CREATE TABLE users (id TEXT PRIMARY KEY, name TEXT NOT NULL)',
  fromJson: User.fromJson,
).migrate()
  .addColumn(name: 'email', type: 'TEXT', version: 2)
  .addColumn(name: 'age', type: 'INTEGER', version: 2)
  .createIndex(name: 'idx_email', columns: ['email'], unique: true, version: 3)
  .build(); // Returns Table<User> with migrations attached
```

### Available Migration Operations

| Method              | SQL Generated                    | Parameters                                              |
| :------------------ | :------------------------------- | :------------------------------------------------------ |
| `.addColumn(...)`   | `ALTER TABLE ... ADD COLUMN ...` | `name`, `type`, `version`, `defaultValue?`, `nullable?` |
| `.createIndex(...)` | `CREATE INDEX ...`               | `name`, `columns`, `version`, `unique?`                 |
| `.dropIndex(...)`   | `DROP INDEX IF EXISTS ...`       | `name`, `version`                                       |
| `.custom(...)`      | Custom SQL                       | `description`, `version`, `migrate` callback            |

> [!TIP]
> `addColumn`'s `type` is a plain SQL type string — e.g. `'TEXT'`, `'INTEGER'`,
> `'REAL'`, `'VARCHAR(255)'`. (The old `SqlTypes.*` constants are deprecated.)

```dart
// Custom migration (arbitrary SQL)
.custom(
  description: 'Populate full_name from first+last',
  version: 4,
  migrate: (executor, table) async {
    await executor.execute(
      "UPDATE users SET full_name = first_name || ' ' || last_name",
    );
  },
)
```

### Version Lifecycle

```
New database      → creates all tables, applies all migrations v<=version
Older version     → creates new tables, applies migrations where v>oldVersion && v<=version
Same version      → nothing to apply
Newer version     → StateError, the file is left alone
```

> [!IMPORTANT]
> Migrations are applied in **version order**, then by `priority` within the same version. Default priority is 0. Lower priority number = applied first.

### New installs

Migrations also run on a new database, right after its tables are created. The
`schema` may be the original one or, as the generator makes it, that of the
current model: adding, renaming or dropping a column and creating an index are
skipped when the schema already has the result.

A `.custom()` migration does run on a new database, where its tables are empty.
If it reads a column that the current schema no longer has, it is skipped there
— provided another migration of the table shows that the schema is ahead.

### Rebuilding a table

SQLite cannot change a column's type or constraints, so the table is rebuilt:

```dart
.custom(
  description: 'Make email unique',
  version: 5,
  migrate: (db, table) async {
    await db.execute('CREATE TABLE users_new (id INTEGER PRIMARY KEY, email TEXT UNIQUE)');
    await db.execute('INSERT INTO users_new SELECT id, email FROM users');
    await db.execute('DROP TABLE users');
    await db.execute('ALTER TABLE users_new RENAME TO users');
  },
)
```

Rows of other tables that refer to this one are kept. When a migration drops a
table that others refer to, PHORM starts the upgrade over with foreign keys off,
so **its migrations may be called twice** (the first attempt is undone), and
`ON DELETE CASCADE` does not act in them. At the end, if the upgrade has left
rows without their parent, it is undone and a `StateError` is thrown.

---

## Automatic Additive Migrations (`autoMigrate`)

For purely **additive** model changes you can skip writing migrations entirely:

```dart
final db = DB.autoVersion(
  databaseName: 'app.db',
  tables: [usersTable, postsTable],
  autoMigrate: true, // off by default
);
```

On every open PHORM compares each table's live schema (`PRAGMA table_info`,
`sqlite_master`) with its generated `CREATE TABLE` schema and applies the safe
difference — **no version bump required**:

| Change in your model                | What happens                                    |
| :---------------------------------- | :---------------------------------------------- |
| New `@Schema` model registered      | Table is created                                |
| New nullable / defaulted `@Column`  | `ALTER TABLE ... ADD COLUMN` is executed        |
| New index / trigger in the schema   | Created if missing (checked by name)            |
| Removed field                       | ⚠️ Column kept as-is, warning logged            |
| `NOT NULL` column without `DEFAULT` | ⚠️ Skipped, warning logged                      |
| `UNIQUE` / `PRIMARY KEY` column     | ⚠️ Skipped (SQLite `ADD COLUMN` limitation)     |
| Default that is not a constant      | ⚠️ Skipped, warning logged (`CURRENT_TIMESTAMP`) |
| Type change / rename                | ⚠️ Not detected — write an explicit migration   |

Everything marked ⚠️ requires an explicit `TableMigration` — auto-migration is
strictly non-destructive and will never touch existing data. Explicit
migrations keep working alongside `autoMigrate` and remain the right tool for
data transforms (backfills, renames, type changes).

---

## DB Utility Methods

```dart
// Get list of all applied migrations (useful for debugging)
final history = await db.getAppliedMigrations();
// Returns: [{table_name, migration_version, description, applied_at}, ...]

// Get actual version stored in the database file
final fileVersion = await db.getCurrentFileVersion();

// Manually sync migration history (edge case)
await db.synchronizeHistory();

// Close the connection
await db.close();

// Delete and recreate the database (⚠️ TESTING ONLY)
await db.reset();
```

---

## Resolving Services / Repositories

To simplify Developer Experience (DX) and avoid manually passing tables and database managers, you can resolve a `PhormCore<T>` service directly from the `DB` manager using the `db.service<T>()` method:

```dart
final db = DB.autoVersion(
  databaseName: 'app.db',
  tables: [usersTable, ordersTable],
);

// Resolves PhormCore<User> and PhormCore<Order> automatically
final userService = db.service<User>();
final orderService = db.service<Order>();
```

> [!NOTE]
> The generic type `T` must correspond to a model of a `Table` registered in this `DB` instance. If the model type is not registered, a `StateError` is thrown.

---

## Downgrade Behavior

> [!CAUTION]
> When `DB.version` is **lower** than the version stored in the file — a newer app has opened it — PHORM throws a `StateError` and leaves the file alone.
>
> To start from scratch, for example in development, call `await db.reset()`: it deletes the database **with all its data**.

---

## Foreign Keys

PHORM enables `PRAGMA foreign_keys = ON` on every database open via `onConfigure`. This means:

- SQLite enforces referential integrity on your `FOREIGN KEY` constraints.
- Deleting a parent row that has related children will fail unless you've defined `ON DELETE CASCADE`.

> [!NOTE]
> The `@Schema` annotation and `phorm_generator` **automatically generate** `FOREIGN KEY` constraints in the `CREATE TABLE` SQL based on your `relationships` definition. There is no need to add them manually in the `schema` string.

---

## `__phorm_migrations` Table

PHORM creates this internal table automatically:

```sql
CREATE TABLE IF NOT EXISTS __phorm_migrations (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  table_name TEXT NOT NULL,
  migration_version INTEGER NOT NULL,
  migration_hash TEXT NOT NULL,
  description TEXT,
  applied_at TEXT NOT NULL,
  UNIQUE(table_name, migration_version, migration_hash)
)
```

A migration is identified by `(table_name, migration_version, migration_hash)`. The hash covers its version, description and priority, not its SQL. Once a database has reached a version, migrations of that version and below never run again, even if you edit them: add a new migration with a higher version instead.

> [!WARNING]
> Do not manually modify the `__phorm_migrations` table. Corrupting it can cause migrations to be skipped or applied twice.

---

## Complete Example

```dart
import 'package:phorm_sqlite/phorm_sqlite.dart';

// Define tables
final usersTable = Table<User>(
  name: 'users',
  schema: '''
    CREATE TABLE users (
      id TEXT PRIMARY KEY,
      first_name TEXT NOT NULL,
      email TEXT UNIQUE,
      created_at TEXT NOT NULL,
      updated_at TEXT,
      deleted_at TEXT
    );
    CREATE INDEX idx_users_email ON users(email);
  ''',
  fromJson: _$PhormUserFromJson,
  // These values are typically generated automatically!
  // The primaryKey is detected from the @ID annotation.
  primaryKey: 'id',
  paranoid: true,
  timestamps: true,
  columns: ['id', 'first_name', 'email', 'created_at', 'updated_at', 'deleted_at'],
).migrate()
  .addColumn(name: 'age', type: 'INTEGER', version: 2)
  .createIndex(name: 'idx_users_created', columns: ['created_at'], version: 3)
  .build();

// Create DB with auto-version
final db = DB.autoVersion(
  databaseName: 'production.db',
  tables: [usersTable],
);

// Create service (Recommended)
final userService = db.service<User>();
```
