import Foundation

/// The strategies someone added. The rules are under "Strategies someone
/// added" in `backend/docs/journal-sync.md`.
extension JournalSyncStore {
  /// How much later a change counts than the one it replaces, in seconds. More
  /// than the thousandth that a date can lose on its way to the server.
  static let justAfter = 0.01

  /// Finds what an earlier version of the app added or changed, which knows
  /// nothing of sync.
  func prepareStrategies(now: Date) throws {
    // `stored_…` is the strategy as the server last had it. `unnamed_strategy`
    // has the entries whose strategy hasn't arrived.
    try database.execRaw("""
      CREATE TABLE IF NOT EXISTS own_strategy_sync (
        uuid TEXT PRIMARY KEY,
        changed_at REAL NOT NULL,
        is_waiting INTEGER NOT NULL DEFAULT 1,
        rejected_reason TEXT,
        stored_name TEXT,
        stored_color TEXT,
        stored_phase_id INTEGER,
        stored_is_archived INTEGER
      );
      CREATE TABLE IF NOT EXISTS unnamed_strategy (
        entry_id TEXT PRIMARY KEY,
        own_strategy_id TEXT NOT NULL
      );
    """)
    // Whether every entry that went out before names its own strategy, and which
    // ones the server lists with theirs.
    for (table, column) in [("sync_state", "has_corrected"), ("stored_entry", "names_own")] {
      let isThere = try !rows(
        "SELECT 1 FROM pragma_table_info(?) WHERE name = ?", [.text(table), .text(column)], { _ in () }
      ).isEmpty
      if !isThere { try run("ALTER TABLE \(table) ADD COLUMN \(column) INTEGER NOT NULL DEFAULT 0") }
    }
    try database.inTransaction {
      try run("""
        INSERT OR IGNORE INTO own_strategy_sync (uuid, changed_at)
        SELECT uuid, created_at FROM custom_strategy WHERE uuid \(Self.readableID)
      """)
      try run("""
        UPDATE own_strategy_sync SET is_waiting = 1, changed_at = max(?, changed_at + \(Self.justAfter))
        WHERE is_waiting = 0 AND EXISTS (
          SELECT 1 FROM custom_strategy c WHERE c.uuid = own_strategy_sync.uuid AND (
            c.name IS NOT stored_name OR c.color IS NOT stored_color
            OR c.phase_id IS NOT stored_phase_id OR c.is_archived IS NOT stored_is_archived
          )
        )
      """, [.real(now.timeIntervalSince1970)])
    }
  }

  // MARK: - What waits

  /// The strategies to send, oldest first.
  func waitingStrategies(limit: Int) throws -> [OwnStrategyRecord] {
    try rows("""
      SELECT c.uuid, c.id, c.name, c.color, c.phase_id, c.created_at, s.changed_at, c.is_archived
      FROM own_strategy_sync s JOIN custom_strategy c ON c.uuid = s.uuid
      WHERE s.is_waiting = 1 AND s.rejected_reason IS NULL
      ORDER BY c.created_at, c.id DESC LIMIT ?
    """, [.int(limit)]) { row -> OwnStrategyRecord? in
      guard let id = row.uuid(0), let number = row.int(1), let name = row.text(2), let color = row.text(3),
            let phase = row.int(4), let createdAt = row.real(5), let changedAt = row.real(6) else { return nil }
      return OwnStrategyRecord(
        ownStrategyID: id, strategyID: number > 0 ? number : nil, name: name, color: color, phaseID: phase,
        createdAt: Date(timeIntervalSince1970: createdAt), changedAt: Date(timeIntervalSince1970: changedAt),
        isArchived: row.int(7) == 1
      )
    }.compactMap(\.self)
  }

  /// Sends all of them again, because the list that comes back may be old.
  func makeStrategiesWait() throws {
    try run("UPDATE own_strategy_sync SET is_waiting = 1, rejected_reason = NULL")
  }

  /// Whether there are any that sync would send.
  func hasStrategies() throws -> Bool {
    try !rows("SELECT 1 FROM custom_strategy WHERE uuid IN (SELECT uuid FROM own_strategy_sync) LIMIT 1") { _ in () }
      .isEmpty
  }

  struct RefusedStrategy: Equatable, Identifiable {
    let id: UUID
    let name: String
    let reason: String
  }

  /// Those the server refused. They stay on the watch. One that was removed
  /// needs nothing from the person.
  func refusedStrategies() throws -> [RefusedStrategy] {
    try rows("""
      SELECT c.uuid, c.name, s.rejected_reason
      FROM own_strategy_sync s JOIN custom_strategy c ON c.uuid = s.uuid
      WHERE s.rejected_reason IS NOT NULL AND c.is_archived = 0 ORDER BY c.created_at, c.id DESC
    """) { row -> RefusedStrategy? in
      guard let id = row.uuid(0), let name = row.text(1), let reason = row.text(2) else { return nil }
      return RefusedStrategy(id: id, name: name, reason: reason)
    }.compactMap(\.self)
  }

  // MARK: - What the server said

  /// Puts the server's list in place of this watch's copy, except for what
  /// still waits here or was refused.
  func applyStrategies(
    _ list: [OwnStrategyRecord], rejected: [JournalSyncResponse.Rejection], to sent: [OwnStrategyRecord], now: Date
  ) throws {
    for rejection in rejected where sent.indices.contains(rejection.index) {
      try run("UPDATE own_strategy_sync SET rejected_reason = ? WHERE uuid = ? AND \(Self.unchangedSince)", [
        .text(rejection.reason), .text(sent[rejection.index].ownStrategyID.uuidString),
        .real(sent[rejection.index].changedAt.timeIntervalSince1970),
      ])
    }
    var listed: Set<String> = []
    for one in list {
      guard let id = try id(ofStrategyLike: one) else {
        try listed.insert(add(one, now: now))
        continue
      }
      listed.insert(id)
      if let sent = sent.first(where: { $0.ownStrategyID.uuidString == id }) {
        try run(
          "UPDATE own_strategy_sync SET is_waiting = 0 WHERE uuid = ? AND rejected_reason IS NULL AND \(Self.unchangedSince)",
          [.text(id), .real(sent.changedAt.timeIntervalSince1970)]
        )
      }
      try take(one, as: id)
    }
    // The server should have these and doesn't.
    let settled = try rows("SELECT uuid FROM own_strategy_sync WHERE is_waiting = 0") { $0.text(0) }
    for case let id? in settled where !listed.contains(id) {
      try run("UPDATE own_strategy_sync SET is_waiting = 1 WHERE uuid = ?", [.text(id)])
    }
    try nameEntries()
  }

  /// Whether it is still the one that was sent.
  private static let unchangedSince = "abs(changed_at - ?) < \(justAfter / 2)"

  /// This watch's ID for a strategy. One that used to be built in goes by its
  /// number, because two watches may each have made an ID for it.
  private func id(ofStrategyLike one: OwnStrategyRecord) throws -> String? {
    try rows("SELECT uuid FROM custom_strategy WHERE uuid = ? OR id = ?", [
      .text(one.ownStrategyID.uuidString), .int(one.strategyID),
    ]) { $0.text(0) }.first ?? nil
  }

  /// Takes over the server's version, unless this watch has a later one. One
  /// that was removed elsewhere goes either way.
  private func take(_ one: OwnStrategyRecord, as id: String) throws {
    if one.isArchived {
      try run("UPDATE custom_strategy SET is_archived = 1 WHERE uuid = ?", [.text(id)])
    }
    let isSettled = "(SELECT is_waiting FROM own_strategy_sync WHERE uuid = ?1) = 0"
    try run("""
      UPDATE custom_strategy SET name = ?2, color = ?3, phase_id = ?4, is_archived = ?5
      WHERE uuid = ?1 AND \(isSettled)
    """, [.text(id), .text(one.name), .text(one.color), .int(one.phaseID), .int(one.isArchived ? 1 : 0)])
    try run("""
      UPDATE own_strategy_sync SET stored_name = ?2, stored_color = ?3, stored_phase_id = ?4,
        stored_is_archived = ?5, changed_at = ?6
      WHERE uuid = ?1 AND is_waiting = 0
    """, [
      .text(id), .text(one.name), .text(one.color), .int(one.phaseID), .int(one.isArchived ? 1 : 0),
      .real(one.changedAt.timeIntervalSince1970),
    ])
  }

  /// Adds one from elsewhere, under a number that nothing here uses.
  ///
  /// - Returns: its ID.
  private func add(_ one: OwnStrategyRecord, now: Date) throws -> String {
    let id = one.ownStrategyID.uuidString
    // Known, yet not here: a version without sync deleted it.
    let wasRemoved = try !rows("SELECT 1 FROM own_strategy_sync WHERE uuid = ?", [.text(id)]) { _ in () }.isEmpty
    try run("""
      INSERT INTO custom_strategy (id, uuid, name, color, phase_id, created_at, is_archived)
      SELECT coalesce(?, min(lowest, 0) - 1), ?, ?, ?, ?, ?, ? FROM (
        SELECT min(coalesce((SELECT min(id) FROM custom_strategy), 0),
          coalesce((SELECT min(strategy_id) FROM journal_entry), 0)) AS lowest
      )
    """, [
      .int(one.strategyID), .text(id), .text(one.name), .text(one.color), .int(one.phaseID),
      .real(one.createdAt.timeIntervalSince1970), .int(one.isArchived || wasRemoved ? 1 : 0),
    ])
    let changedAt = one.changedAt.timeIntervalSince1970
    let isNews = wasRemoved && !one.isArchived
    try run("INSERT OR REPLACE INTO own_strategy_sync (uuid, changed_at, is_waiting) VALUES (?, ?, ?)", [
      .text(id), .real(isNews ? max(now.timeIntervalSince1970, changedAt + Self.justAfter) : changedAt),
      .int(isNews ? 1 : 0),
    ])
    try take(one, as: id)
    return id
  }

  // MARK: - The entries that used them

  func number(ofStrategy id: UUID) throws -> Int? {
    try rows("SELECT id FROM custom_strategy WHERE uuid = ?", [.text(id.uuidString)]) { $0.int(0) }.first ?? nil
  }

  /// Keeps the ID of a strategy this watch hasn't heard of, until it does.
  ///
  /// - Parameter id: nil when the entry has none like that.
  func rememberUnnamed(_ id: UUID?, for entry: UUID) throws {
    let isCurrent = "entry_id NOT IN (SELECT entry_id FROM pending_change)"
    try run("DELETE FROM unnamed_strategy WHERE entry_id = ? AND \(isCurrent)", [.text(entry.uuidString)])
    guard let id else { return }
    try run("""
      INSERT OR IGNORE INTO unnamed_strategy (entry_id, own_strategy_id)
      SELECT id, ? FROM journal_entry WHERE id = ? AND strategy_id IS NULL AND deleted_at IS NULL
        AND id NOT IN (SELECT entry_id FROM pending_change)
    """, [.text(id.uuidString), .text(entry.uuidString)])
  }

  private func nameEntries() throws {
    let known = """
      SELECT u.entry_id, c.id FROM unnamed_strategy u JOIN custom_strategy c ON c.uuid = u.own_strategy_id
    """
    try run("""
      UPDATE journal_entry SET strategy_id = (SELECT k.id FROM (\(known)) k WHERE k.entry_id = journal_entry.id)
      WHERE id IN (SELECT entry_id FROM (\(known)))
    """)
    try run("DELETE FROM unnamed_strategy WHERE entry_id IN (SELECT entry_id FROM (\(known)))")
  }

  // MARK: - What went out before

  func hasCorrectedEntries() throws -> Bool {
    try rows("SELECT has_corrected FROM sync_state") { $0.int(0) == 1 }.first ?? false
  }

  /// Queues a new change for each entry that may have gone out without its own
  /// strategy: from the version before this one, or in a backup that was put
  /// back. Not before everything was read, or it would undo what another device
  /// changed since.
  ///
  /// One that waits needs a new change too. The server may have the old one, if
  /// its answer was lost.
  func correctEntries(now: Date) throws {
    guard try !hasCorrectedEntries() else { return }
    let usesOwn = """
      strategy_id IN (SELECT id FROM custom_strategy WHERE id < 0 AND uuid \(Self.readableID)) AND deleted_at IS NULL
    """
    try database.inTransaction {
      let waiting = try rows("""
        SELECT change_id FROM pending_change WHERE kind = 'put' AND rejected_reason IS NULL
          AND entry_id IN (SELECT id FROM journal_entry WHERE \(usesOwn))
      """) { $0.text(0) }
      for change in waiting {
        try run(
          "UPDATE pending_change SET change_id = ? WHERE change_id = ?", [.text(UUID().uuidString), .text(change)]
        )
      }
      let stored = try rows("""
        SELECT id FROM journal_entry WHERE \(usesOwn)
          AND id IN (SELECT entry_id FROM stored_entry WHERE is_deleted = 0 AND names_own = 0)
          AND id NOT IN (SELECT entry_id FROM pending_change)
        ORDER BY created_at
      """) { $0.text(0) }
      for entry in stored {
        try run(
          "INSERT INTO pending_change (change_id, entry_id, kind, queued_at) VALUES (?, ?, 'put', ?)",
          [.text(UUID().uuidString), .text(entry), .real(now.timeIntervalSince1970)]
        )
      }
      try run("UPDATE sync_state SET has_corrected = 1")
    }
  }
}
