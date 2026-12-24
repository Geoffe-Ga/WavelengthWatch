import Foundation
import Testing
@testable import WavelengthWatch_Watch_App

/// The rules for adding, editing, deleting and adopting the user's own
/// strategies.
struct CustomStrategyStoreTests {
  private struct StorageFailure: Error {}

  /// A repository whose writes can be made to fail.
  private final class FlakyRepository: CustomStrategyRepositoryProtocol {
    let wrapped = InMemoryJournalRepository()
    var failsToSave = false
    var failsToFetch = false

    func fetchCustomStrategies() throws -> [CustomStrategy] {
      if failsToFetch { throw StorageFailure() }
      return try wrapped.fetchCustomStrategies()
    }

    func saveCustomStrategy(_ strategy: CustomStrategy) throws {
      if failsToSave { throw StorageFailure() }
      try wrapped.saveCustomStrategy(strategy)
    }

    func removeCustomStrategy(id: Int) throws {
      try wrapped.removeCustomStrategy(id: id)
    }
  }

  private let ritual = CatalogRetiredStrategyModel(
    id: 41, strategy: "I Belong Here Ritual", color: "Blue", phaseID: 3
  )

  /// Defaults of their own per call, so tests can't see each other's flags.
  private func freshDefaults() throws -> UserDefaults {
    try #require(UserDefaults(suiteName: "CustomStrategyStoreTests.\(UUID().uuidString)"))
  }

  private func draft(
    _ name: String,
    id: Int? = nil,
    phaseID: Int = 1
  ) -> CustomStrategyDraft {
    CustomStrategyDraft(id: id, name: name, color: "Blue", phaseID: phaseID)
  }

  // MARK: - Adding

  @Test("a new strategy is tidied, saved and offered")
  func save_addsStrategy() throws {
    let repository = InMemoryJournalRepository()
    let store = try CustomStrategyStore(repository: repository, userDefaults: freshDefaults())

    try store.save(draft("  Walking \n the   dog "), builtInNames: [])

    #expect(store.active.map(\.name) == ["Walking the dog"])
    #expect(try repository.fetchCustomStrategies() == store.strategies)
  }

  @Test("ids count down from -1, so they never meet a catalog id")
  func save_assignsNegativeIDs() throws {
    let store = try CustomStrategyStore(userDefaults: freshDefaults())

    try store.save(draft("One"), builtInNames: [])
    try store.save(draft("Two"), builtInNames: [])

    #expect(store.strategies.map(\.id) == [-1, -2])
    #expect(Set(store.strategies.map(\.uuid)).count == 2)
  }

  @Test("a blank name is refused")
  func save_refusesBlankName() throws {
    let store = try CustomStrategyStore(userDefaults: freshDefaults())

    #expect(throws: CustomStrategyError.emptyName) {
      try store.save(draft(" \n "), builtInNames: [])
    }
    #expect(store.strategies.isEmpty)
  }

  @Test("the name limit is inclusive")
  func save_enforcesNameLimit() throws {
    let store = try CustomStrategyStore(userDefaults: freshDefaults())
    let limit = CustomStrategyStore.maxNameLength

    try store.save(draft(String(repeating: "a", count: limit)), builtInNames: [])
    #expect(throws: CustomStrategyError.nameTooLong(limit: limit)) {
      try store.save(draft(String(repeating: "b", count: limit + 1)), builtInNames: [])
    }
    #expect(store.active.count == 1)
  }

  @Test("a phase can't hold the same name twice, whatever its case")
  func save_refusesDuplicateInPhase() throws {
    let store = try CustomStrategyStore(userDefaults: freshDefaults())
    try store.save(draft("Knitting"), builtInNames: [])

    #expect(throws: CustomStrategyError.alreadyInPhase) {
      try store.save(draft("knitting"), builtInNames: [])
    }
    #expect(throws: CustomStrategyError.alreadyInPhase) {
      try store.save(draft("Cold shower"), builtInNames: ["Cold Shower"])
    }
    // Another phase is a different list.
    try store.save(draft("Knitting", phaseID: 2), builtInNames: [])
    #expect(store.active.count == 2)
  }

  @Test("a storage failure is reported and nothing is offered")
  func save_reportsStorageFailure() throws {
    let repository = FlakyRepository()
    let store = try CustomStrategyStore(repository: repository, userDefaults: freshDefaults())
    repository.failsToSave = true

    #expect(throws: CustomStrategyError.storageUnavailable) {
      try store.save(draft("Knitting"), builtInNames: [])
    }
    #expect(store.strategies.isEmpty)
  }

  // MARK: - Editing

  @Test("editing keeps the strategy's identity")
  func save_editsInPlace() throws {
    let store = try CustomStrategyStore(userDefaults: freshDefaults())
    try store.save(draft("Knitting"), builtInNames: [])
    let original = try #require(store.active.first)

    try store.save(draft("KNITTING", id: original.id, phaseID: 4), builtInNames: [])

    let edited = try #require(store.active.first)
    #expect(store.active.count == 1)
    #expect(edited.name == "KNITTING")
    #expect(edited.phaseID == 4)
    #expect(edited.id == original.id)
    #expect(edited.uuid == original.uuid)
    #expect(edited.createdAt == original.createdAt)
  }

  @Test("renaming a formerly built-in strategy leaves its past entries alone")
  func save_renamesAdoptedAsNew() throws {
    let repository = InMemoryJournalRepository()
    let store = try CustomStrategyStore(repository: repository, userDefaults: freshDefaults())
    store.prepareAdoption(isExistingInstall: true)
    store.adoptRetired([ritual])
    try repository.save(LocalJournalEntry(
      createdAt: Date(), userID: 1, curriculumID: 1, strategyID: 41
    ))

    // The same name under another phase is still the same strategy.
    try store.save(draft(ritual.strategy, id: 41, phaseID: 5), builtInNames: [])
    #expect(store.active.map(\.id) == [41])

    try store.save(draft("Call my sister", id: 41, phaseID: 5), builtInNames: [])

    #expect(store.active.map(\.id) == [-1])
    #expect(store.active.map(\.name) == ["Call my sister"])
    #expect(store.strategies.first { $0.id == 41 }?.name == ritual.strategy)
  }

  // MARK: - Deleting

  @Test("a deleted strategy that an entry used is kept out of sight")
  func remove_archivesUsedStrategy() throws {
    let repository = InMemoryJournalRepository()
    let store = try CustomStrategyStore(repository: repository, userDefaults: freshDefaults())
    try store.save(draft("Knitting"), builtInNames: [])
    try repository.save(LocalJournalEntry(
      createdAt: Date(), userID: 1, curriculumID: 1, strategyID: -1
    ))

    try store.remove(id: -1)

    #expect(store.active.isEmpty)
    #expect(store.strategies.map(\.name) == ["Knitting"])
    // Its id stays taken, or a new strategy would claim the old entry.
    try store.save(draft("Knitting"), builtInNames: [])
    #expect(store.active.map(\.id) == [-2])
  }

  @Test("a deleted strategy that nothing used is gone")
  func remove_deletesUnusedStrategy() throws {
    let repository = InMemoryJournalRepository()
    let store = try CustomStrategyStore(repository: repository, userDefaults: freshDefaults())
    try store.save(draft("Knitting"), builtInNames: [])

    try store.remove(id: -1)

    #expect(store.strategies.isEmpty)
    #expect(try repository.fetchCustomStrategies().isEmpty)
  }

  // MARK: - Strategies that left the default set

  @Test("an existing install keeps retired strategies, under their old ids")
  func adopt_existingInstall() throws {
    let store = try CustomStrategyStore(userDefaults: freshDefaults())
    store.prepareAdoption(isExistingInstall: true)

    store.adoptRetired([ritual])

    let adopted = try #require(store.active.first)
    #expect(adopted.id == 41)
    #expect(adopted.name == "I Belong Here Ritual")
    #expect(adopted.color == "Blue")
    #expect(adopted.phaseID == 3)
  }

  @Test("a new install starts with the defaults only")
  func adopt_newInstall() throws {
    let defaults = try freshDefaults()
    let store = CustomStrategyStore(userDefaults: defaults)
    store.prepareAdoption(isExistingInstall: false)
    store.adoptRetired([ritual])
    // By the second launch a saved catalog exists; that must not count.
    store.prepareAdoption(isExistingInstall: true)
    store.adoptRetired([ritual])

    #expect(store.strategies.isEmpty)
  }

  @Test("a new install whose storage failed at first still counts as new")
  func adopt_newInstallWithBrokenFirstLaunch() throws {
    let defaults = try freshDefaults()
    let firstLaunch = CustomStrategyStore(userDefaults: defaults, storageIsEphemeral: true)
    firstLaunch.prepareAdoption(isExistingInstall: false)

    let nextLaunch = CustomStrategyStore(userDefaults: defaults)
    nextLaunch.prepareAdoption(isExistingInstall: true)
    nextLaunch.adoptRetired([ritual])

    #expect(nextLaunch.strategies.isEmpty)
  }

  @Test("adoption happens once, so a deleted strategy stays deleted")
  func adopt_onlyOnce() throws {
    let defaults = try freshDefaults()
    let repository = InMemoryJournalRepository()
    let store = CustomStrategyStore(repository: repository, userDefaults: defaults)
    store.prepareAdoption(isExistingInstall: true)
    store.adoptRetired([ritual])
    try store.remove(id: 41)

    let nextLaunch = CustomStrategyStore(repository: repository, userDefaults: defaults)
    nextLaunch.prepareAdoption(isExistingInstall: true)
    nextLaunch.adoptRetired([ritual])

    #expect(nextLaunch.strategies.isEmpty)
  }

  @Test("adoption waits for a catalog that lists retired strategies")
  func adopt_waitsForCatalog() throws {
    let store = try CustomStrategyStore(userDefaults: freshDefaults())
    store.prepareAdoption(isExistingInstall: true)

    store.adoptRetired([])
    #expect(store.strategies.isEmpty)

    store.adoptRetired([ritual])
    #expect(store.active.map(\.id) == [41])
  }

  @Test("adoption is retried after storage fails")
  func adopt_retriesAfterFailure() throws {
    let repository = FlakyRepository()
    let store = try CustomStrategyStore(repository: repository, userDefaults: freshDefaults())
    store.prepareAdoption(isExistingInstall: true)
    repository.failsToSave = true
    store.adoptRetired([ritual])
    #expect(store.strategies.isEmpty)

    repository.failsToSave = false
    store.adoptRetired([ritual])

    #expect(store.active.map(\.id) == [41])
  }

  @Test("adoption is left for a session whose storage lasts")
  func adopt_skipsEphemeralStorage() throws {
    let defaults = try freshDefaults()
    let ephemeral = CustomStrategyStore(userDefaults: defaults, storageIsEphemeral: true)
    ephemeral.prepareAdoption(isExistingInstall: true)
    ephemeral.adoptRetired([ritual])
    #expect(ephemeral.strategies.isEmpty)

    let unreadable = FlakyRepository()
    unreadable.failsToFetch = true
    let broken = CustomStrategyStore(repository: unreadable, userDefaults: defaults)
    broken.prepareAdoption(isExistingInstall: true)
    broken.adoptRetired([ritual])
    #expect(broken.strategies.isEmpty)

    let healthy = CustomStrategyStore(userDefaults: defaults)
    healthy.prepareAdoption(isExistingInstall: true)
    healthy.adoptRetired([ritual])
    #expect(healthy.active.map(\.id) == [41])
  }
}
