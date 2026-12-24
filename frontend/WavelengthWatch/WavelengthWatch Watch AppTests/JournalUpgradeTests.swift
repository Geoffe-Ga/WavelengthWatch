import Foundation
import SQLite3
import Testing
@testable import WavelengthWatch_Watch_App

/// The journal on the watch may be the only copy of someone's history, so
/// these tests open a database as each released version really left it.
struct JournalUpgradeTests {
  // MARK: - Every earlier version

  @Test("every entry survives the upgrade, field by field", arguments: 1 ... 7)
  func upgradeKeepsEveryField(version: Int) throws {
    try withTemporaryDatabase { path in
      try EarlierJournal.create(version: version, at: path)
      let before = try RawSQLite.rows(EarlierJournal.selectEntries(version: version), at: path)
      try #require(before.count == EarlierJournal.entryCount)

      let database = JournalDatabase(path: path)
      try database.open()
      defer { database.close() }

      let after = try RawSQLite.rows(EarlierJournal.selectEntries(version: version), at: path)
      #expect(after == before)
      #expect(try RawSQLite.value("SELECT version FROM schema_version", at: path) == "8")
      #expect(
        try RawSQLite.value(
          "SELECT COUNT(*) FROM journal_entry WHERE utc_offset_minutes IS NOT NULL OR deleted_at IS NOT NULL",
          at: path
        ) == "0"
      )
    }
  }

  /// The first versions made a table in which the feeling can't be empty.
  @Test("a strategy can be logged without a feeling, however old the journal", arguments: 1 ... 7)
  func savesStrategyAlone(version: Int) throws {
    try withTemporaryDatabase { path in
      try EarlierJournal.create(version: version, at: path)
      let before = try RawSQLite.rows(EarlierJournal.selectEntries(version: version), at: path)
      let database = JournalDatabase(path: path)
      try database.open()
      defer { database.close() }
      let entry = LocalJournalEntry(
        createdAt: Date(timeIntervalSince1970: 1_767_900_000), userID: 1, curriculumID: nil,
        secondaryCurriculumID: nil, strategyID: 56, initiatedBy: .self_initiated, entryType: .emotion
      )
      try database.insert(entry)

      let saved = try #require(try database.fetch(id: entry.id))
      #expect(saved.curriculumID == nil)
      #expect(saved.strategyID == 56)
      let after = try RawSQLite.rows(EarlierJournal.selectEntries(version: version), at: path)
      #expect(after.filter(before.contains) == before, "the others are as they were")
    }
  }

  /// Columns added by an upgrade sit at the end of the table, not where a new
  /// database has them, so entries have to be read by name.
  @Test("the app reads back every field after the upgrade", arguments: 1 ... 7)
  func upgradedEntriesReadBackCorrectly(version: Int) throws {
    try withTemporaryDatabase { path in
      try EarlierJournal.create(version: version, at: path)
      let database = JournalDatabase(path: path)
      try database.open()
      defer { database.close() }

      let synced = try #require(try database.fetch(id: EarlierJournal.syncedID))
      #expect(synced.serverId == 71)
      #expect(synced.createdAt == Date(timeIntervalSince1970: 1_767_700_000.25))
      #expect(synced.userID == 281_474_976_710_655)
      #expect(synced.curriculumID == 12)
      #expect(synced.secondaryCurriculumID == 34)
      #expect(synced.strategyID == 56)
      #expect(synced.initiatedBy == .scheduled)
      #expect(synced.entryType == .emotion)
      #expect(synced.syncStatus == .synced)
      #expect(synced.lastSyncAttempt == Date(timeIntervalSince1970: 1_767_700_100.5))
      #expect(synced.retryCount == (version == 1 ? 0 : 2))

      let pending = try #require(try database.fetch(id: EarlierJournal.pendingID))
      #expect(pending.serverId == nil)
      #expect(pending.secondaryCurriculumID == nil)
      #expect(pending.strategyID == nil)
      #expect(pending.syncStatus == .pending)
      #expect(pending.lastSyncAttempt == nil)
      #expect(pending.retryCount == 0)
    }
  }

  // MARK: - The copy

  @Test("a checked copy of the journal is made before anything changes", arguments: 1 ... 7)
  func copyHoldsTheJournalAsItWas(version: Int) throws {
    try withTemporaryDatabase { path in
      try EarlierJournal.create(version: version, at: path)
      let before = try RawSQLite.rows("SELECT * FROM journal_entry ORDER BY id", at: path)

      let database = JournalDatabase(path: path)
      try database.open()
      defer { database.close() }

      let copyPath = JournalSafeCopy.path(forDatabaseAt: path)
      #expect(copyPath.hasSuffix("/journal-before-sync.sqlite"))
      #expect(database.upgradeFailureReason == nil)
      #expect(try RawSQLite.rows("SELECT * FROM journal_entry ORDER BY id", at: copyPath) == before)
      #expect(try RawSQLite.value("SELECT version FROM schema_version", at: copyPath) == "\(version)")
      #expect(!FileManager.default.fileExists(atPath: copyPath + ".partial"))
    }
  }

  @Test("what an interrupted copy left behind doesn't get in the way")
  func leftoversAreReplaced() throws {
    try withTemporaryDatabase { path in
      try EarlierJournal.create(version: 7, at: path)
      let copyPath = JournalSafeCopy.path(forDatabaseAt: path)
      for leftover in [".partial", ".partial-journal"] {
        try Data("half a file".utf8).write(to: URL(fileURLWithPath: copyPath + leftover))
      }

      let database = JournalDatabase(path: path)
      try database.open()
      defer { database.close() }

      #expect(database.upgradeFailureReason == nil)
      #expect(try RawSQLite.value("SELECT COUNT(*) FROM journal_entry", at: copyPath) == "2")
      #expect(!FileManager.default.fileExists(atPath: copyPath + ".partial"))
    }
  }

  @Test("the copy is made once and stays")
  func copyStays() throws {
    try withTemporaryDatabase { path in
      try EarlierJournal.create(version: 7, at: path)
      let copyPath = JournalSafeCopy.path(forDatabaseAt: path)

      for _ in 1 ... 2 {
        let database = JournalDatabase(path: path)
        try database.open()
        try database.insert(LocalJournalEntry(
          createdAt: Date(timeIntervalSince1970: 1_768_000_000), userID: 1, curriculumID: 3
        ))
        database.close()
      }

      #expect(try RawSQLite.value("SELECT COUNT(*) FROM journal_entry", at: path) == "4")
      #expect(try RawSQLite.value("SELECT COUNT(*) FROM journal_entry", at: copyPath) == "2")
    }
  }

  @Test("a new journal has nothing to copy")
  func newJournalMakesNoCopy() throws {
    try withTemporaryDatabase { path in
      let database = JournalDatabase(path: path)
      try database.open()
      defer { database.close() }

      #expect(database.upgradeFailureReason == nil)
      #expect(!FileManager.default.fileExists(atPath: JournalSafeCopy.path(forDatabaseAt: path)))
      #expect(try RawSQLite.value("SELECT version FROM schema_version", at: path) == "8")
      #expect(try RawSQLite.value("SELECT COUNT(*) FROM pending_change", at: path) == "0")
    }
  }

  @Test("a copy with a different count is refused")
  func shortCopyIsRefused() throws {
    try withTemporaryDatabase { path in
      try EarlierJournal.create(version: 7, at: path)
      #expect(throws: JournalSafeCopy.Failure.countDiffers(expected: 3, found: 2)) {
        try JournalSafeCopy.check(copyAt: path, expectedCount: 3)
      }
    }
  }

  @Test("a copy that isn't a sound database is refused")
  func damagedCopyIsRefused() throws {
    try withTemporaryDatabase { path in
      try Data(repeating: 7, count: 4096).write(to: URL(fileURLWithPath: path))
      #expect(throws: JournalSafeCopy.Failure.self) {
        try JournalSafeCopy.check(copyAt: path, expectedCount: 0)
      }
    }
  }

  // MARK: - When the copy fails

  @Test("without a copy the journal isn't upgraded, and works as before", arguments: 1 ... 7)
  func failedCopyStopsTheUpgrade(version: Int) throws {
    try withTemporaryDatabase { path in
      try EarlierJournal.create(version: version, at: path)
      let before = try RawSQLite.rows(EarlierJournal.selectEntries(version: version), at: path)
      try Self.blockCopy(forDatabaseAt: path)

      let repository = JournalRepository(database: JournalDatabase(path: path))
      try repository.open()
      defer { repository.close() }

      #expect(repository.upgradeFailureReason?.hasPrefix("copy failed") == true)
      #expect(try RawSQLite.value("SELECT version FROM schema_version", at: path) == "7")
      #expect(try Self.columns(at: path).isDisjoint(with: ["utc_offset_minutes", "source", "deleted_at"]))
      #expect(try RawSQLite.rows(EarlierJournal.selectEntries(version: version), at: path) == before)

      let entry = LocalJournalEntry(
        createdAt: Date(timeIntervalSince1970: 1_768_000_000), userID: 1, curriculumID: 3, utcOffsetMinutes: -480
      )
      try repository.save(entry)
      #expect(try repository.fetchAll().count == 3)
      #expect(try repository.fetch(id: entry.id)?.curriculumID == 3)
      #expect(try repository.fetch(id: EarlierJournal.syncedID)?.syncStatus == .synced)
    }
  }

  @Test("the upgrade is tried again on the next open, with entries added since")
  func upgradeIsRetried() throws {
    try withTemporaryDatabase { path in
      try EarlierJournal.create(version: 7, at: path)
      let blockedPath = try Self.blockCopy(forDatabaseAt: path)
      let first = JournalDatabase(path: path)
      try first.open()
      try first.insert(LocalJournalEntry(
        createdAt: Date(timeIntervalSince1970: 1_768_000_000), userID: 1, curriculumID: 3
      ))
      first.close()
      try FileManager.default.removeItem(atPath: blockedPath)

      let second = JournalDatabase(path: path)
      try second.open()
      defer { second.close() }

      #expect(second.upgradeFailureReason == nil)
      #expect(try RawSQLite.value("SELECT version FROM schema_version", at: path) == "8")
      #expect(try RawSQLite.value("SELECT COUNT(*) FROM journal_entry", at: JournalSafeCopy.path(forDatabaseAt: path)) == "3")
    }
  }

  @Test("a change that fails halfway leaves the table as it was")
  func failedChangeIsUndone() throws {
    try withTemporaryDatabase { path in
      try EarlierJournal.create(version: 7, at: path)
      // The second new column is already there, so adding it fails after the
      // first was added.
      try RawSQLite.execute("ALTER TABLE journal_entry ADD COLUMN source TEXT", at: path)

      let database = JournalDatabase(path: path)
      try database.open()
      defer { database.close() }

      #expect(database.upgradeFailureReason != nil)
      #expect(try !Self.columns(at: path).contains("utc_offset_minutes"))
      #expect(try RawSQLite.value("SELECT version FROM schema_version", at: path) == "7")
      #expect(try database.fetchAll().count == 2)
    }
  }

  @Test("a retry never replaces the first copy")
  func retryKeepsTheFirstCopy() throws {
    try withTemporaryDatabase { path in
      try EarlierJournal.create(version: 4, at: path)
      try RawSQLite.execute("UPDATE journal_entry SET entry_type = 'rest'", at: path)
      try RawSQLite.execute("ALTER TABLE journal_entry ADD COLUMN source TEXT", at: path)
      let first = JournalSafeCopy.path(forDatabaseAt: path)

      for _ in 1 ... 3 {
        let database = JournalDatabase(path: path)
        try database.open()
        #expect(database.upgradeFailureReason != nil)
        database.close()
        try RawSQLite.execute("DELETE FROM journal_entry WHERE server_id IS NULL", at: path)
      }

      let types = "SELECT entry_type FROM journal_entry"
      #expect(try RawSQLite.rows(types, at: first) == [["rest"], ["rest"]])
      let directory = URL(fileURLWithPath: path).deletingLastPathComponent().path
      #expect(try Set(FileManager.default.contentsOfDirectory(atPath: directory)) == [
        "journal.sqlite", "journal-before-sync.sqlite", "journal-before-sync-retry.sqlite",
      ])
    }
  }

  /// With no space left, a needless write would fail and hide the journal.
  @Test("a failed upgrade doesn't rewrite a version that is already right")
  func failedUpgradeLeavesTheVersionAlone() throws {
    try withTemporaryDatabase { path in
      try EarlierJournal.create(version: 7, at: path)
      try RawSQLite.execute("""
        ALTER TABLE journal_entry ADD COLUMN source TEXT;
        CREATE TRIGGER no_rewrite BEFORE DELETE ON schema_version
          BEGIN SELECT RAISE(ABORT, 'disk full'); END;
      """, at: path)

      let database = JournalDatabase(path: path)
      try database.open()
      defer { database.close() }
      #expect(database.upgradeFailureReason != nil)
      #expect(try database.fetchAll().count == 2)
    }
  }

  // MARK: - New entries

  @Test("a new entry keeps the offset it was logged at", arguments: [-480, 0, 345, nil])
  func offsetRoundTrips(offset: Int?) throws {
    try withTemporaryDatabase { path in
      let database = JournalDatabase(path: path)
      try database.open()
      defer { database.close() }
      let entry = LocalJournalEntry(
        createdAt: Date(timeIntervalSince1970: 1_768_000_000), userID: 1, curriculumID: 3, utcOffsetMinutes: offset
      )
      try database.insert(entry)

      #expect(try database.fetch(id: entry.id) == entry)
      #expect(try RawSQLite.rows("SELECT source, deleted_at FROM journal_entry", at: path) == [["watch", nil]])
    }
  }

  // MARK: - Going back

  @Test("the version before this one still opens, reads and writes the journal", arguments: 1 ... 7)
  func previousVersionStillWorks(version: Int) throws {
    try withTemporaryDatabase { path in
      try EarlierJournal.create(version: version, at: path)
      let original = try RawSQLite.rows("SELECT * FROM journal_entry ORDER BY id", at: path)
      let upgraded = JournalDatabase(path: path)
      try upgraded.open()
      let before = try RawSQLite.rows("SELECT * FROM journal_entry ORDER BY id", at: path)
      upgraded.close()

      // Version 7 reads `SELECT *` by position, so what it knew can't move.
      #expect(before.map { Array($0.prefix(original[0].count)) } == original)

      // What version 7 runs when it opens, saves and updates.
      try RawSQLite.execute(VersionSeven.open, at: path)
      try RawSQLite.execute(VersionSeven.insert, at: path)
      try RawSQLite.execute(VersionSeven.update, at: path)

      let rows = try RawSQLite.rows("SELECT * FROM journal_entry ORDER BY id", at: path)
      #expect(rows.count == 3)
      #expect(Array(rows.dropFirst()) == before)

      // Coming forward again finds its columns there and keeps that entry too.
      let again = JournalDatabase(path: path)
      try again.open()
      defer { again.close() }
      #expect(again.upgradeFailureReason == nil)
      #expect(try again.fetchAll().count == 3)
      #expect(try RawSQLite.value("SELECT version FROM schema_version", at: path) == "8")
    }
  }

  /// Version 7 reads entries by position, so the columns it knows must not
  /// move in a database this version creates.
  @Test("a new journal keeps version 7's columns where version 7 looks for them")
  func newJournalKeepsColumnOrder() throws {
    try withTemporaryDatabase { path in
      let database = JournalDatabase(path: path)
      try database.open()
      defer { database.close() }
      let names = try RawSQLite.rows("PRAGMA table_info(journal_entry)", at: path).map { $0[1] }
      #expect(Array(names.prefix(12)) == [
        "id", "server_id", "created_at", "user_id", "curriculum_id", "secondary_curriculum_id",
        "strategy_id", "initiated_by", "entry_type", "sync_status", "last_sync_attempt", "retry_count",
      ])
    }
  }

  // MARK: - Helpers

  /// Puts a folder where the copy is built, so SQLite can't write it.
  @discardableResult
  private static func blockCopy(forDatabaseAt path: String) throws -> String {
    let blockedPath = JournalSafeCopy.path(forDatabaseAt: path) + ".partial"
    try FileManager.default.createDirectory(atPath: blockedPath, withIntermediateDirectories: false)
    return blockedPath
  }

  private static func columns(at path: String) throws -> Set<String> {
    try Set(RawSQLite.rows("PRAGMA table_info(journal_entry)", at: path).compactMap { $0[1] })
  }
}

// MARK: - Fixtures

/// Runs `body` with a database path in a directory of its own.
func withTemporaryDatabase(_ body: (String) throws -> Void) throws {
  let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  try body(directory.appendingPathComponent("journal.sqlite").path)
}

/// A second connection that knows nothing about the app's own code.
enum RawSQLite {
  struct Failure: Error { let message: String }

  static func execute(_ sql: String, at path: String) throws {
    try withConnection(path) { connection in
      guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
        throw Failure(message: String(cString: sqlite3_errmsg(connection)))
      }
    }
  }

  /// Every row as text, with nil for NULL.
  static func rows(_ sql: String, at path: String) throws -> [[String?]] {
    try withConnection(path) { connection in
      var statement: OpaquePointer?
      guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else {
        throw Failure(message: String(cString: sqlite3_errmsg(connection)))
      }
      defer { sqlite3_finalize(statement) }
      var rows: [[String?]] = []
      while sqlite3_step(statement) == SQLITE_ROW {
        rows.append((0 ..< sqlite3_column_count(statement)).map { column in
          sqlite3_column_text(statement, column).map { String(cString: $0) }
        })
      }
      return rows
    }
  }

  static func value(_ sql: String, at path: String) throws -> String? {
    try rows(sql, at: path).first?.first ?? nil
  }

  private static func withConnection<T>(_ path: String, _ body: (OpaquePointer?) throws -> T) throws -> T {
    var connection: OpaquePointer?
    defer { sqlite3_close(connection) }
    guard sqlite3_open(path, &connection) == SQLITE_OK else {
      throw Failure(message: "can't open \(path)")
    }
    return try body(connection)
  }
}

/// Databases as versions 1 to 7 created them. The layouts are copied from the
/// commit that introduced each version, not from today's code.
enum EarlierJournal {
  static let syncedID = UUID(uuid: (1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
  static let pendingID = UUID(uuid: (2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))
  static let entryCount = 2

  static func create(version: Int, at path: String) throws {
    var sql = """
      CREATE TABLE schema_version (version INTEGER PRIMARY KEY);
      INSERT INTO schema_version (version) VALUES (\(version));
      CREATE TABLE journal_entry (\(columns(version: version)));
    """
    if version >= 7 {
      sql += """
        CREATE TABLE custom_strategy (
          id INTEGER PRIMARY KEY,
          uuid TEXT NOT NULL UNIQUE,
          name TEXT NOT NULL,
          color TEXT NOT NULL,
          phase_id INTEGER NOT NULL,
          created_at REAL NOT NULL,
          is_archived INTEGER NOT NULL DEFAULT 0
        );
      """
    }
    sql += """
      INSERT INTO journal_entry (
        id, server_id, created_at, user_id, curriculum_id, secondary_curriculum_id,
        strategy_id, initiated_by, sync_status, last_sync_attempt
      ) VALUES
        ('\(syncedID.uuidString)', 71, 1767700000.25, 281474976710655, 12, 34, 56,
         'scheduled', 'synced', 1767700100.5),
        ('\(pendingID.uuidString)', NULL, 1767800000.0, 281474976710655, 9, NULL, NULL,
         'self', 'pending', NULL);
    """
    if version >= 2 {
      sql += "UPDATE journal_entry SET retry_count = 2 WHERE id = '\(syncedID.uuidString)';"
    }
    try RawSQLite.execute(sql, at: path)
  }

  /// Reads the columns that version had, by name.
  static func selectEntries(version: Int) -> String {
    var names = [
      "id", "server_id", "created_at", "user_id", "curriculum_id", "secondary_curriculum_id",
      "strategy_id", "initiated_by", "sync_status", "last_sync_attempt",
    ]
    if version >= 2 { names.append("retry_count") }
    if version >= 3 { names.append("entry_type") }
    return "SELECT \(names.joined(separator: ", ")) FROM journal_entry ORDER BY id"
  }

  private static func columns(version: Int) -> String {
    """
      id TEXT PRIMARY KEY,
      server_id INTEGER,
      created_at REAL NOT NULL,
      user_id INTEGER NOT NULL,
      curriculum_id INTEGER\(version < 3 ? " NOT NULL" : ""),
      secondary_curriculum_id INTEGER,
      strategy_id INTEGER,
      initiated_by TEXT NOT NULL,
      \(version >= 3 ? "entry_type TEXT NOT NULL DEFAULT 'emotion'," : "")
      sync_status TEXT NOT NULL DEFAULT 'pending',
      last_sync_attempt REAL
      \(version >= 2 ? ", retry_count INTEGER NOT NULL DEFAULT 0" : "")
    """
  }
}

/// The statements version 7 runs, copied from its `JournalDatabase`.
enum VersionSeven {
  static let open = """
    CREATE TABLE IF NOT EXISTS schema_version (
      version INTEGER PRIMARY KEY
    );
    INSERT INTO schema_version (version)
      SELECT 7
      WHERE NOT EXISTS (SELECT 1 FROM schema_version);
    CREATE TABLE IF NOT EXISTS custom_strategy (
      id INTEGER PRIMARY KEY,
      uuid TEXT NOT NULL UNIQUE,
      name TEXT NOT NULL,
      color TEXT NOT NULL,
      phase_id INTEGER NOT NULL,
      created_at REAL NOT NULL,
      is_archived INTEGER NOT NULL DEFAULT 0
    );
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
    DELETE FROM schema_version;
    INSERT INTO schema_version (version) VALUES (7);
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

  /// Its ID sorts before the two entries already there.
  static let insert = """
    INSERT INTO journal_entry (
      id, server_id, created_at, user_id, curriculum_id,
      secondary_curriculum_id, strategy_id, initiated_by, entry_type,
      sync_status, last_sync_attempt, retry_count
    ) VALUES ('00000000-0000-0000-0000-000000000009', NULL, 1768000000.0, 1, 3,
      NULL, NULL, 'self', 'emotion', 'pending', NULL, 0);
  """

  static let update = """
    UPDATE journal_entry SET
      server_id = NULL,
      sync_status = 'failed',
      last_sync_attempt = 1768000001.0,
      retry_count = 1
    WHERE id = '00000000-0000-0000-0000-000000000009';
  """
}
