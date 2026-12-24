import Foundation
import SQLite3

/// Errors that can occur during database operations.
enum JournalDatabaseError: Error, Equatable {
  case failedToOpenDatabase(String)
  case failedToCreateTable(String)
  case failedToInsert(String)
  case failedToUpdate(String)
  case failedToDelete(String)
  case failedToQuery(String)
  case failedToCopy(String)
  case invalidData(String)
  case databaseNotOpen
}

/// Surfaces the real SQLite reason + failing step via `localizedDescription`,
/// so a journal-open failure isn't diagnosed blind. This reason is both logged
/// in `makeJournalRepository` and shown in the on-device "Storage Error" alert
/// (#462), so it's a load-bearing part of the error-presentation path.
extension JournalDatabaseError: LocalizedError {
  var errorDescription: String? {
    switch self {
    case let .failedToOpenDatabase(message): "open failed: \(message)"
    case let .failedToCreateTable(message): "create-table failed: \(message)"
    case let .failedToInsert(message): "insert failed: \(message)"
    case let .failedToUpdate(message): "update failed: \(message)"
    case let .failedToDelete(message): "delete failed: \(message)"
    case let .failedToQuery(message): "query failed: \(message)"
    case let .failedToCopy(message): "safe copy failed: \(message)"
    case let .invalidData(message): "invalid data: \(message)"
    case .databaseNotOpen: "database not open"
    }
  }
}

/// Low-level SQLite database wrapper for journal entry storage.
///
/// This class provides direct SQLite operations using the C API via Foundation.
/// It's designed to be lightweight and efficient for watchOS constraints.
///
/// ## Thread Safety
/// The database is opened with SQLITE_OPEN_FULLMUTEX for multi-threaded safety.
/// However, operations should be coordinated through the repository layer
/// to ensure consistent state and avoid race conditions in business logic.
///
/// ## Schema Version
/// The database includes a version table for future migrations.
final class JournalDatabase {
  /// Current schema version for migration tracking.
  ///
  /// `migrateToV2`/`V3` are column-changing migrations. The former v4 step added
  /// analytics indexes only, now ensured on every open by `createIndexes()`
  /// (hence no `migrateToV4`). v5 is a data migration that rewrites the removed
  /// `entry_type = 'rest'` value to `'emotion'` (#435). v6 normalizes any
  /// out-of-range `sync_status` value back to `'pending'` (#472). v7 adds the
  /// `custom_strategy` table, which `createTables()` creates on any database
  /// that lacks it (hence no `migrateToV7`). v8 only adds: three empty columns
  /// on `journal_entry` and the `pending_change` table, and only once a checked
  /// copy of the journal exists (see `addSyncSchema()`).
  static let schemaVersion = 8

  /// The version a database keeps when the v8 step is put off.
  private static let versionBeforeSync = 7

  /// The columns v8 adds, in order. They go last, so earlier versions, which
  /// read columns by position, still find theirs where they expect them.
  private static let syncColumns = [
    "utc_offset_minutes INTEGER",
    "source TEXT",
    "deleted_at REAL",
  ]

  /// SQLite database pointer.
  private(set) var db: OpaquePointer?

  /// Path to the database file.
  let databasePath: String

  /// Why the v8 step was put off, or nil if it wasn't. The journal then works
  /// as it did before v8, and the next open tries again.
  private(set) var syncUpgradeFailure: String?

  /// Whether `journal_entry` has the columns v8 adds.
  private var hasSyncColumns = false

  /// Whether the database is currently open.
  var isOpen: Bool {
    db != nil
  }

  /// Creates a JournalDatabase instance with the specified path.
  ///
  /// - Parameter path: Path to the SQLite database file.
  ///   Defaults to the app's documents directory.
  init(path: String? = nil) {
    if let path {
      self.databasePath = path
    } else {
      let documentsPath = FileManager.default.urls(
        for: .documentDirectory,
        in: .userDomainMask
      ).first!
      self.databasePath = documentsPath.appendingPathComponent("journal.sqlite").path
    }
  }

  deinit {
    close()
  }

  /// Opens the database connection and creates tables if needed.
  ///
  /// - Throws: `JournalDatabaseError` if opening or setup fails.
  func open() throws {
    guard db == nil else { return }

    var dbPointer: OpaquePointer?
    let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
    let result = sqlite3_open_v2(databasePath, &dbPointer, flags, nil)

    guard result == SQLITE_OK else {
      let message = dbPointer != nil ? String(cString: sqlite3_errmsg(dbPointer)) : "Unknown error"
      // Clean up the pointer if it was allocated despite the error
      if let dbPointer {
        sqlite3_close(dbPointer)
      }
      throw JournalDatabaseError.failedToOpenDatabase(message)
    }

    guard let dbPointer else {
      throw JournalDatabaseError.failedToOpenDatabase("Database pointer is nil despite SQLITE_OK")
    }

    db = dbPointer
    // Before anything else touches the file, so the copy is of the journal
    // exactly as the last version left it.
    syncUpgradeFailure = try copyBeforeSyncUpgrade()
    try createTables()
    try migrate()
    // Indexes are created last, AFTER migrations have added every column they
    // reference (e.g. `entry_type`, added in v3). Creating them inside
    // `createTables()` — before `migrate()` — fails with "no such column:
    // entry_type" on a database carried across builds, because `CREATE TABLE
    // IF NOT EXISTS` is a no-op on the pre-existing old table and the column
    // isn't there yet. That threw, forcing the in-memory fallback (#451).
    try createIndexes()
  }

  /// Closes the database connection.
  func close() {
    guard let db else { return }
    sqlite3_close(db)
    self.db = nil
  }

  /// Copies a journal that predates v8 to a file beside it.
  ///
  /// Decided by the columns rather than the stored version: an earlier version
  /// of the app writes its own number back when it opens this file, and copying
  /// again then would replace the untouched copy with an upgraded one.
  ///
  /// - Returns: Why the copy failed, or nil if it worked or wasn't needed.
  private func copyBeforeSyncUpgrade() throws -> String? {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }
    let columns = try entryColumnNames()
    guard !columns.isEmpty, !Self.hasSyncColumns(in: columns) else { return nil }

    do {
      try JournalSafeCopy.make(of: db, at: JournalSafeCopy.path(for: databasePath))
      return nil
    } catch {
      return error.localizedDescription
    }
  }

  private static func hasSyncColumns(in columns: [String]) -> Bool {
    syncColumns.allSatisfy { definition in
      columns.contains { definition.hasPrefix($0 + " ") }
    }
  }

  /// The columns of `journal_entry`, or none if the table doesn't exist yet.
  private func entryColumnNames() throws -> [String] {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, "PRAGMA table_info(journal_entry)", -1, &statement, nil) == SQLITE_OK else {
      throw JournalDatabaseError.failedToQuery(String(cString: sqlite3_errmsg(db)))
    }
    defer { sqlite3_finalize(statement) }

    var names: [String] = []
    var result = sqlite3_step(statement)
    while result == SQLITE_ROW {
      if let name = sqlite3_column_text(statement, 1) {
        names.append(String(cString: name))
      }
      result = sqlite3_step(statement)
    }
    guard result == SQLITE_DONE else {
      throw JournalDatabaseError.failedToQuery(String(cString: sqlite3_errmsg(db)))
    }
    return names
  }

  /// Creates required tables if they don't exist.
  private func createTables() throws {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    // Schema version table.
    //
    // Seeding rule: only insert a row if the table is empty. `INSERT OR
    // IGNORE` skips on PK conflict (same `version`), but reopening an older
    // database (e.g. version=3) with a newer schemaVersion (e.g. 4) has no
    // PK conflict — it would *add* a second row. Two rows then break
    // `migrate()`'s `UPDATE … SET version = N` because PK uniqueness rejects
    // collapsing both to the same value.
    let versionSQL = """
      CREATE TABLE IF NOT EXISTS schema_version (
        version INTEGER PRIMARY KEY
      );
      INSERT INTO schema_version (version)
        SELECT \(Self.schemaVersion)
        WHERE NOT EXISTS (SELECT 1 FROM schema_version);
    """

    // Journal entries table. Indexes are created separately, in
    // `createIndexes()`, AFTER migrations run — see `open()` for why.
    let journalSQL = """
      CREATE TABLE IF NOT EXISTS journal_entry (
        id TEXT PRIMARY KEY,
        server_id INTEGER,
        created_at REAL NOT NULL,
        user_id INTEGER NOT NULL,
        curriculum_id INTEGER,
        secondary_curriculum_id INTEGER,
        strategy_id INTEGER,
        initiated_by TEXT NOT NULL,
        entry_type TEXT NOT NULL DEFAULT 'emotion',
        sync_status TEXT NOT NULL DEFAULT 'pending',
        last_sync_attempt REAL,
        retry_count INTEGER NOT NULL DEFAULT 0
      );
    """

    // The user's own strategies. They live beside the journal because entries
    // point at them through `strategy_id`.
    let customStrategySQL = """
      CREATE TABLE IF NOT EXISTS custom_strategy (
        id INTEGER PRIMARY KEY,
        uuid TEXT NOT NULL UNIQUE,
        name TEXT NOT NULL,
        color TEXT NOT NULL,
        phase_id INTEGER NOT NULL,
        created_at REAL NOT NULL,
        is_archived INTEGER NOT NULL DEFAULT 0
      );
    """

    var errorMessage: UnsafeMutablePointer<CChar>?

    if sqlite3_exec(db, versionSQL, nil, nil, &errorMessage) != SQLITE_OK {
      let message = errorMessage.map { String(cString: $0) } ?? "Unknown error"
      sqlite3_free(errorMessage)
      throw JournalDatabaseError.failedToCreateTable(message)
    }

    for sql in [journalSQL, customStrategySQL]
      where sqlite3_exec(db, sql, nil, nil, &errorMessage) != SQLITE_OK
    {
      let message = errorMessage.map { String(cString: $0) } ?? "Unknown error"
      sqlite3_free(errorMessage)
      throw JournalDatabaseError.failedToCreateTable(message)
    }
  }

  /// Creates every `journal_entry` index, idempotently.
  ///
  /// Called from `open()` AFTER `migrate()`, so every column these indexes
  /// reference is guaranteed to exist — including ones added by migrations on
  /// an upgraded database (`entry_type` in v3). The two analytics indexes
  /// (`idx_journal_strategy`, `idx_journal_created_curriculum`) were formerly
  /// created in `migrateToV4`; centralizing them here means they're ensured on
  /// every open regardless of the stored schema version, which is strictly
  /// more robust than version-gating them.
  private func createIndexes() throws {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    let sql = """
      CREATE INDEX IF NOT EXISTS idx_journal_user_created
        ON journal_entry(user_id, created_at DESC);

      CREATE INDEX IF NOT EXISTS idx_journal_sync_status
        ON journal_entry(sync_status);

      CREATE INDEX IF NOT EXISTS idx_journal_curriculum
        ON journal_entry(curriculum_id);

      CREATE INDEX IF NOT EXISTS idx_journal_entry_type
        ON journal_entry(entry_type);

      CREATE INDEX IF NOT EXISTS idx_journal_strategy
        ON journal_entry(strategy_id);

      CREATE INDEX IF NOT EXISTS idx_journal_created_curriculum
        ON journal_entry(created_at, curriculum_id);

      CREATE UNIQUE INDEX IF NOT EXISTS idx_journal_server_id
        ON journal_entry(server_id) WHERE server_id IS NOT NULL;
    """

    var errorMessage: UnsafeMutablePointer<CChar>?
    if sqlite3_exec(db, sql, nil, nil, &errorMessage) != SQLITE_OK {
      let message = errorMessage.map { String(cString: $0) } ?? "Unknown error"
      sqlite3_free(errorMessage)
      throw JournalDatabaseError.failedToCreateTable(message)
    }
  }

  /// Migrates the database schema to the current version.
  private func migrate() throws {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    // Get current schema version
    let versionSQL = "SELECT version FROM schema_version LIMIT 1"
    var statement: OpaquePointer?

    guard sqlite3_prepare_v2(db, versionSQL, -1, &statement, nil) == SQLITE_OK else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToQuery(message)
    }
    defer { sqlite3_finalize(statement) }

    var currentVersion = 0
    if sqlite3_step(statement) == SQLITE_ROW {
      currentVersion = Int(sqlite3_column_int64(statement, 0))
    }

    // Apply migrations sequentially
    if currentVersion < 2 {
      try migrateToV2()
    }
    if currentVersion < 3 {
      try migrateToV3()
    }
    // The former v4 step only added analytics indexes; those are now ensured on
    // every open by `createIndexes()`, so there is no v4 column migration.
    if currentVersion < 5 {
      try migrateRestEntriesToEmotion()
    }
    if currentVersion < 6 {
      try migrateInvalidSyncStatusToPending()
    }

    if syncUpgradeFailure == nil {
      do {
        try addSyncSchema()
      } catch {
        // Nothing was changed (it runs in one transaction), so carry on as the
        // version before did instead of losing the journal for this session.
        syncUpgradeFailure = error.localizedDescription
      }
    }
    hasSyncColumns = try Self.hasSyncColumns(in: entryColumnNames())
    let reachedVersion = hasSyncColumns ? Self.schemaVersion : Self.versionBeforeSync

    // Set the schema version by collapsing `schema_version` to a single
    // authoritative row. An older build's `INSERT OR IGNORE` could have left a
    // second row; a plain `UPDATE … SET version = N` then violates the `version`
    // PRIMARY KEY and the open fails (forcing the in-memory fallback, #451).
    // Delete-then-insert is duplicate-safe.
    let updateVersionSQL = """
    DELETE FROM schema_version;
    INSERT INTO schema_version (version) VALUES (\(reachedVersion));
    """
    var errorMessage: UnsafeMutablePointer<CChar>?
    if sqlite3_exec(db, updateVersionSQL, nil, nil, &errorMessage) != SQLITE_OK {
      let message = errorMessage.map { String(cString: $0) } ?? "Unknown error"
      sqlite3_free(errorMessage)
      throw JournalDatabaseError.failedToUpdate(message)
    }
  }

  /// Migrates from schema v1 to v2 (adds retry_count column).
  private func migrateToV2() throws {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    // Check if retry_count column already exists
    let checkSQL = "PRAGMA table_info(journal_entry)"
    var checkStatement: OpaquePointer?

    guard sqlite3_prepare_v2(db, checkSQL, -1, &checkStatement, nil) == SQLITE_OK else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToQuery(message)
    }
    defer { sqlite3_finalize(checkStatement) }

    var hasRetryCount = false
    while sqlite3_step(checkStatement) == SQLITE_ROW {
      if let colName = sqlite3_column_text(checkStatement, 1).map({ String(cString: $0) }),
         colName == "retry_count"
      {
        hasRetryCount = true
        break
      }
    }

    // Add retry_count column if it doesn't exist
    if !hasRetryCount {
      let alterSQL = "ALTER TABLE journal_entry ADD COLUMN retry_count INTEGER NOT NULL DEFAULT 0"
      var errorMessage: UnsafeMutablePointer<CChar>?
      if sqlite3_exec(db, alterSQL, nil, nil, &errorMessage) != SQLITE_OK {
        let message = errorMessage.map { String(cString: $0) } ?? "Unknown error"
        sqlite3_free(errorMessage)
        throw JournalDatabaseError.failedToUpdate(message)
      }
    }
  }

  /// Migrates from schema v2 to v3 (adds entry_type column, makes curriculum_id nullable).
  private func migrateToV3() throws {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    // Check if entry_type column already exists
    let checkSQL = "PRAGMA table_info(journal_entry)"
    var checkStatement: OpaquePointer?

    guard sqlite3_prepare_v2(db, checkSQL, -1, &checkStatement, nil) == SQLITE_OK else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToQuery(message)
    }
    defer { sqlite3_finalize(checkStatement) }

    var hasEntryType = false
    while sqlite3_step(checkStatement) == SQLITE_ROW {
      if let colName = sqlite3_column_text(checkStatement, 1).map({ String(cString: $0) }),
         colName == "entry_type"
      {
        hasEntryType = true
        break
      }
    }

    // Add entry_type column if it doesn't exist
    // Note: SQLite doesn't support making existing columns nullable via ALTER TABLE,
    // so curriculum_id remains NOT NULL in old databases. New databases created with
    // schema v3 will have curriculum_id as nullable. This is acceptable because:
    // 1. Existing entries are all EMOTION type with valid curriculum_id
    // 2. REST entries (which have null curriculum_id) only exist in v3+ databases
    if !hasEntryType {
      let alterSQL = "ALTER TABLE journal_entry ADD COLUMN entry_type TEXT NOT NULL DEFAULT 'emotion'"
      var errorMessage: UnsafeMutablePointer<CChar>?
      if sqlite3_exec(db, alterSQL, nil, nil, &errorMessage) != SQLITE_OK {
        let message = errorMessage.map { String(cString: $0) } ?? "Unknown error"
        sqlite3_free(errorMessage)
        throw JournalDatabaseError.failedToUpdate(message)
      }
    }
  }

  /// Migrates to v5: rewrites the removed `entry_type = 'rest'` value to
  /// `'emotion'`. The rest-period feature was removed (#435); any rows it left
  /// behind would otherwise carry a value the app no longer understands.
  private func migrateRestEntriesToEmotion() throws {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    let sql = "UPDATE journal_entry SET entry_type = 'emotion' WHERE entry_type = 'rest'"
    var errorMessage: UnsafeMutablePointer<CChar>?
    if sqlite3_exec(db, sql, nil, nil, &errorMessage) != SQLITE_OK {
      let message = errorMessage.map { String(cString: $0) } ?? "Unknown error"
      sqlite3_free(errorMessage)
      throw JournalDatabaseError.failedToUpdate(message)
    }
  }

  /// Migrates to v6: normalizes any `sync_status` value outside the current
  /// `SyncStatus` set (`pending`/`synced`/`failed`) back to `'pending'`. Older
  /// builds wrote values the enum no longer recognizes; left as-is, a single
  /// such row makes `parseEntry` throw and breaks every full-table read —
  /// journal history, analytics, and sync (#472). Rewriting to `'pending'` is
  /// safe: the entry simply re-syncs on the next cycle.
  private func migrateInvalidSyncStatusToPending() throws {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    let sql = """
      UPDATE journal_entry SET sync_status = 'pending'
      WHERE sync_status NOT IN ('pending', 'synced', 'failed')
    """
    var errorMessage: UnsafeMutablePointer<CChar>?
    if sqlite3_exec(db, sql, nil, nil, &errorMessage) != SQLITE_OK {
      let message = errorMessage.map { String(cString: $0) } ?? "Unknown error"
      sqlite3_free(errorMessage)
      throw JournalDatabaseError.failedToUpdate(message)
    }
  }

  /// Migrates to v8: adds the columns and table two-way sync needs, all or
  /// nothing. It never writes to an existing entry, so their new columns are
  /// empty: the offset of an old entry isn't known, and a guess would be wrong.
  private func addSyncSchema() throws {
    let existing = try entryColumnNames()
    let missing = Self.syncColumns.filter { definition in
      !existing.contains { definition.hasPrefix($0 + " ") }
    }
    let additions = missing
      .map { "ALTER TABLE journal_entry ADD COLUMN \($0);" }
      .joined(separator: "\n")

    // `seq` keeps changes in the order they were made. A rejected change stays,
    // with the reason, so nothing is dropped without the person knowing.
    let pendingChangeSQL = """
      CREATE TABLE IF NOT EXISTS pending_change (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        change_id TEXT NOT NULL UNIQUE,
        entry_id TEXT NOT NULL,
        kind TEXT NOT NULL,
        queued_at REAL NOT NULL,
        attempts INTEGER NOT NULL DEFAULT 0,
        next_attempt_at REAL,
        rejected_reason TEXT
      );
    """

    try execRaw("BEGIN IMMEDIATE")
    do {
      try execRaw(additions + pendingChangeSQL)
      try execRaw("COMMIT")
    } catch {
      // SQLite may already have rolled back, which makes this one fail; the
      // first error is the one worth reporting.
      try? execRaw("ROLLBACK")
      throw error
    }
  }

  /// Inserts a new journal entry.
  ///
  /// - Parameter entry: The entry to insert.
  /// - Throws: `JournalDatabaseError` if insertion fails.
  func insert(_ entry: LocalJournalEntry) throws {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    let sql = """
      INSERT INTO journal_entry (
        id, server_id, created_at, user_id, curriculum_id,
        secondary_curriculum_id, strategy_id, initiated_by, entry_type,
        sync_status, last_sync_attempt, retry_count\(hasSyncColumns ? ", utc_offset_minutes" : "")
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?\(hasSyncColumns ? ", ?" : ""))
    """

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToInsert(message)
    }
    defer { sqlite3_finalize(statement) }

    // Bind values
    sqlite3_bind_text(statement, 1, entry.id.uuidString, -1, SQLITE_TRANSIENT)
    if let serverId = entry.serverId {
      sqlite3_bind_int64(statement, 2, Int64(serverId))
    } else {
      sqlite3_bind_null(statement, 2)
    }
    sqlite3_bind_double(statement, 3, entry.createdAt.timeIntervalSince1970)
    sqlite3_bind_int64(statement, 4, Int64(entry.userID))
    if let curriculumID = entry.curriculumID {
      sqlite3_bind_int64(statement, 5, Int64(curriculumID))
    } else {
      sqlite3_bind_null(statement, 5)
    }
    if let secondary = entry.secondaryCurriculumID {
      sqlite3_bind_int64(statement, 6, Int64(secondary))
    } else {
      sqlite3_bind_null(statement, 6)
    }
    if let strategy = entry.strategyID {
      sqlite3_bind_int64(statement, 7, Int64(strategy))
    } else {
      sqlite3_bind_null(statement, 7)
    }
    sqlite3_bind_text(statement, 8, entry.initiatedBy.rawValue, -1, SQLITE_TRANSIENT)
    sqlite3_bind_text(statement, 9, entry.entryType.rawValue, -1, SQLITE_TRANSIENT)
    sqlite3_bind_text(statement, 10, entry.syncStatus.rawValue, -1, SQLITE_TRANSIENT)
    if let lastSync = entry.lastSyncAttempt {
      sqlite3_bind_double(statement, 11, lastSync.timeIntervalSince1970)
    } else {
      sqlite3_bind_null(statement, 11)
    }
    sqlite3_bind_int64(statement, 12, Int64(entry.retryCount))
    if hasSyncColumns {
      if let offset = entry.utcOffsetMinutes {
        sqlite3_bind_int64(statement, 13, Int64(offset))
      } else {
        sqlite3_bind_null(statement, 13)
      }
    }

    guard sqlite3_step(statement) == SQLITE_DONE else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToInsert(message)
    }
  }

  /// Updates an existing journal entry.
  ///
  /// - Parameter entry: The entry to update (matched by id).
  /// - Throws: `JournalDatabaseError` if update fails.
  func update(_ entry: LocalJournalEntry) throws {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    let sql = """
      UPDATE journal_entry SET
        server_id = ?,
        sync_status = ?,
        last_sync_attempt = ?,
        retry_count = ?
      WHERE id = ?
    """

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToUpdate(message)
    }
    defer { sqlite3_finalize(statement) }

    if let serverId = entry.serverId {
      sqlite3_bind_int64(statement, 1, Int64(serverId))
    } else {
      sqlite3_bind_null(statement, 1)
    }
    sqlite3_bind_text(statement, 2, entry.syncStatus.rawValue, -1, SQLITE_TRANSIENT)
    if let lastSync = entry.lastSyncAttempt {
      sqlite3_bind_double(statement, 3, lastSync.timeIntervalSince1970)
    } else {
      sqlite3_bind_null(statement, 3)
    }
    sqlite3_bind_int64(statement, 4, Int64(entry.retryCount))
    sqlite3_bind_text(statement, 5, entry.id.uuidString, -1, SQLITE_TRANSIENT)

    guard sqlite3_step(statement) == SQLITE_DONE else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToUpdate(message)
    }
  }

  /// Deletes a journal entry by ID.
  ///
  /// - Parameter id: The UUID of the entry to delete.
  /// - Throws: `JournalDatabaseError` if deletion fails.
  func delete(id: UUID) throws {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    let sql = "DELETE FROM journal_entry WHERE id = ?"

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToDelete(message)
    }
    defer { sqlite3_finalize(statement) }

    sqlite3_bind_text(statement, 1, id.uuidString, -1, SQLITE_TRANSIENT)

    guard sqlite3_step(statement) == SQLITE_DONE else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToDelete(message)
    }
  }

  /// The columns `parseEntry` reads, in its order. Named rather than `*`
  /// because `ALTER TABLE` adds columns at the end: a journal started before v3
  /// has `retry_count` and `entry_type` in other places than a newer one.
  private var entryColumns: String {
    """
    id, server_id, created_at, user_id, curriculum_id, \
    secondary_curriculum_id, strategy_id, initiated_by, entry_type, \
    sync_status, last_sync_attempt, retry_count, \
    \(hasSyncColumns ? "utc_offset_minutes" : "NULL")
    """
  }

  /// Fetches all journal entries, ordered by creation date (newest first).
  ///
  /// - Returns: Array of all journal entries.
  /// - Throws: `JournalDatabaseError` if query fails.
  func fetchAll() throws -> [LocalJournalEntry] {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    let sql = "SELECT \(entryColumns) FROM journal_entry ORDER BY created_at DESC"

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToQuery(message)
    }
    defer { sqlite3_finalize(statement) }

    var entries: [LocalJournalEntry] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      if let entry = try parseEntry(from: statement) {
        entries.append(entry)
      }
    }

    return entries
  }

  /// Fetches entries with a specific sync status.
  ///
  /// - Parameter status: The sync status to filter by.
  /// - Returns: Array of matching entries.
  /// - Throws: `JournalDatabaseError` if query fails.
  func fetchByStatus(_ status: SyncStatus) throws -> [LocalJournalEntry] {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    let sql = "SELECT \(entryColumns) FROM journal_entry WHERE sync_status = ? ORDER BY created_at DESC"

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToQuery(message)
    }
    defer { sqlite3_finalize(statement) }

    sqlite3_bind_text(statement, 1, status.rawValue, -1, SQLITE_TRANSIENT)

    var entries: [LocalJournalEntry] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      if let entry = try parseEntry(from: statement) {
        entries.append(entry)
      }
    }

    return entries
  }

  /// Fetches entries whose `createdAt` falls within the inclusive date range.
  ///
  /// Uses the `idx_journal_created_curriculum` composite index so SQLite
  /// can answer date-range analytics queries without scanning every row.
  ///
  /// - Parameters:
  ///   - startDate: Lower bound (inclusive).
  ///   - endDate: Upper bound (inclusive).
  /// - Returns: Matching entries ordered newest first.
  /// - Throws: `JournalDatabaseError` if query fails.
  func fetchByDateRange(from startDate: Date, to endDate: Date) throws -> [LocalJournalEntry] {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    let sql = """
      SELECT \(entryColumns) FROM journal_entry
      WHERE created_at >= ? AND created_at <= ?
      ORDER BY created_at DESC
    """

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToQuery(message)
    }
    defer { sqlite3_finalize(statement) }

    sqlite3_bind_double(statement, 1, startDate.timeIntervalSince1970)
    sqlite3_bind_double(statement, 2, endDate.timeIntervalSince1970)

    var entries: [LocalJournalEntry] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      if let entry = try parseEntry(from: statement) {
        entries.append(entry)
      }
    }

    return entries
  }

  /// Executes a raw SQL statement without returning rows.
  ///
  /// Intended for schema manipulation and test setup; regular CRUD paths
  /// should go through the typed helpers above.
  func execRaw(_ sql: String) throws {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    var errorMessage: UnsafeMutablePointer<CChar>?
    if sqlite3_exec(db, sql, nil, nil, &errorMessage) != SQLITE_OK {
      let message = errorMessage.map { String(cString: $0) } ?? "Unknown error"
      sqlite3_free(errorMessage)
      throw JournalDatabaseError.failedToUpdate(message)
    }
  }

  /// Returns the names of all indexes defined on `journal_entry`.
  ///
  /// Used by migration tests to verify expected indexes exist after open.
  func listIndexes() throws -> [String] {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    let sql = "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'journal_entry'"

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToQuery(message)
    }
    defer { sqlite3_finalize(statement) }

    var names: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      if let cString = sqlite3_column_text(statement, 0) {
        names.append(String(cString: cString))
      }
    }
    return names
  }

  /// Fetches a single entry by ID.
  ///
  /// - Parameter id: The UUID of the entry to fetch.
  /// - Returns: The entry if found, nil otherwise.
  /// - Throws: `JournalDatabaseError` if query fails.
  func fetch(id: UUID) throws -> LocalJournalEntry? {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    let sql = "SELECT \(entryColumns) FROM journal_entry WHERE id = ?"

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToQuery(message)
    }
    defer { sqlite3_finalize(statement) }

    sqlite3_bind_text(statement, 1, id.uuidString, -1, SQLITE_TRANSIENT)

    guard sqlite3_step(statement) == SQLITE_ROW else {
      return nil
    }

    return try parseEntry(from: statement)
  }

  /// Returns the total count of entries.
  ///
  /// - Returns: Number of entries in the database.
  /// - Throws: `JournalDatabaseError` if query fails.
  func count() throws -> Int {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }

    let sql = "SELECT COUNT(*) FROM journal_entry"

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      let message = String(cString: sqlite3_errmsg(db))
      throw JournalDatabaseError.failedToQuery(message)
    }
    defer { sqlite3_finalize(statement) }

    guard sqlite3_step(statement) == SQLITE_ROW else {
      return 0
    }

    return Int(sqlite3_column_int64(statement, 0))
  }

  /// Parses a LocalJournalEntry from a SQLite statement row.
  private func parseEntry(from statement: OpaquePointer?) throws -> LocalJournalEntry? {
    guard let statement else { return nil }

    // Column indices
    let idCol = 0
    let serverIdCol = 1
    let createdAtCol = 2
    let userIdCol = 3
    let curriculumIdCol = 4
    let secondaryCurriculumIdCol = 5
    let strategyIdCol = 6
    let initiatedByCol = 7
    let entryTypeCol = 8
    let syncStatusCol = 9
    let lastSyncAttemptCol = 10
    let retryCountCol = 11
    let utcOffsetCol = 12

    // A row whose primary key can't be parsed is unusable, so skip it (return
    // nil) rather than throwing — one corrupt row must not fail the entire
    // fetch and break every reader (journal history, analytics, sync) (#472).
    guard let idString = sqlite3_column_text(statement, Int32(idCol)).map({ String(cString: $0) }),
          let id = UUID(uuidString: idString)
    else {
      return nil
    }

    let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(statement, Int32(createdAtCol)))
    let userID = Int(sqlite3_column_int64(statement, Int32(userIdCol)))

    // curriculum_id is now optional (can be NULL for REST entries)
    let curriculumID = sqlite3_column_type(statement, Int32(curriculumIdCol)) != SQLITE_NULL
      ? Int(sqlite3_column_int64(statement, Int32(curriculumIdCol)))
      : nil

    // Unrecognized initiated_by reads as self-initiated rather than failing the
    // whole fetch (#472), mirroring entry_type / sync_status resilience.
    let initiatedByString = sqlite3_column_text(statement, Int32(initiatedByCol))
      .map { String(cString: $0) } ?? ""
    let initiatedBy = InitiatedBy(rawValue: initiatedByString) ?? .self_initiated

    // entry_type defaults to "emotion" for v2 databases without the column, and
    // any unrecognized value (e.g. a legacy "rest" row predating the v5
    // migration, #435) also reads as "emotion" rather than failing the whole
    // fetch — losing the journal to one stray value would be worse than the
    // benign reclassification.
    let entryTypeString = sqlite3_column_text(statement, Int32(entryTypeCol)).map { String(cString: $0) } ?? "emotion"
    let entryType = EntryType(rawValue: entryTypeString) ?? .emotion

    // Unrecognized sync_status (e.g. a value written by an older build) reads as
    // pending rather than throwing — losing the whole journal to one stray value
    // is far worse, and a pending entry simply re-syncs (#472). The v6 migration
    // also normalizes such values on disk.
    let syncStatusString = sqlite3_column_text(statement, Int32(syncStatusCol))
      .map { String(cString: $0) } ?? ""
    let syncStatus = SyncStatus(rawValue: syncStatusString) ?? .pending

    // Parse optional fields
    var entry = LocalJournalEntry(
      id: id,
      createdAt: createdAt,
      userID: userID,
      curriculumID: curriculumID,
      secondaryCurriculumID: sqlite3_column_type(statement, Int32(secondaryCurriculumIdCol)) != SQLITE_NULL
        ? Int(sqlite3_column_int64(statement, Int32(secondaryCurriculumIdCol)))
        : nil,
      strategyID: sqlite3_column_type(statement, Int32(strategyIdCol)) != SQLITE_NULL
        ? Int(sqlite3_column_int64(statement, Int32(strategyIdCol)))
        : nil,
      initiatedBy: initiatedBy,
      entryType: entryType,
      utcOffsetMinutes: sqlite3_column_type(statement, Int32(utcOffsetCol)) != SQLITE_NULL
        ? Int(sqlite3_column_int64(statement, Int32(utcOffsetCol)))
        : nil
    )

    entry.serverId = sqlite3_column_type(statement, Int32(serverIdCol)) != SQLITE_NULL
      ? Int(sqlite3_column_int64(statement, Int32(serverIdCol)))
      : nil
    entry.syncStatus = syncStatus
    entry.lastSyncAttempt = sqlite3_column_type(statement, Int32(lastSyncAttemptCol)) != SQLITE_NULL
      ? Date(timeIntervalSince1970: sqlite3_column_double(statement, Int32(lastSyncAttemptCol)))
      : nil
    entry.retryCount = Int(sqlite3_column_int64(statement, Int32(retryCountCol)))

    return entry
  }
}

// MARK: - SQLITE_TRANSIENT Helper

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
