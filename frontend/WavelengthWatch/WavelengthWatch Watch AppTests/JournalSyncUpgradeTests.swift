import Foundation
import SQLite3
import Testing
@testable import WavelengthWatch_Watch_App

/// The v8 step: a checked copy of the journal first, then additions only.
struct JournalSyncUpgradeTests {
  // MARK: - The copy

  @Test("the copy sits beside the journal, under its own name")
  func copyPath() {
    #expect(JournalSafeCopy.path(for: "/Documents/journal.sqlite") == "/Documents/journal-before-sync.sqlite")
  }

  @Test("the first open copies the journal as the last version left it", arguments: 1 ... 7)
  func copiesBeforeChanging(version: Int) throws {
    try OldJournal.withFile(version: version) { path in
      let before = try OldJournal.dump(path, version: version)

      try open(path) { #expect($0.syncUpgradeFailure == nil) }

      let copy = JournalSafeCopy.path(for: path)
      #expect(try OldJournal.dump(copy, version: version) == before)
      #expect(try OldJournal.columns(copy) == OldJournal.columnNames(version: version))
      #expect(try OldJournal.query("SELECT version FROM schema_version", at: copy) == [["\(version)"]])
      #expect(!FileManager.default.fileExists(atPath: copy + ".partial"))
    }
  }

  @Test("later opens leave the copy alone")
  func copyIsMadeOnce() throws {
    try OldJournal.withFile(version: 7) { path in
      try open(path) { try $0.insert(Self.newEntry) }
      try open(path) { _ in }

      let copy = JournalSafeCopy.path(for: path)
      #expect(try OldJournal.query("SELECT COUNT(*) FROM journal_entry", at: copy) == [["3"]])
    }
  }

  @Test("a copy cut short earlier doesn't get in the way")
  func replacesPartialCopy() throws {
    try OldJournal.withFile(version: 7) { path in
      let copy = JournalSafeCopy.path(for: path)
      try Data("half a file".utf8).write(to: URL(fileURLWithPath: copy + ".partial"))

      try open(path) { #expect($0.syncUpgradeFailure == nil) }

      #expect(try OldJournal.query("SELECT COUNT(*) FROM journal_entry", at: copy) == [["3"]])
    }
  }

  @Test("a new journal has nothing to copy")
  func newJournalIsNotCopied() throws {
    try OldJournal.withDirectory { directory in
      let path = directory + "/journal.sqlite"
      try open(path) { #expect($0.syncUpgradeFailure == nil) }

      #expect(!FileManager.default.fileExists(atPath: JournalSafeCopy.path(for: path)))
      #expect(try OldJournal.columns(path) == Self.upgradedColumns(version: 7))
    }
  }

  @Test("a copy with a different count is refused")
  func countMustMatch() throws {
    try OldJournal.withFile(version: 7) { path in
      #expect(throws: Never.self) { try JournalSafeCopy.check(copyAt: path, holds: 3) }
      #expect(throws: JournalDatabaseError.failedToCopy("the copy has 3 of 4 entries")) {
        try JournalSafeCopy.check(copyAt: path, holds: 4)
      }
    }
  }

  // MARK: - When the copy fails

  @Test("without a copy nothing is upgraded, and the app works as before")
  func failedCopyStopsTheUpgrade() throws {
    try OldJournal.withFile(version: 7) { path in
      let before = try OldJournal.dump(path, version: 7)
      try blockCopy(of: path)

      try open(path) { database in
        #expect(database.syncUpgradeFailure?.isEmpty == false)
        #expect(try database.fetchAll().count == 3)
        #expect(try OldJournal.dump(path, version: 7) == before)
        #expect(try OldJournal.columns(path) == OldJournal.columnNames(version: 7))
        #expect(try OldJournal.query("SELECT version FROM schema_version", at: path) == [["7"]])

        try database.insert(Self.newEntry)
        #expect(try database.fetch(id: Self.newEntry.id)?.curriculumID == 5)
      }
    }
  }

  @Test("the next launch tries again")
  func retriesAfterFailedCopy() throws {
    try OldJournal.withFile(version: 7) { path in
      try blockCopy(of: path)
      try open(path) { #expect($0.syncUpgradeFailure != nil) }
      try FileManager.default.removeItem(atPath: JournalSafeCopy.path(for: path))

      try open(path) { #expect($0.syncUpgradeFailure == nil) }

      #expect(try OldJournal.query("SELECT version FROM schema_version", at: path) == [["8"]])
    }
  }

  // MARK: - The upgrade

  @Test("every entry from every earlier version is unchanged, field by field", arguments: 1 ... 7)
  func keepsEveryField(version: Int) throws {
    try OldJournal.withFile(version: version) { path in
      let before = try OldJournal.dump(path, version: version)

      try open(path) { database in
        try #expect(database.fetchAll() == OldJournal.entries(version: version))
      }

      #expect(try OldJournal.dump(path, version: version) == before)
      #expect(try OldJournal.columns(path) == Self.upgradedColumns(version: version))
      let added = "SELECT DISTINCT utc_offset_minutes, source, deleted_at FROM journal_entry"
      #expect(try OldJournal.query(added, at: path) == [["NULL", "NULL", "NULL"]])
      #expect(try OldJournal.query("SELECT COUNT(*) FROM pending_change", at: path) == [["0"]])
      #expect(try OldJournal.query("SELECT version FROM schema_version", at: path) == [["8"]])
    }
  }

  @Test("a new entry keeps its offset", arguments: [-480, 0, 345, nil] as [Int?])
  func storesOffset(offset: Int?) throws {
    try OldJournal.withFile(version: 7) { path in
      let entry = LocalJournalEntry(
        createdAt: Date(timeIntervalSince1970: 1_800_000_000), userID: 7, curriculumID: 5, utcOffsetMinutes: offset
      )
      try open(path) { try $0.insert(entry) }
      try open(path) { try #expect($0.fetch(id: entry.id) == entry) }
    }
  }

  // MARK: - Going back a version

  /// Runs the statements version 7 runs (JournalDatabase.swift at 4e877bb).
  @Test("version 7 still opens, reads and writes an upgraded journal")
  func versionSevenCanOpenIt() throws {
    try OldJournal.withFile(version: 7) { path in
      let before = try OldJournal.dump(path, version: 7)
      try open(path) { _ in }

      try OldJournal.execute(OldJournal.versionSevenOpen, at: path)
      let rows = try OldJournal.query("SELECT * FROM journal_entry ORDER BY created_at DESC", at: path)
      #expect(rows.map { Array($0.prefix(12)) } == before)
      try OldJournal.execute(OldJournal.versionSevenInsert, at: path)

      // Then the newer version again: no second copy, and nothing is lost.
      try open(path) { database in
        #expect(database.syncUpgradeFailure == nil)
        try #expect(database.count() == 4)
      }
      let copy = JournalSafeCopy.path(for: path)
      #expect(try OldJournal.query("SELECT COUNT(*) FROM journal_entry", at: copy) == [["3"]])
    }
  }

  // MARK: - Helpers

  private static let newEntry = LocalJournalEntry(
    createdAt: Date(timeIntervalSince1970: 1_800_000_000), userID: 7, curriculumID: 5, utcOffsetMinutes: -480
  )

  private func open(_ path: String, _ body: (JournalDatabase) throws -> Void) throws {
    let database = JournalDatabase(path: path)
    try database.open()
    defer { database.close() }
    try body(database)
  }

  /// A folder where the copy should go makes the copy fail.
  private func blockCopy(of path: String) throws {
    try FileManager.default.createDirectory(
      atPath: JournalSafeCopy.path(for: path), withIntermediateDirectories: false
    )
  }

  private static func upgradedColumns(version: Int) -> [String] {
    var columns = OldJournal.columnNames(version: version)
    if version < 2 { columns.append("retry_count") }
    if version < 3 { columns.append("entry_type") }
    return columns + ["utc_offset_minutes", "source", "deleted_at"]
  }
}

// MARK: - Journals made by earlier versions

/// Builds journals with the tables each earlier version created, taken from
/// its own source, holding three made-up entries.
private enum OldJournal {
  struct SQLError: Error { let message: String }

  static func withDirectory(_ body: (String) throws -> Void) throws {
    let directory = NSTemporaryDirectory() + "journal-upgrade-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: directory) }
    try body(directory)
  }

  static func withFile(version: Int, _ body: (String) throws -> Void) throws {
    try withDirectory { directory in
      let path = directory + "/journal.sqlite"
      try execute(schema(version: version) + inserts(version: version), at: path)
      try body(path)
    }
  }

  /// The table's columns, in the order the version created them.
  static func columnNames(version: Int) -> [String] {
    var names = [
      "id", "server_id", "created_at", "user_id", "curriculum_id",
      "secondary_curriculum_id", "strategy_id", "initiated_by",
    ]
    if version >= 3 { names.append("entry_type") }
    names += ["sync_status", "last_sync_attempt"]
    if version >= 2 { names.append("retry_count") }
    return names
  }

  /// What the app should read from the file, newest first.
  static func entries(version: Int) -> [LocalJournalEntry] {
    [entry(3), entry(2), entry(1)].map { entry in
      var entry = entry
      if version < 2 { entry.retryCount = 0 }
      return entry
    }
  }

  private static func entry(_ number: Int) -> LocalJournalEntry {
    var entry = LocalJournalEntry(
      id: UUID(uuidString: "00000000-0000-4000-8000-00000000000\(number)")!,
      createdAt: Date(timeIntervalSince1970: 1_700_000_000.125 + Double(number) * 1000),
      userID: 188_900_967_593_046,
      curriculumID: 10 + number,
      secondaryCurriculumID: number == 1 ? nil : 20 + number,
      strategyID: number == 3 ? -1 : 41,
      initiatedBy: number == 2 ? .scheduled : .self_initiated
    )
    switch number {
    case 1:
      entry.serverId = 901
      entry.syncStatus = .synced
      entry.lastSyncAttempt = Date(timeIntervalSince1970: 1_700_005_000.5)
    case 2:
      entry.syncStatus = .failed
      entry.lastSyncAttempt = Date(timeIntervalSince1970: 1_700_006_000.5)
      entry.retryCount = 3
    default:
      break
    }
    return entry
  }

  private static func inserts(version: Int) -> String {
    let names = columnNames(version: version)
    return [entry(1), entry(2), entry(3)].map { entry in
      let values: [String: String] = [
        "id": "'\(entry.id.uuidString)'",
        "server_id": sql(entry.serverId),
        "created_at": "\(entry.createdAt.timeIntervalSince1970)",
        "user_id": "\(entry.userID)",
        "curriculum_id": sql(entry.curriculumID),
        "secondary_curriculum_id": sql(entry.secondaryCurriculumID),
        "strategy_id": sql(entry.strategyID),
        "initiated_by": "'\(entry.initiatedBy.rawValue)'",
        "entry_type": "'emotion'",
        "sync_status": "'\(entry.syncStatus.rawValue)'",
        "last_sync_attempt": sql(entry.lastSyncAttempt?.timeIntervalSince1970),
        "retry_count": "\(entry.retryCount)",
      ]
      let row = names.map { values[$0]! }.joined(separator: ", ")
      return "INSERT INTO journal_entry (\(names.joined(separator: ", "))) VALUES (\(row));"
    }.joined(separator: "\n")
  }

  private static func sql(_ value: (some CustomStringConvertible)?) -> String {
    value.map(\.description) ?? "NULL"
  }

  private static func schema(version: Int) -> String {
    let curriculum = version < 3 ? "INTEGER NOT NULL" : "INTEGER"
    let entryType = version < 3 ? "" : "entry_type TEXT NOT NULL DEFAULT 'emotion',"
    let retryCount = version < 2 ? "" : ", retry_count INTEGER NOT NULL DEFAULT 0"
    var sql = """
      CREATE TABLE schema_version (version INTEGER PRIMARY KEY);
      INSERT INTO schema_version (version) VALUES (\(version));
      CREATE TABLE journal_entry (
        id TEXT PRIMARY KEY,
        server_id INTEGER,
        created_at REAL NOT NULL,
        user_id INTEGER NOT NULL,
        curriculum_id \(curriculum),
        secondary_curriculum_id INTEGER,
        strategy_id INTEGER,
        initiated_by TEXT NOT NULL,
        \(entryType)
        sync_status TEXT NOT NULL DEFAULT 'pending',
        last_sync_attempt REAL
        \(retryCount)
      );
      CREATE INDEX idx_journal_user_created ON journal_entry(user_id, created_at DESC);
      CREATE INDEX idx_journal_sync_status ON journal_entry(sync_status);
      CREATE INDEX idx_journal_curriculum ON journal_entry(curriculum_id);
      CREATE UNIQUE INDEX idx_journal_server_id ON journal_entry(server_id) WHERE server_id IS NOT NULL;
    """
    if version >= 3 {
      sql += "CREATE INDEX idx_journal_entry_type ON journal_entry(entry_type);"
    }
    if version >= 4 {
      sql += """
        CREATE INDEX idx_journal_strategy ON journal_entry(strategy_id);
        CREATE INDEX idx_journal_created_curriculum ON journal_entry(created_at, curriculum_id);
      """
    }
    if version >= 7 {
      sql += customStrategyTable
    }
    return sql
  }

  private static let customStrategyTable = """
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

  /// What version 7 runs on opening a journal that already has its tables.
  static let versionSevenOpen = """
    CREATE TABLE IF NOT EXISTS schema_version (version INTEGER PRIMARY KEY);
    INSERT INTO schema_version (version) SELECT 7 WHERE NOT EXISTS (SELECT 1 FROM schema_version);
    \(customStrategyTable)
    DELETE FROM schema_version;
    INSERT INTO schema_version (version) VALUES (7);
    CREATE INDEX IF NOT EXISTS idx_journal_strategy ON journal_entry(strategy_id);
  """

  static let versionSevenInsert = """
    INSERT INTO journal_entry (
      id, server_id, created_at, user_id, curriculum_id,
      secondary_curriculum_id, strategy_id, initiated_by, entry_type,
      sync_status, last_sync_attempt, retry_count
    ) VALUES (
      '00000000-0000-4000-8000-000000000004', NULL, 1700009000.0, 7, 5, NULL, NULL, 'self', 'emotion',
      'pending', NULL, 0
    );
  """

  // MARK: Raw access, so the code under test isn't what checks itself

  static func execute(_ sql: String, at path: String) throws {
    try connect(path) { db in
      guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw SQLError(message: String(cString: sqlite3_errmsg(db)))
      }
    }
  }

  /// Every value of the version's own columns, as SQLite writes it out.
  static func dump(_ path: String, version: Int) throws -> [[String]] {
    let names = columnNames(version: version).joined(separator: ", ")
    return try query("SELECT \(names) FROM journal_entry ORDER BY created_at DESC", at: path)
  }

  static func columns(_ path: String) throws -> [String] {
    try query("SELECT name FROM pragma_table_info('journal_entry')", at: path).map { $0[0] }
  }

  static func query(_ sql: String, at path: String) throws -> [[String]] {
    try connect(path) { db in
      var statement: OpaquePointer?
      guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
        throw SQLError(message: String(cString: sqlite3_errmsg(db)))
      }
      defer { sqlite3_finalize(statement) }
      var rows: [[String]] = []
      while sqlite3_step(statement) == SQLITE_ROW {
        rows.append((0 ..< sqlite3_column_count(statement)).map { column in
          sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "NULL"
        })
      }
      return rows
    }
  }

  private static func connect<Result>(_ path: String, _ body: (OpaquePointer?) throws -> Result) throws -> Result {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open(path, &db) == SQLITE_OK else { throw SQLError(message: "can't open \(path)") }
    return try body(db)
  }
}
