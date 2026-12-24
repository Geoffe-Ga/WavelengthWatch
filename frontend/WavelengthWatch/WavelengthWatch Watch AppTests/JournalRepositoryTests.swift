import Foundation
import SQLite3
import Testing
@testable import WavelengthWatch_Watch_App

struct JournalRepositoryTests {
  // MARK: - InMemoryRepository Tests

  @Test func inMemorySavesEntry() throws {
    let repo = InMemoryJournalRepository()
    let entry = LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 1,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )

    try repo.save(entry)
    let fetched = try repo.fetch(id: entry.id)

    #expect(fetched?.id == entry.id)
    #expect(fetched?.curriculumID == entry.curriculumID)
  }

  @Test func inMemoryUpdatesEntry() throws {
    let repo = InMemoryJournalRepository()
    var entry = LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 1,
      initiatedBy: .self_initiated
    )

    try repo.save(entry)

    entry.syncStatus = .synced
    entry.serverId = 456
    try repo.update(entry)

    let fetched = try repo.fetch(id: entry.id)
    #expect(fetched?.syncStatus == .synced)
    #expect(fetched?.serverId == 456)
  }

  @Test func inMemoryDeletesEntry() throws {
    let repo = InMemoryJournalRepository()
    let entry = LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 1,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )

    try repo.save(entry)
    try repo.delete(id: entry.id)

    let fetched = try repo.fetch(id: entry.id)
    #expect(fetched == nil)
  }

  @Test func inMemoryFetchAllReturnsNewestFirst() throws {
    let repo = InMemoryJournalRepository()
    let now = Date()

    let entry1 = LocalJournalEntry(
      createdAt: now.addingTimeInterval(-100),
      userID: 123,
      curriculumID: 1,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )
    let entry2 = LocalJournalEntry(
      createdAt: now,
      userID: 123,
      curriculumID: 2,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )

    try repo.save(entry1)
    try repo.save(entry2)

    let all = try repo.fetchAll()
    #expect(all.count == 2)
    #expect(all[0].id == entry2.id)
    #expect(all[1].id == entry1.id)
  }

  @Test func inMemoryFetchPendingSyncReturnsPendingAndFailed() throws {
    let repo = InMemoryJournalRepository()

    var pending = LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 1,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )
    pending.syncStatus = .pending

    var failed = LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 2,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )
    failed.syncStatus = .failed

    var synced = LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 3,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )
    synced.syncStatus = .synced

    try repo.save(pending)
    try repo.save(failed)
    try repo.save(synced)

    let pendingEntries = try repo.fetchPendingSync()
    #expect(pendingEntries.count == 2)
    #expect(pendingEntries.contains { $0.id == pending.id })
    #expect(pendingEntries.contains { $0.id == failed.id })
  }

  @Test func inMemoryCountReturnsCorrectNumber() throws {
    let repo = InMemoryJournalRepository()

    try repo.save(LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 1,
      initiatedBy: .self_initiated,
      entryType: .emotion
    ))
    try repo.save(LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 2,
      initiatedBy: .self_initiated,
      entryType: .emotion
    ))

    let count = try repo.count()
    #expect(count == 2)
  }

  @Test func inMemoryClearRemovesAllEntries() throws {
    let repo = InMemoryJournalRepository()

    try repo.save(LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 1,
      initiatedBy: .self_initiated,
      entryType: .emotion
    ))

    repo.clear()

    let count = try repo.count()
    #expect(count == 0)
  }

  // MARK: - SQLite Repository Tests

  @Test func sqliteOpensDespiteDuplicateSchemaVersionRows() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"
    defer { try? FileManager.default.removeItem(atPath: tempPath) }

    // A valid v4 database has exactly one schema_version row.
    let first = JournalDatabase(path: tempPath)
    try first.open()
    first.close()

    // Reproduce the historical corruption: a second schema_version row (an
    // older build's INSERT OR IGNORE could add one when reopening an older DB).
    Self.insertSchemaVersionRow(at: tempPath, version: 3)

    // Reopening must NOT throw. With two rows, `UPDATE schema_version SET
    // version = 4` violates the version PRIMARY KEY → open() throws → the app
    // falls back to in-memory storage (logging blocked, #451).
    let reopened = JournalDatabase(path: tempPath)
    #expect(throws: Never.self) { try reopened.open() }
    reopened.close()
  }

  /// Inserts an extra `schema_version` row via a raw connection, to simulate the
  /// historical duplicate-row corruption.
  private static func insertSchemaVersionRow(at path: String, version: Int) {
    var raw: OpaquePointer?
    #expect(sqlite3_open(path, &raw) == SQLITE_OK)
    defer { sqlite3_close(raw) }
    let sql = "INSERT INTO schema_version (version) VALUES (\(version));"
    #expect(sqlite3_exec(raw, sql, nil, nil, nil) == SQLITE_OK)
  }

  @Test("open() recovers a database that predates the entry_type column")
  func sqliteOpensWhenUpgradingDatabasePredatingEntryTypeColumn() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"
    defer {
      try? FileManager.default.removeItem(atPath: tempPath)
      try? FileManager.default.removeItem(atPath: JournalSafeCopy.path(for: tempPath))
    }

    // Simulate an on-device database carried across builds: a journal_entry
    // table that exists but predates the `entry_type` column (added in v3),
    // with the schema version pinned below 3 so the migration must add it.
    try Self.seedPreEntryTypeDatabase(at: tempPath)

    // Guard the test's own premise: a seeding regression that produced a
    // fresh/empty database would let open() pass vacuously (an empty DB opens
    // fine), silently disarming this regression test. Assert the pre-v3 shape.
    #expect(Self.journalEntryHasColumn("entry_type", at: tempPath) == false)

    // open() must NOT throw. The bug: createTables() ran *before* migrate() and
    // tried `CREATE INDEX idx_journal_entry_type ON journal_entry(entry_type)`
    // on the old table whose entry_type column didn't exist yet → "no such
    // column: entry_type" → open() throws → in-memory fallback (#451).
    let db = JournalDatabase(path: tempPath)
    #expect(throws: Never.self) { try db.open() }

    // The migration added the column and the dependent index now exists, so a
    // modern entry round-trips.
    #expect(try db.listIndexes().contains("idx_journal_entry_type"))
    let entry = LocalJournalEntry(
      createdAt: Date(),
      userID: 1,
      curriculumID: 1,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )
    #expect(throws: Never.self) { try db.insert(entry) }
    db.close()
  }

  /// Error thrown when the raw test seed can't establish its precondition, so a
  /// seeding regression fails the containing test loudly rather than silently
  /// producing a vacuous pass.
  private enum SeedError: Error { case open, exec(String) }

  /// Seeds a `journal_entry` table that predates the `entry_type` column (the
  /// pre-v3 shape) plus a `schema_version` row below 3, via a raw connection —
  /// reproducing a database upgraded across builds on a physical watch.
  /// Throws on any SQLite failure so the seed can't silently no-op.
  private static func seedPreEntryTypeDatabase(at path: String) throws {
    var raw: OpaquePointer?
    guard sqlite3_open(path, &raw) == SQLITE_OK else { throw SeedError.open }
    defer { sqlite3_close(raw) }
    let sql = """
      CREATE TABLE journal_entry (
        id TEXT PRIMARY KEY,
        server_id INTEGER,
        created_at REAL NOT NULL,
        user_id INTEGER NOT NULL,
        curriculum_id INTEGER,
        secondary_curriculum_id INTEGER,
        strategy_id INTEGER,
        initiated_by TEXT NOT NULL,
        sync_status TEXT NOT NULL DEFAULT 'pending',
        last_sync_attempt REAL,
        retry_count INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE schema_version (version INTEGER PRIMARY KEY);
      INSERT INTO schema_version (version) VALUES (2);
    """
    guard sqlite3_exec(raw, sql, nil, nil, nil) == SQLITE_OK else {
      throw SeedError.exec(String(cString: sqlite3_errmsg(raw)))
    }
  }

  /// Whether `journal_entry` has `column`, read via a raw connection and
  /// `PRAGMA table_info`. Lets a test positively assert its starting schema.
  private static func journalEntryHasColumn(_ column: String, at path: String) -> Bool {
    var raw: OpaquePointer?
    guard sqlite3_open(path, &raw) == SQLITE_OK else { return false }
    defer { sqlite3_close(raw) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(raw, "PRAGMA table_info(journal_entry)", -1, &statement, nil) == SQLITE_OK
    else { return false }
    defer { sqlite3_finalize(statement) }
    while sqlite3_step(statement) == SQLITE_ROW {
      if let name = sqlite3_column_text(statement, 1).map({ String(cString: $0) }), name == column {
        return true
      }
    }
    return false
  }

  @Test("fetchAll tolerates a row with an unrecognized sync_status (#472)")
  func fetchAll_tolerantOfInvalidSyncStatus() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"
    defer { try? FileManager.default.removeItem(atPath: tempPath) }

    let db = JournalDatabase(path: tempPath)
    try db.open()
    let entry = LocalJournalEntry(
      createdAt: Date(), userID: 1, curriculumID: 1,
      initiatedBy: .self_initiated, entryType: .emotion
    )
    try db.insert(entry)

    // Corrupt sync_status AFTER open so the v6 migration can't normalize it —
    // this exercises parseEntry's tolerance directly. An older build could have
    // written a value the current `SyncStatus` enum no longer recognizes.
    #expect(Self.execRaw(
      "UPDATE journal_entry SET sync_status = 'syncing' WHERE id = '\(entry.id.uuidString)'",
      at: tempPath
    ))

    // fetchAll must NOT throw; the stray value reads as pending. Previously one
    // such row broke every full-table read (history, analytics, sync).
    let all = try db.fetchAll()
    #expect(all.count == 1)
    #expect(all.first?.syncStatus == .pending)
    db.close()
  }

  @Test("open() normalizes an out-of-range sync_status to pending on disk (#472 v6)")
  func open_v6NormalizesInvalidSyncStatus() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"
    defer { try? FileManager.default.removeItem(atPath: tempPath) }

    let first = JournalDatabase(path: tempPath)
    try first.open()
    let entry = LocalJournalEntry(
      createdAt: Date(), userID: 1, curriculumID: 1,
      initiatedBy: .self_initiated, entryType: .emotion
    )
    try first.insert(entry)
    first.close()

    // Corrupt the row and roll the stored schema version below 6 so v6 runs.
    #expect(Self.execRaw(
      "UPDATE journal_entry SET sync_status = 'syncing' WHERE id = '\(entry.id.uuidString)'",
      at: tempPath
    ))
    #expect(Self.execRaw("UPDATE schema_version SET version = 5", at: tempPath))

    let reopened = JournalDatabase(path: tempPath)
    #expect(throws: Never.self) { try reopened.open() }
    reopened.close()

    #expect(Self.rawSyncStatus(forID: entry.id, at: tempPath) == "pending")
  }

  /// Runs raw SQL via a separate connection (test seeding / corruption).
  @discardableResult
  private static func execRaw(_ sql: String, at path: String) -> Bool {
    var raw: OpaquePointer?
    guard sqlite3_open(path, &raw) == SQLITE_OK else { return false }
    defer { sqlite3_close(raw) }
    return sqlite3_exec(raw, sql, nil, nil, nil) == SQLITE_OK
  }

  /// Reads one entry's `sync_status` via a raw connection.
  private static func rawSyncStatus(forID id: UUID, at path: String) -> String? {
    var raw: OpaquePointer?
    guard sqlite3_open(path, &raw) == SQLITE_OK else { return nil }
    defer { sqlite3_close(raw) }
    var statement: OpaquePointer?
    let sql = "SELECT sync_status FROM journal_entry WHERE id = '\(id.uuidString)'"
    guard sqlite3_prepare_v2(raw, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    return sqlite3_column_text(statement, 0).map { String(cString: $0) }
  }

  @Test func journalDatabaseError_localizedDescription_surfacesReason() {
    // The journal-open failure log and the on-device Storage Error alert (#462)
    // both rely on `localizedDescription` carrying the real SQLite reason +
    // failing step.
    let error = JournalDatabaseError.failedToOpenDatabase("unable to open database file")
    #expect(error.localizedDescription.contains("unable to open database file"))
    #expect(error.localizedDescription.contains("open failed"))
  }

  @Test func sqliteSavesAndFetchesEntry() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"
    let db = JournalDatabase(path: tempPath)
    let repo = JournalRepository(database: db)

    let entry = LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 1,
      secondaryCurriculumID: 2,
      strategyID: 3,
      initiatedBy: .scheduled
    )

    try repo.save(entry)
    let fetched = try repo.fetch(id: entry.id)

    #expect(fetched?.id == entry.id)
    #expect(fetched?.userID == entry.userID)
    #expect(fetched?.curriculumID == entry.curriculumID)
    #expect(fetched?.secondaryCurriculumID == entry.secondaryCurriculumID)
    #expect(fetched?.strategyID == entry.strategyID)
    #expect(fetched?.initiatedBy == entry.initiatedBy)
    #expect(fetched?.syncStatus == .pending)

    // Cleanup
    do {
      try FileManager.default.removeItem(atPath: tempPath)
    } catch {
      print("⚠️ Test cleanup failed to remove temp database at \(tempPath): \(error)")
    }
  }

  @Test func sqliteUpdatesEntry() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"
    let db = JournalDatabase(path: tempPath)
    let repo = JournalRepository(database: db)

    var entry = LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 1,
      initiatedBy: .self_initiated
    )

    try repo.save(entry)

    entry.syncStatus = .synced
    entry.serverId = 456
    try repo.update(entry)

    let fetched = try repo.fetch(id: entry.id)
    #expect(fetched?.syncStatus == .synced)
    #expect(fetched?.serverId == 456)

    // Cleanup
    do {
      try FileManager.default.removeItem(atPath: tempPath)
    } catch {
      print("⚠️ Test cleanup failed to remove temp database at \(tempPath): \(error)")
    }
  }

  @Test func sqliteDeletesEntry() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"
    let db = JournalDatabase(path: tempPath)
    let repo = JournalRepository(database: db)

    let entry = LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 1,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )

    try repo.save(entry)
    try repo.delete(id: entry.id)

    let fetched = try repo.fetch(id: entry.id)
    #expect(fetched == nil)

    // Cleanup
    do {
      try FileManager.default.removeItem(atPath: tempPath)
    } catch {
      print("⚠️ Test cleanup failed to remove temp database at \(tempPath): \(error)")
    }
  }

  @Test func sqliteFetchAllReturnsNewestFirst() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"
    let db = JournalDatabase(path: tempPath)
    let repo = JournalRepository(database: db)
    let now = Date()

    let entry1 = LocalJournalEntry(
      createdAt: now.addingTimeInterval(-100),
      userID: 123,
      curriculumID: 1,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )
    let entry2 = LocalJournalEntry(
      createdAt: now,
      userID: 123,
      curriculumID: 2,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )

    try repo.save(entry1)
    try repo.save(entry2)

    let all = try repo.fetchAll()
    #expect(all.count == 2)
    #expect(all[0].id == entry2.id)
    #expect(all[1].id == entry1.id)

    // Cleanup
    do {
      try FileManager.default.removeItem(atPath: tempPath)
    } catch {
      print("⚠️ Test cleanup failed to remove temp database at \(tempPath): \(error)")
    }
  }

  @Test func sqliteFetchPendingSyncReturnsPendingAndFailed() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"
    let db = JournalDatabase(path: tempPath)
    let repo = JournalRepository(database: db)

    var pending = LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 1,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )
    pending.syncStatus = .pending

    var failed = LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 2,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )
    failed.syncStatus = .failed

    var synced = LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 3,
      initiatedBy: .self_initiated,
      entryType: .emotion
    )
    synced.syncStatus = .synced

    try repo.save(pending)
    try repo.save(failed)
    try repo.save(synced)

    try repo.update(failed)
    try repo.update(synced)

    let pendingEntries = try repo.fetchPendingSync()
    #expect(pendingEntries.count == 2)
    #expect(pendingEntries.contains { $0.id == pending.id })
    #expect(pendingEntries.contains { $0.id == failed.id })

    // Cleanup
    do {
      try FileManager.default.removeItem(atPath: tempPath)
    } catch {
      print("⚠️ Test cleanup failed to remove temp database at \(tempPath): \(error)")
    }
  }

  @Test func sqliteCountReturnsCorrectNumber() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"
    let db = JournalDatabase(path: tempPath)
    let repo = JournalRepository(database: db)

    try repo.save(LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 1,
      initiatedBy: .self_initiated,
      entryType: .emotion
    ))
    try repo.save(LocalJournalEntry(
      createdAt: Date(),
      userID: 123,
      curriculumID: 2,
      initiatedBy: .self_initiated,
      entryType: .emotion
    ))

    let count = try repo.count()
    #expect(count == 2)

    // Cleanup
    do {
      try FileManager.default.removeItem(atPath: tempPath)
    } catch {
      print("⚠️ Test cleanup failed to remove temp database at \(tempPath): \(error)")
    }
  }

  // MARK: - Date-Range Fetch Tests (Issue #259)

  @Test func inMemoryFetchByDateRangeFiltersOutsideWindow() throws {
    let repo = InMemoryJournalRepository()
    let now = Date()

    let inside = LocalJournalEntry(
      createdAt: now.addingTimeInterval(-3600),
      userID: 1,
      curriculumID: 10,
      initiatedBy: .self_initiated
    )
    let onStart = LocalJournalEntry(
      createdAt: now.addingTimeInterval(-7200),
      userID: 1,
      curriculumID: 20,
      initiatedBy: .self_initiated
    )
    let onEnd = LocalJournalEntry(
      createdAt: now,
      userID: 1,
      curriculumID: 30,
      initiatedBy: .self_initiated
    )
    let tooOld = LocalJournalEntry(
      createdAt: now.addingTimeInterval(-10000),
      userID: 1,
      curriculumID: 40,
      initiatedBy: .self_initiated
    )
    let tooNew = LocalJournalEntry(
      createdAt: now.addingTimeInterval(60),
      userID: 1,
      curriculumID: 50,
      initiatedBy: .self_initiated
    )

    try repo.save(inside)
    try repo.save(onStart)
    try repo.save(onEnd)
    try repo.save(tooOld)
    try repo.save(tooNew)

    let windowStart = now.addingTimeInterval(-7200)
    let windowEnd = now
    let result = try repo.fetchByDateRange(from: windowStart, to: windowEnd)

    #expect(result.count == 3)
    #expect(result.contains { $0.id == inside.id })
    #expect(result.contains { $0.id == onStart.id })
    #expect(result.contains { $0.id == onEnd.id })
    #expect(!result.contains { $0.id == tooOld.id })
    #expect(!result.contains { $0.id == tooNew.id })
  }

  @Test func inMemoryFetchByDateRangeOrdersNewestFirst() throws {
    let repo = InMemoryJournalRepository()
    let base = Date()

    let oldest = LocalJournalEntry(
      createdAt: base.addingTimeInterval(-300),
      userID: 1,
      curriculumID: 1,
      initiatedBy: .self_initiated
    )
    let middle = LocalJournalEntry(
      createdAt: base.addingTimeInterval(-150),
      userID: 1,
      curriculumID: 2,
      initiatedBy: .self_initiated
    )
    let newest = LocalJournalEntry(
      createdAt: base,
      userID: 1,
      curriculumID: 3,
      initiatedBy: .self_initiated
    )

    try repo.save(middle)
    try repo.save(oldest)
    try repo.save(newest)

    let result = try repo.fetchByDateRange(
      from: base.addingTimeInterval(-3600),
      to: base.addingTimeInterval(3600)
    )

    #expect(result.count == 3)
    #expect(result[0].id == newest.id)
    #expect(result[1].id == middle.id)
    #expect(result[2].id == oldest.id)
  }

  @Test func sqliteFetchByDateRangeReturnsOnlyEntriesInRange() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"
    let db = JournalDatabase(path: tempPath)
    let repo = JournalRepository(database: db)
    let now = Date()

    let inWindow = LocalJournalEntry(
      createdAt: now.addingTimeInterval(-3600),
      userID: 1,
      curriculumID: 10,
      initiatedBy: .self_initiated
    )
    let outOfWindow = LocalJournalEntry(
      createdAt: now.addingTimeInterval(-86400),
      userID: 1,
      curriculumID: 20,
      initiatedBy: .self_initiated
    )

    try repo.save(inWindow)
    try repo.save(outOfWindow)

    let windowStart = now.addingTimeInterval(-7200)
    let windowEnd = now
    let result = try repo.fetchByDateRange(from: windowStart, to: windowEnd)

    #expect(result.count == 1)
    #expect(result[0].id == inWindow.id)

    do {
      try FileManager.default.removeItem(atPath: tempPath)
    } catch {
      print("⚠️ Test cleanup failed to remove temp database at \(tempPath): \(error)")
    }
  }

  @Test func sqliteFetchByDateRangeSupportsInclusiveBoundaries() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"
    let db = JournalDatabase(path: tempPath)
    let repo = JournalRepository(database: db)
    let windowStart = Date(timeIntervalSince1970: 1_700_000_000)
    let windowEnd = windowStart.addingTimeInterval(3600)

    let startEntry = LocalJournalEntry(
      createdAt: windowStart,
      userID: 1,
      curriculumID: 1,
      initiatedBy: .self_initiated
    )
    let endEntry = LocalJournalEntry(
      createdAt: windowEnd,
      userID: 1,
      curriculumID: 2,
      initiatedBy: .self_initiated
    )

    try repo.save(startEntry)
    try repo.save(endEntry)

    let result = try repo.fetchByDateRange(from: windowStart, to: windowEnd)
    #expect(result.count == 2)

    do {
      try FileManager.default.removeItem(atPath: tempPath)
    } catch {
      print("⚠️ Test cleanup failed to remove temp database at \(tempPath): \(error)")
    }
  }

  // MARK: - Index + Migration Tests (Issue #259)

  @Test func sqliteSchemaVersionIsAtLeastFour() {
    #expect(JournalDatabase.schemaVersion >= 4)
  }

  @Test func sqliteCreatesStrategyAndCompositeIndexes() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"
    let db = JournalDatabase(path: tempPath)
    try db.open()

    let indexes = try db.listIndexes()

    #expect(indexes.contains("idx_journal_strategy"))
    #expect(indexes.contains("idx_journal_created_curriculum"))

    db.close()
    do {
      try FileManager.default.removeItem(atPath: tempPath)
    } catch {
      print("⚠️ Test cleanup failed to remove temp database at \(tempPath): \(error)")
    }
  }

  /// Simulates opening a v3 database (no analytics indexes) and verifies that
  /// `migrateToV4` backfills the new indexes and preserves existing data.
  @Test func sqliteMigratesV3DatabaseToV4PreservingData() throws {
    let tempPath = NSTemporaryDirectory() + UUID().uuidString + ".db"

    // Seed: open once to create the schema, insert an entry, then drop the
    // v4 indexes and rewind schema_version to 3 to mimic an upgrade.
    let seedDB = JournalDatabase(path: tempPath)
    try seedDB.open()
    let seedEntry = LocalJournalEntry(
      createdAt: Date(timeIntervalSince1970: 1_700_000_000),
      userID: 7,
      curriculumID: 42,
      initiatedBy: .self_initiated
    )
    try seedDB.insert(seedEntry)
    try seedDB.execRaw("DROP INDEX IF EXISTS idx_journal_strategy")
    try seedDB.execRaw("DROP INDEX IF EXISTS idx_journal_created_curriculum")
    try seedDB.execRaw("UPDATE schema_version SET version = 3")
    seedDB.close()

    // Reopen: this should run migrateToV4 and add the missing indexes.
    let upgradedDB = JournalDatabase(path: tempPath)
    try upgradedDB.open()

    let indexes = try upgradedDB.listIndexes()
    #expect(indexes.contains("idx_journal_strategy"))
    #expect(indexes.contains("idx_journal_created_curriculum"))

    // Existing data survives the migration.
    let repo = JournalRepository(database: upgradedDB)
    let fetched = try repo.fetch(id: seedEntry.id)
    #expect(fetched?.id == seedEntry.id)
    #expect(fetched?.curriculumID == 42)

    upgradedDB.close()
    do {
      try FileManager.default.removeItem(atPath: tempPath)
    } catch {
      print("⚠️ Test cleanup failed to remove temp database at \(tempPath): \(error)")
    }
  }
}
