import Foundation
import SQLite3

/// Persistence for the user's own strategies.
///
/// Implemented by the journal repositories because the two share one database:
/// journal entries point at these rows, and deleting a strategy has to look at
/// the entries.
protocol CustomStrategyRepositoryProtocol {
  /// Every saved strategy, archived ones included, oldest first.
  func fetchCustomStrategies() throws -> [CustomStrategy]

  /// Adds the strategy, or replaces the one with the same id.
  func saveCustomStrategy(_ strategy: CustomStrategy) throws

  /// Deletes the strategy, or archives it when a journal entry or another
  /// device still needs its name.
  func removeCustomStrategy(id: Int) throws
}

extension JournalRepository: CustomStrategyRepositoryProtocol {
  func fetchCustomStrategies() throws -> [CustomStrategy] {
    try openDatabase().fetchCustomStrategies()
  }

  func saveCustomStrategy(_ strategy: CustomStrategy) throws {
    try openDatabase().saveCustomStrategy(strategy)
  }

  func removeCustomStrategy(id: Int) throws {
    try openDatabase().removeCustomStrategy(id: id)
  }
}

// MARK: - SQLite

extension JournalDatabase {
  func fetchCustomStrategies() throws -> [CustomStrategy] {
    let sql = """
      SELECT id, uuid, name, color, phase_id, created_at, is_archived
      FROM custom_strategy ORDER BY created_at, id DESC
    """
    var strategies: [CustomStrategy] = []
    try withStatement(sql) { statement in
      var result = sqlite3_step(statement)
      while result == SQLITE_ROW {
        // Every row is kept, even a damaged one: skipping it would free its id
        // for a new strategy, which past entries would then point at.
        strategies.append(CustomStrategy(
          id: Int(sqlite3_column_int64(statement, 0)),
          uuid: UUID(uuidString: text(statement, 1)) ?? UUID(),
          name: text(statement, 2),
          color: text(statement, 3),
          phaseID: Int(sqlite3_column_int64(statement, 4)),
          createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 5)),
          isArchived: sqlite3_column_int(statement, 6) != 0
        ))
        result = sqlite3_step(statement)
      }
      guard result == SQLITE_DONE else {
        throw JournalDatabaseError.failedToQuery(String(cString: sqlite3_errmsg(db)))
      }
    }
    return strategies
  }

  func saveCustomStrategy(_ strategy: CustomStrategy) throws {
    guard let strategyClock else { return try write(strategy) }
    try inTransaction {
      try write(strategy)
      try recordChange(toStrategy: strategy.id, now: strategyClock())
    }
  }

  private func write(_ strategy: CustomStrategy) throws {
    let sql = """
      INSERT OR REPLACE INTO custom_strategy
        (id, uuid, name, color, phase_id, created_at, is_archived)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    """
    try withStatement(sql) { statement in
      sqlite3_bind_int64(statement, 1, Int64(strategy.id))
      sqlite3_bind_text(statement, 2, strategy.uuid.uuidString, -1, SQLITE_TRANSIENT)
      sqlite3_bind_text(statement, 3, strategy.name, -1, SQLITE_TRANSIENT)
      sqlite3_bind_text(statement, 4, strategy.color, -1, SQLITE_TRANSIENT)
      sqlite3_bind_int64(statement, 5, Int64(strategy.phaseID))
      sqlite3_bind_double(statement, 6, strategy.createdAt.timeIntervalSince1970)
      sqlite3_bind_int(statement, 7, strategy.isArchived ? 1 : 0)
      try finish(statement)
    }
  }

  func removeCustomStrategy(id: Int) throws {
    if let strategyClock {
      try inTransaction {
        try withStatement("UPDATE custom_strategy SET is_archived = 1 WHERE id = ?") { statement in
          sqlite3_bind_int64(statement, 1, Int64(id))
          try finish(statement)
        }
        try recordChange(toStrategy: id, now: strategyClock())
      }
      return
    }
    // Archive first: the delete below only touches a row no entry points at,
    // so a strategy is never lost between the two statements.
    let archiveSQL = """
      UPDATE custom_strategy SET is_archived = 1
      WHERE id = ?1 AND EXISTS (SELECT 1 FROM journal_entry WHERE strategy_id = ?1)
    """
    let deleteSQL = """
      DELETE FROM custom_strategy
      WHERE id = ?1 AND NOT EXISTS (SELECT 1 FROM journal_entry WHERE strategy_id = ?1)
    """
    for sql in [archiveSQL, deleteSQL] {
      try withStatement(sql) { statement in
        sqlite3_bind_int64(statement, 1, Int64(id))
        try finish(statement)
      }
    }
  }

  /// Makes the strategy wait to be sent. Clocks differ, so a change always
  /// counts as later than the one it replaces.
  private func recordChange(toStrategy id: Int, now: Date) throws {
    let sql = """
      INSERT INTO own_strategy_sync (uuid, changed_at)
      SELECT uuid, created_at FROM custom_strategy WHERE id = ?1
      ON CONFLICT (uuid) DO UPDATE SET
        changed_at = max(?2, changed_at + \(JournalSyncStore.justAfter)), is_waiting = 1, rejected_reason = NULL
    """
    try withStatement(sql) { statement in
      sqlite3_bind_int64(statement, 1, Int64(id))
      sqlite3_bind_double(statement, 2, now.timeIntervalSince1970)
      try finish(statement)
    }
  }

  private func text(_ statement: OpaquePointer?, _ column: Int32) -> String {
    sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
  }

  private func withStatement(_ sql: String, _ body: (OpaquePointer?) throws -> Void) throws {
    guard let db else { throw JournalDatabaseError.databaseNotOpen }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      throw JournalDatabaseError.failedToQuery(String(cString: sqlite3_errmsg(db)))
    }
    defer { sqlite3_finalize(statement) }
    try body(statement)
  }

  /// Runs a statement that returns no rows.
  private func finish(_ statement: OpaquePointer?) throws {
    guard sqlite3_step(statement) == SQLITE_DONE else {
      throw JournalDatabaseError.failedToUpdate(String(cString: sqlite3_errmsg(db)))
    }
  }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
