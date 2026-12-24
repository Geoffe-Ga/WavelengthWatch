import Foundation
import SQLite3

/// What sync remembers, kept in the journal's own database so that it can
/// never disagree with the entries.
///
/// An entry waits until the server accepts it. Which ones still have to go is
/// worked out from the entries themselves, so one logged by an earlier version
/// of the app, which knows nothing of sync, is found too.
struct JournalSyncStore {
  /// The longest pause between tries. There is no limit on their number.
  static let longestPause: TimeInterval = 3600
  private static let firstPause: TimeInterval = 30

  /// IDs that can be read. A row with a damaged one is skipped everywhere in
  /// the app, and must not hold up the others here.
  static let readableID = "GLOB '" + "8-4-4-4-12".split(separator: "-")
    .map { String(repeating: "[0-9A-Fa-f]", count: Int($0)!) }.joined(separator: "-") + "'"

  let database: JournalDatabase
  /// What stands for no feeling: tables made before version 3 can't hold NULL.
  private var noFeeling: Int?

  /// - Parameter now: also tells when someone's own strategy changes from here on.
  /// - Throws: when the journal couldn't be prepared for sync.
  init(database: JournalDatabase, now: @escaping () -> Date = Date.init) throws {
    guard database.hasSyncColumns else {
      throw JournalDatabaseError.invalidData("the journal isn't ready for sync")
    }
    self.database = database
    try database.execRaw("""
      CREATE TABLE IF NOT EXISTS sync_state (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        account_id TEXT,
        journal_id TEXT,
        cursor INTEGER NOT NULL DEFAULT 0,
        has_read_all INTEGER NOT NULL DEFAULT 0,
        is_gone INTEGER NOT NULL DEFAULT 0,
        failed_tries INTEGER NOT NULL DEFAULT 0,
        retry_at REAL,
        is_servers_pause INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS stored_entry (
        entry_id TEXT PRIMARY KEY,
        is_listed INTEGER NOT NULL DEFAULT 0,
        is_deleted INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS last_sync (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        finished_at REAL NOT NULL
      );
      INSERT OR IGNORE INTO sync_state (id) VALUES (1);
      CREATE INDEX IF NOT EXISTS idx_pending_change_entry ON pending_change(entry_id);
    """)
    let isRequired = try rows(
      "SELECT 1 FROM pragma_table_info('journal_entry') WHERE name = 'curriculum_id' AND \"notnull\" = 1"
    ) { _ in true }
    self.noFeeling = isRequired.isEmpty ? nil : 0
    try prepareStrategies(now: now())
    database.strategyClock = now
  }

  // MARK: - Whose journal this is

  /// The account this watch's entries went to, once any have.
  func accountID() throws -> String? {
    try rows("SELECT account_id FROM sync_state") { $0.text(0) }.first ?? nil
  }

  /// Ties the journal to an account, unless it is tied to one already.
  func claim(for accountID: String) throws {
    try run("UPDATE sync_state SET account_id = ? WHERE account_id IS NULL", [.text(accountID)])
  }

  func unclaim() throws {
    try run("UPDATE sync_state SET account_id = NULL")
  }

  /// How much of which journal this watch has read.
  struct Place: Equatable {
    var journal: UUID?
    var cursor = 0
    /// Whether it has been read to the end once.
    var hasReadAll = false
  }

  func place() throws -> Place {
    try rows("SELECT journal_id, cursor, has_read_all FROM sync_state") {
      Place(journal: $0.uuid(0), cursor: $0.int(1) ?? 0, hasReadAll: $0.int(2) == 1)
    }.first ?? Place()
  }

  /// Whether the account still has the journal. Unless it does, nothing is sent
  /// before the person says so.
  enum Presence: Int {
    case there = 0
    case erased = 1
    /// The person asked to erase it, and no answer came.
    case unknown = 2
  }

  func presence() throws -> Presence {
    try rows("SELECT is_gone FROM sync_state") { $0.int(0).flatMap(Presence.init(rawValue:)) }.first.flatMap(\.self) ?? .there
  }

  func setPresence(_ presence: Presence) throws {
    try run("UPDATE sync_state SET is_gone = ?", [.int(presence.rawValue)])
  }

  /// Forgets what the server is known to hold, and nothing else, so that the
  /// journal is read from the start and what it lacks is sent again. A change
  /// that the server still has keeps its ID, so it isn't stored twice.
  func startOver() throws {
    try database.inTransaction { try forgetServer() }
  }

  /// Makes the entries here part of another journal, because the person said so.
  ///
  /// - Parameter accountID: nil leaves them to whoever signs in next.
  func startNewJournal(for accountID: String?) throws {
    try database.inTransaction {
      try forgetServer()
      try run("UPDATE sync_state SET account_id = ?, is_gone = 0", [.text(accountID)])
      try run("DELETE FROM last_sync")
      // It may take what the other one refused.
      try run("UPDATE pending_change SET rejected_reason = NULL")
    }
  }

  /// Erases every entry, the copies of the journal beside it, and what the old
  /// upload still had to send. Strategies someone added stay, but not those
  /// they removed, whose names only the entries needed. While any stay, so does
  /// whose they are and that the journal was erased, or the next sign-in would
  /// send them without asking.
  ///
  /// The copies go first: if something fails, the journal itself is whole.
  func eraseEntries() throws {
    try JournalSafeCopy.removeAll(besideDatabaseAt: database.databasePath)
    // Writes over what it deletes.
    try database.execRaw("PRAGMA secure_delete = ON")
    try database.inTransaction {
      for table in ["journal_entry", "pending_change", "stored_entry", "last_sync", "unnamed_strategy"] {
        try run("DELETE FROM \(table)")
      }
      try run("DELETE FROM custom_strategy WHERE is_archived = 1")
      if try hasStrategies() {
        try run("""
          UPDATE sync_state SET journal_id = NULL, cursor = 0, has_read_all = 0, has_corrected = 0,
            failed_tries = 0, retry_at = NULL, is_servers_pause = 0
        """)
      } else {
        try run("DELETE FROM sync_state")
        try run("INSERT INTO sync_state (id) VALUES (1)")
      }
      try run("DELETE FROM own_strategy_sync WHERE uuid NOT IN (SELECT uuid FROM custom_strategy)")
      try makeStrategiesWait()
    }
  }

  private func forgetServer() throws {
    try run("UPDATE sync_state SET journal_id = NULL, cursor = 0, has_read_all = 0, has_corrected = 0")
    try run("DELETE FROM stored_entry WHERE is_deleted = 0")
    try makeStrategiesWait()
  }

  // MARK: - What waits

  /// Queues every entry the server doesn't have, oldest first.
  ///
  /// The change takes the entry's own ID, so queueing the same entry twice,
  /// even from a restored copy of the journal, is the same change.
  func queueUnsentEntries(now: Date) throws {
    try run("""
      INSERT OR IGNORE INTO pending_change (change_id, entry_id, kind, queued_at)
      SELECT id, id, 'put', ? FROM journal_entry
      WHERE deleted_at IS NULL AND id \(Self.readableID)
        AND id NOT IN (SELECT entry_id FROM stored_entry)
        AND id NOT IN (SELECT entry_id FROM pending_change)
      ORDER BY created_at
    """, [.real(now.timeIntervalSince1970)])
  }

  /// The next changes to send, in the order they were made.
  func waitingChanges(limit: Int) throws -> [JournalChange] {
    try rows("""
      SELECT p.change_id, p.entry_id, p.kind, e.created_at, e.utc_offset_minutes, e.curriculum_id,
        e.secondary_curriculum_id, e.strategy_id, e.initiated_by, coalesce(c.uuid, u.own_strategy_id)
      FROM pending_change p LEFT JOIN journal_entry e ON e.id = p.entry_id
        LEFT JOIN custom_strategy c ON c.id = e.strategy_id AND c.id < 0
        LEFT JOIN unnamed_strategy u ON u.entry_id = e.id AND e.strategy_id IS NULL
      WHERE p.rejected_reason IS NULL AND (p.kind = 'delete' OR e.id IS NOT NULL)
      ORDER BY p.rowid LIMIT ?
    """, [.int(limit)]) { row -> JournalChange? in
      guard let changeID = row.uuid(0), let entryID = row.uuid(1),
            let kind = row.text(2).flatMap(JournalChange.Kind.init(rawValue:))
      else { return nil }
      guard kind == .put else {
        return JournalChange(changeID: changeID, entryID: entryID, kind: .delete)
      }
      return JournalChange(
        changeID: changeID,
        entryID: entryID,
        kind: .put,
        createdAt: row.real(3).map(Date.init(timeIntervalSince1970:)),
        utcOffsetMinutes: row.int(4),
        curriculumID: row.int(5).flatMap { $0 == 0 ? nil : $0 },
        secondaryCurriculumID: row.int(6),
        // A strategy someone added has a number only this watch knows.
        strategyID: row.int(7).flatMap { $0 > 0 ? $0 : nil },
        ownStrategyID: row.uuid(9),
        initiatedBy: row.text(8).flatMap(InitiatedBy.init(rawValue:)) ?? .self_initiated
      )
    }.compactMap(\.self)
  }

  func waitingCount() throws -> Int {
    try rows("""
      SELECT COUNT(*) FROM pending_change
      WHERE rejected_reason IS NULL
        AND (kind = 'delete' OR entry_id IN (SELECT id FROM journal_entry))
    """) { $0.int(0) ?? 0 }.first ?? 0
  }

  func entryCount() throws -> Int {
    try database.count()
  }

  /// Entries on this watch that the server has listed. Its list is read from
  /// its own journal, so this is its count and not only its promise.
  func storedCount() throws -> Int {
    try rows("""
      SELECT COUNT(*) FROM journal_entry
      WHERE deleted_at IS NULL AND id IN (SELECT entry_id FROM stored_entry WHERE is_listed = 1)
    """) { $0.int(0) ?? 0 }.first ?? 0
  }

  struct Refusal: Equatable, Identifiable {
    let id: UUID
    let date: Date?
    let reason: String
  }

  /// The entries the server refused, newest first. They stay on the watch.
  func refusals() throws -> [Refusal] {
    try rows("""
      SELECT p.entry_id, e.created_at, p.rejected_reason
      FROM pending_change p JOIN journal_entry e ON e.id = p.entry_id
      WHERE p.rejected_reason IS NOT NULL ORDER BY e.created_at DESC
    """) { row -> Refusal? in
      guard let id = row.uuid(0), let reason = row.text(2) else { return nil }
      return Refusal(id: id, date: row.real(1).map(Date.init(timeIntervalSince1970:)), reason: reason)
    }.compactMap(\.self)
  }

  // MARK: - Pauses

  /// When to try again after a failed try, and whether the server asked for it.
  func pause() throws -> (until: Date, isServers: Bool)? {
    try rows("SELECT retry_at, is_servers_pause FROM sync_state WHERE retry_at IS NOT NULL") {
      (Date(timeIntervalSince1970: $0.real(0) ?? 0), $0.int(1) == 1)
    }.first
  }

  /// Waits as long as the server asked, or twice as long as the last time.
  func recordFailedTry(now: Date, retryAfter: TimeInterval?) throws {
    let tries = try rows("SELECT failed_tries FROM sync_state") { $0.int(0) ?? 0 }.first ?? 0
    let pause = retryAfter ?? min(Self.firstPause * pow(2, Double(min(tries, 20))), Self.longestPause)
    try run(
      "UPDATE sync_state SET failed_tries = ?, retry_at = ?, is_servers_pause = ?",
      [.int(tries + 1), .real(now.addingTimeInterval(pause).timeIntervalSince1970), .int(retryAfter == nil ? 0 : 1)]
    )
  }

  func recordSuccess(now: Date) throws {
    try run("UPDATE sync_state SET failed_tries = 0, retry_at = NULL, is_servers_pause = 0")
    try run("INSERT OR REPLACE INTO last_sync (id, finished_at) VALUES (1, ?)", [.real(now.timeIntervalSince1970)])
  }

  func lastSync() throws -> Date? {
    try rows("SELECT finished_at FROM last_sync") { $0.real(0).map(Date.init(timeIntervalSince1970:)) }.first ?? nil
  }

  // MARK: - What the server said

  /// Takes in an answer, all of it or none of it, so that the cursor never
  /// passes a change this watch hasn't kept.
  ///
  /// - Parameters:
  ///   - sent: the changes it answers, in the order they were sent.
  ///   - strategies: the same for someone's own strategies.
  func apply(
    _ response: JournalSyncResponse, to sent: [JournalChange], strategies: [OwnStrategyRecord] = [],
    userID: Int, now: Date
  ) throws {
    try database.inTransaction {
      for id in response.accepted {
        try run("""
          INSERT OR IGNORE INTO stored_entry (entry_id)
          SELECT entry_id FROM pending_change WHERE change_id = ? AND kind = 'put'
        """, [.text(id.uuidString)])
        try run("DELETE FROM pending_change WHERE change_id = ?", [.text(id.uuidString)])
      }
      for rejection in response.rejected where sent.indices.contains(rejection.index) {
        try run(
          "UPDATE pending_change SET rejected_reason = ? WHERE change_id = ?",
          [.text(rejection.reason), .text(sent[rejection.index].changeID.uuidString)]
        )
      }
      // First, because the entries name them.
      if let list = response.strategies {
        try applyStrategies(list, rejected: response.rejectedStrategies ?? [], to: strategies, now: now)
      }
      let hasCorrected = try hasCorrectedEntries()
      for change in response.changes {
        switch change.kind {
        case .put: try applyPut(change, userID: userID, hasCorrected: hasCorrected)
        case .delete: try applyDelete(change, now: now)
        }
      }
      try run("""
        UPDATE sync_state SET journal_id = ?, cursor = max(cursor, ?), has_read_all = max(has_read_all, ?)
      """, [.text(response.journal.uuidString), .int(response.cursor), .int(response.more ? 0 : 1)])
    }
  }

  /// - Parameter hasCorrected: whether everything from this watch now names its
  ///   own strategy. Before that, a change without one may only mean that the
  ///   version that sent it didn't know how to.
  private func applyPut(_ change: JournalChange, userID: Int, hasCorrected: Bool) throws {
    let id = Value.text(change.entryID.uuidString)
    // A delete wins, whatever comes after it.
    guard try rows("SELECT 1 FROM stored_entry WHERE entry_id = ? AND is_deleted = 1", [id], { _ in () }).isEmpty
    else { return }
    guard let createdAt = change.createdAt else {
      throw JournalDatabaseError.invalidData("an entry without a date")
    }
    let strategyID = try change.strategyID ?? change.ownStrategyID.flatMap(number(ofStrategy:))
    // Not `OR IGNORE`, which would also pass over an entry the table refuses.
    try run("""
      INSERT INTO journal_entry (
        id, created_at, user_id, curriculum_id, secondary_curriculum_id, strategy_id,
        initiated_by, entry_type, sync_status, utc_offset_minutes, source
      ) VALUES (?, ?, ?, ?, ?, ?, ?, 'emotion', 'synced', ?, ?)
      ON CONFLICT (id) DO NOTHING
    """, [
      id, .real(createdAt.timeIntervalSince1970), .int(userID), .int(change.curriculumID ?? noFeeling),
      .int(change.secondaryCurriculumID), .int(strategyID),
      .text((change.initiatedBy ?? .self_initiated).rawValue),
      .int(change.utcOffsetMinutes), .text(change.source ?? "server"),
    ])
    // For an entry already here this is a correction, or the echo of what this
    // watch sent. The echo must change nothing: the server may round the time.
    // A strategy that the server can't have been told of stays too. A deleted
    // entry stays deleted, and a change still waiting here will reach the server
    // later and so be the current one.
    try run("""
      UPDATE journal_entry SET
        created_at = CASE WHEN abs(created_at - ?2) < 1 THEN created_at ELSE ?2 END,
        curriculum_id = ?3,
        secondary_curriculum_id = ?4,
        strategy_id = CASE WHEN ?5 IS NULL AND ?8 IS NULL AND strategy_id < 0 AND (?9 = 0 OR strategy_id NOT IN
          (SELECT id FROM custom_strategy WHERE uuid \(Self.readableID))) THEN strategy_id ELSE ?5 END,
        initiated_by = coalesce(?6, initiated_by),
        utc_offset_minutes = coalesce(?7, utc_offset_minutes)
      WHERE id = ?1 AND deleted_at IS NULL
        AND id NOT IN (SELECT entry_id FROM pending_change)
    """, [
      id, .real(createdAt.timeIntervalSince1970), .int(change.curriculumID ?? noFeeling),
      .int(change.secondaryCurriculumID), .int(strategyID),
      .text(change.initiatedBy?.rawValue), .int(change.utcOffsetMinutes),
      .text(change.ownStrategyID?.uuidString), .int(hasCorrected ? 1 : 0),
    ])
    try rememberUnnamed(strategyID == nil ? change.ownStrategyID : nil, for: change.entryID)
    try run("""
      INSERT INTO stored_entry (entry_id, is_listed, names_own) VALUES (?1, 1, ?2)
      ON CONFLICT (entry_id) DO UPDATE SET is_listed = 1, names_own = ?2
    """, [id, .int(change.ownStrategyID == nil ? 0 : 1)])
  }

  /// Hides the entry and keeps the row. An entry this watch never had is
  /// remembered too.
  private func applyDelete(_ change: JournalChange, now: Date) throws {
    let id = Value.text(change.entryID.uuidString)
    try run(
      "UPDATE journal_entry SET deleted_at = ? WHERE id = ? AND deleted_at IS NULL",
      [.real(now.timeIntervalSince1970), id]
    )
    try run("DELETE FROM pending_change WHERE entry_id = ?", [id])
    try run("DELETE FROM unnamed_strategy WHERE entry_id = ?", [id])
    try run("""
      INSERT INTO stored_entry (entry_id, is_deleted) VALUES (?, 1)
      ON CONFLICT (entry_id) DO UPDATE SET is_deleted = 1
    """, [id])
  }

  // MARK: - SQLite

  enum Value {
    case text(String?), int(Int?), real(Double)
  }

  struct Row {
    let statement: OpaquePointer?

    private func isNull(_ column: Int32) -> Bool {
      sqlite3_column_type(statement, column) == SQLITE_NULL
    }

    func text(_ column: Int32) -> String? {
      sqlite3_column_text(statement, column).map { String(cString: $0) }
    }

    func int(_ column: Int32) -> Int? {
      isNull(column) ? nil : Int(sqlite3_column_int64(statement, column))
    }

    func real(_ column: Int32) -> Double? {
      isNull(column) ? nil : sqlite3_column_double(statement, column)
    }

    func uuid(_ column: Int32) -> UUID? {
      text(column).flatMap(UUID.init(uuidString:))
    }
  }

  func run(_ sql: String, _ values: [Value] = []) throws {
    _ = try rows(sql, values) { _ in () }
  }

  func rows<T>(_ sql: String, _ values: [Value] = [], _ read: (Row) -> T) throws -> [T] {
    guard let db = database.db else { throw JournalDatabaseError.databaseNotOpen }
    func failure() -> JournalDatabaseError {
      .failedToQuery(String(cString: sqlite3_errmsg(db)))
    }

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
    defer { sqlite3_finalize(statement) }
    for (index, value) in values.enumerated() {
      let position = Int32(index + 1)
      let result = switch value {
      case let .text(text?): sqlite3_bind_text(statement, position, text, -1, SQLITE_TRANSIENT)
      case let .int(number?): sqlite3_bind_int64(statement, position, Int64(number))
      case let .real(number): sqlite3_bind_double(statement, position, number)
      case .text(nil), .int(nil): sqlite3_bind_null(statement, position)
      }
      guard result == SQLITE_OK else { throw failure() }
    }

    var found: [T] = []
    var result = sqlite3_step(statement)
    while result == SQLITE_ROW {
      found.append(read(Row(statement: statement)))
      result = sqlite3_step(statement)
    }
    guard result == SQLITE_DONE else { throw failure() }
    return found
  }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
