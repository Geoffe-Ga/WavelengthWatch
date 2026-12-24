import Foundation
import Testing
@testable import WavelengthWatch_Watch_App

/// The user's own strategies in the on-disk journal database.
struct CustomStrategyRepositoryTests {
  /// Runs `body` with the path of a database that is removed afterwards.
  private func withDatabasePath(_ body: (String) throws -> Void) throws {
    let path = NSTemporaryDirectory() + "custom-strategies-\(UUID().uuidString).sqlite"
    defer { try? FileManager.default.removeItem(atPath: path) }
    try body(path)
  }

  private func strategy(id: Int, name: String, createdAt: TimeInterval = 1000) -> CustomStrategy {
    CustomStrategy(
      id: id,
      uuid: UUID(),
      name: name,
      color: "Blue",
      phaseID: 3,
      createdAt: Date(timeIntervalSince1970: createdAt)
    )
  }

  @Test("strategies survive a relaunch, oldest first")
  func roundTripsAcrossReopen() throws {
    try withDatabasePath { path in
      let first = strategy(id: -1, name: "Café with \"Dana\"", createdAt: 1000)
      let second = strategy(id: 41, name: "I Belong Here Ritual", createdAt: 2000)
      let before = JournalRepository(database: JournalDatabase(path: path))
      try before.saveCustomStrategy(second)
      try before.saveCustomStrategy(first)
      before.close()

      let after = JournalRepository(database: JournalDatabase(path: path))
      #expect(try after.fetchCustomStrategies() == [first, second])
    }
  }

  @Test("saving the same id again replaces the row")
  func saveReplaces() throws {
    try withDatabasePath { path in
      let repository = JournalRepository(database: JournalDatabase(path: path))
      var edited = strategy(id: -1, name: "Knitting")
      try repository.saveCustomStrategy(edited)
      edited.name = "Crochet"
      edited.phaseID = 5
      try repository.saveCustomStrategy(edited)

      #expect(try repository.fetchCustomStrategies() == [edited])
    }
  }

  @Test("removing archives a strategy an entry used, and deletes any other")
  func removeKeepsWhatEntriesNeed() throws {
    try withDatabasePath { path in
      let repository = JournalRepository(database: JournalDatabase(path: path))
      var used = strategy(id: -1, name: "Knitting")
      try repository.saveCustomStrategy(used)
      try repository.saveCustomStrategy(strategy(id: -2, name: "Unused"))
      try repository.save(LocalJournalEntry(
        createdAt: Date(), userID: 1, curriculumID: 1, strategyID: -1
      ))

      try repository.removeCustomStrategy(id: -1)
      try repository.removeCustomStrategy(id: -2)

      used.isArchived = true
      #expect(try repository.fetchCustomStrategies() == [used])
      #expect(try repository.fetchAll().first?.strategyID == -1)
    }
  }

  @Test("opening a v6 journal adds the table and keeps its entries")
  func upgradesOlderDatabase() throws {
    try withDatabasePath { path in
      let old = JournalDatabase(path: path)
      try old.open()
      try old.insert(LocalJournalEntry(
        createdAt: Date(), userID: 1, curriculumID: 1, strategyID: 41
      ))
      try old.execRaw("DROP TABLE custom_strategy; UPDATE schema_version SET version = 6")
      old.close()

      let upgraded = JournalRepository(database: JournalDatabase(path: path))
      try upgraded.saveCustomStrategy(strategy(id: -1, name: "Knitting"))

      #expect(try upgraded.fetchCustomStrategies().count == 1)
      #expect(try upgraded.fetchAll().map(\.strategyID) == [41])
    }
  }

  @Test("a damaged row is still listed, so its id isn't handed out again")
  func keepsDamagedRow() throws {
    try withDatabasePath { path in
      let database = JournalDatabase(path: path)
      try database.open()
      try database.saveCustomStrategy(strategy(id: -1, name: "Knitting"))
      try database.execRaw("INSERT INTO custom_strategy VALUES (-2, 'not a uuid', 'X', 'Blue', 1, 0, 0)")

      #expect(try Set(database.fetchCustomStrategies().map(\.id)) == [-1, -2])
    }
  }
}
