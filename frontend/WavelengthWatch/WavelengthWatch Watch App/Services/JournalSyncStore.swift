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

  private let database: JournalDatabase

  /// - Throws: when the journal couldn't be prepared for sync.
  init(database: JournalDatabase) throws {
    guard database.hasSyncColumns else {
      throw JournalDatabaseError.invalidData("the journal isn't ready for sync")
    }
    self.database = database
    try database.execRaw("""
      CREATE TABLE IF NOT EXISTS sync_state (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        account_id TEXT NOT NULL,
        cursor INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS stored_entry (entry_id TEXT PRIMARY KEY);
      CREATE INDEX IF NOT EXISTS idx_pending_change_entry ON pending_change(entry_id);
    """)
  }

  // MARK: - Whose journal this is

  /// The account this watch's entries went to, once any have.
  func accountID() throws -> String? {
    try rows("SELECT account_id FROM sync_state") { $0.text(0) }.first ?? nil
  }

  /// Ties the journal to an account. It never moves to another one.
  func claim(for accountID: String) throws {
    try run("INSERT OR IGNORE INTO sync_state (id, account_id) VALUES (1, ?)", [.text(accountID)])
  }

  func cursor() throws -> Int {
    try rows("SELECT cursor FROM sync_state") { $0.int(0) ?? 0 }.first ?? 0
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
      WHERE deleted_at IS NULL
        AND id NOT IN (SELECT entry_id FROM stored_entry)
        AND id NOT IN (SELECT entry_id FROM pending_change)
      ORDER BY created_at
    """, [.real(now.timeIntervalSince1970)])
  }

  /// The next changes to send, in the order they were made.
  func waitingChanges(limit: Int) throws -> [JournalChange] {
    try rows("""
      SELECT p.change_id, p.entry_id, p.kind, e.created_at, e.utc_offset_minutes, e.curriculum_id,
        e.secondary_curriculum_id, e.strategy_id, e.initiated_by
      FROM pending_change p LEFT JOIN journal_entry e ON e.id = p.entry_id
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
        curriculumID: row.int(5),
        secondaryCurriculumID: row.int(6),
        // A strategy someone added has a number only this watch knows.
        strategyID: row.int(7).flatMap { $0 > 0 ? $0 : nil },
        initiatedBy: row.text(8).flatMap(InitiatedBy.init(rawValue:)) ?? .self_initiated
      )
    }.compactMap(\.self)
  }

  func waitingCount() throws -> Int {
    try rows("SELECT COUNT(*) FROM pending_change WHERE rejected_reason IS NULL") { $0.int(0) ?? 0 }.first ?? 0
  }

  /// Entries on this watch that the server has said it stored.
  func storedCount() throws -> Int {
    try rows("""
      SELECT COUNT(*) FROM journal_entry
      WHERE deleted_at IS NULL AND id IN (SELECT entry_id FROM stored_entry)
    """) { $0.int(0) ?? 0 }.first ?? 0
  }

  /// The entries the server refused, and why. They stay on the watch.
  func rejections() throws -> [UUID: String] {
    let found = try rows("""
      SELECT entry_id, rejected_reason FROM pending_change WHERE rejected_reason IS NOT NULL
    """) { ($0.uuid(0), $0.text(1)) }
    return found.reduce(into: [:]) { result, row in
      if let id = row.0, let reason = row.1 { result[id] = reason }
    }
  }

  /// Notes a try that got no answer.
  func recordFailedTry(of changes: [JournalChange], now: Date) throws {
    try inTransaction {
      for change in changes {
        try run(
          "UPDATE pending_change SET attempts = attempts + 1, last_attempt_at = ? WHERE change_id = ?",
          [.real(now.timeIntervalSince1970), .text(change.changeID.uuidString)]
        )
      }
    }
  }

  /// When to try again: now if something waiting hasn't been tried.
  func nextTry() throws -> Date? {
    let times = try rows("""
      SELECT attempts, last_attempt_at FROM pending_change WHERE rejected_reason IS NULL
    """) { row -> Date in
      guard let attempts = row.int(0), attempts > 0, let last = row.real(1) else { return .distantPast }
      let pause = min(Self.firstPause * pow(2, Double(min(attempts, 20) - 1)), Self.longestPause)
      return Date(timeIntervalSince1970: last + pause)
    }
    return times.min()
  }

  // MARK: - What the server said

  /// Takes in an answer, all of it or none of it, so that the cursor never
  /// passes a change this watch hasn't kept.
  func apply(_ response: JournalSyncResponse, userID: Int, now: Date) throws {
    try inTransaction {
      for id in response.accepted {
        try run("""
          INSERT OR IGNORE INTO stored_entry (entry_id)
          SELECT entry_id FROM pending_change WHERE change_id = ? AND kind = 'put'
        """, [.text(id.uuidString)])
        try run("DELETE FROM pending_change WHERE change_id = ?", [.text(id.uuidString)])
      }
      for rejection in response.rejected {
        try run(
          "UPDATE pending_change SET rejected_reason = ? WHERE change_id = ?",
          [.text(rejection.reason), .text(rejection.changeID.uuidString)]
        )
      }
      for change in response.changes {
        switch change.kind {
        case .put: try applyPut(change, userID: userID)
        case .delete: try applyDelete(change, now: now)
        }
      }
      try run("UPDATE sync_state SET cursor = max(cursor, ?)", [.int(response.cursor)])
    }
  }

  private func applyPut(_ change: JournalChange, userID: Int) throws {
    let id = Value.text(change.entryID.uuidString)
    guard let createdAt = change.createdAt else {
      throw JournalDatabaseError.invalidData("an entry without a date")
    }
    // Not `OR IGNORE`, which would also pass over an entry the table refuses.
    try run("""
      INSERT INTO journal_entry (
        id, created_at, user_id, curriculum_id, secondary_curriculum_id, strategy_id,
        initiated_by, entry_type, sync_status, utc_offset_minutes, source
      ) VALUES (?, ?, ?, ?, ?, ?, ?, 'emotion', 'synced', ?, ?)
      ON CONFLICT (id) DO NOTHING
    """, [
      id, .real(createdAt.timeIntervalSince1970), .int(userID), .int(change.curriculumID),
      .int(change.secondaryCurriculumID), .int(change.strategyID),
      .text((change.initiatedBy ?? .self_initiated).rawValue),
      .int(change.utcOffsetMinutes), .text(change.source ?? "server"),
    ])
    // For an entry already here this is a correction, or the echo of what this
    // watch sent. The echo must change nothing: the server may round the time,
    // and doesn't know the strategies someone added here. A deleted entry stays
    // deleted, and a change still waiting here will reach the server later and
    // so be the current one.
    try run("""
      UPDATE journal_entry SET
        created_at = CASE WHEN abs(created_at - ?2) < 1 THEN created_at ELSE ?2 END,
        curriculum_id = ?3,
        secondary_curriculum_id = ?4,
        strategy_id = CASE WHEN ?5 IS NULL AND strategy_id < 0 THEN strategy_id ELSE ?5 END,
        initiated_by = coalesce(?6, initiated_by),
        utc_offset_minutes = coalesce(?7, utc_offset_minutes)
      WHERE id = ?1 AND deleted_at IS NULL
        AND id NOT IN (SELECT entry_id FROM pending_change)
    """, [
      id, .real(createdAt.timeIntervalSince1970), .int(change.curriculumID),
      .int(change.secondaryCurriculumID), .int(change.strategyID),
      .text(change.initiatedBy?.rawValue), .int(change.utcOffsetMinutes),
    ])
    try run("INSERT OR IGNORE INTO stored_entry (entry_id) VALUES (?)", [id])
  }

  /// Hides the entry and keeps the row.
  private func applyDelete(_ change: JournalChange, now: Date) throws {
    let id = Value.text(change.entryID.uuidString)
    try run(
      "UPDATE journal_entry SET deleted_at = ? WHERE id = ? AND deleted_at IS NULL",
      [.real(now.timeIntervalSince1970), id]
    )
    try run("DELETE FROM pending_change WHERE entry_id = ?", [id])
  }

  // MARK: - SQLite

  private enum Value {
    case text(String?), int(Int?), real(Double)
  }

  private struct Row {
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

  private func inTransaction(_ work: () throws -> Void) throws {
    try database.execRaw("BEGIN IMMEDIATE")
    do {
      try work()
      try database.execRaw("COMMIT")
    } catch {
      // Some failures end the transaction by themselves.
      if sqlite3_get_autocommit(database.db) == 0 {
        try database.execRaw("ROLLBACK")
      }
      throw error
    }
  }

  private func run(_ sql: String, _ values: [Value] = []) throws {
    _ = try rows(sql, values) { _ in () }
  }

  private func rows<T>(_ sql: String, _ values: [Value] = [], _ read: (Row) -> T) throws -> [T] {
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
