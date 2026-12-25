import Foundation
import OSLog

/// The user's own strategies, loaded once and kept in step with storage.
///
/// Holds the rules for adding, editing and deleting them. `ContentViewModel`
/// owns the store and folds its contents into the catalog, so screens go
/// through the view model rather than using this directly.
final class CustomStrategyStore {
  static let maxNameLength = 60

  private static let logger = Logger(
    subsystem: "com.wavelengthwatch.watch",
    category: "CustomStrategyStore"
  )

  /// Whether this install still has to take over retired built-in strategies.
  private enum AdoptionState: String {
    case pending
    case done
  }

  private(set) var strategies: [CustomStrategy] = []

  /// Called after the person added, changed or removed one.
  var didChange: (() -> Void)?

  private let repository: CustomStrategyRepositoryProtocol
  private let userDefaults: UserDefaults
  private let dateProvider: () -> Date
  /// False when storage couldn't be read or won't survive the session. Adoption
  /// happens only once, so it waits for storage that keeps the result.
  private var canAdopt: Bool

  init(
    repository: CustomStrategyRepositoryProtocol = InMemoryJournalRepository(),
    userDefaults: UserDefaults = .standard,
    storageIsEphemeral: Bool = false,
    dateProvider: @escaping () -> Date = Date.init
  ) {
    self.repository = repository
    self.userDefaults = userDefaults
    self.dateProvider = dateProvider
    self.canAdopt = !storageIsEphemeral
    do {
      self.strategies = try repository.fetchCustomStrategies()
    } catch {
      self.canAdopt = false
      Self.logger.error("Loading custom strategies failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// Reads them again after sync changed them.
  func reload() {
    do {
      strategies = try repository.fetchCustomStrategies()
    } catch {
      Self.logger.error("Loading custom strategies failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// The strategies to offer, without the ones the user deleted.
  var active: [CustomStrategy] {
    strategies.filter { !$0.isArchived }
  }

  /// Checks and saves a new or edited strategy.
  ///
  /// Renaming one the user typed in also renames it on past entries. Renaming
  /// one that used to be built in makes a new strategy instead: its id still
  /// means the original to the backend, and to the entries that used it.
  ///
  /// - Parameter builtInNames: Names the phase already offers, so the user
  ///   doesn't end up with two rows that read the same.
  func save(_ draft: CustomStrategyDraft, builtInNames: [String]) throws {
    let name = draft.name
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
    guard !name.isEmpty else { throw CustomStrategyError.emptyName }
    guard name.count <= Self.maxNameLength else {
      throw CustomStrategyError.nameTooLong(limit: Self.maxNameLength)
    }

    func isSame(_ other: String) -> Bool {
      other.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }
    let inPhase = active.filter { $0.phaseID == draft.phaseID && isSame($0.name) }
    // Two watches may each have added it. Either one can still be changed.
    let isTaken = !inPhase.contains { $0.id == draft.id } && !inPhase.isEmpty || builtInNames.contains(where: isSame)
    guard !isTaken else { throw CustomStrategyError.alreadyInPhase }

    // Archiving holds on every device, so if another one archived it during
    // the edit, what was typed becomes a new one.
    let edited = strategies.first { $0.id == draft.id && !$0.isArchived }
    let replaced = edited.flatMap { !$0.isUserCreated && $0.name != name ? $0 : nil }
    let existing = replaced == nil ? edited : nil
    try persist(CustomStrategy(
      id: existing?.id ?? nextID(),
      uuid: existing?.uuid ?? UUID(),
      name: name,
      color: draft.color,
      phaseID: draft.phaseID,
      createdAt: existing?.createdAt ?? dateProvider()
    ))
    if let replaced {
      try remove(id: replaced.id)
    } else {
      didChange?()
    }
  }

  /// Takes the strategy out of every list. Journal entries that used it keep
  /// showing its name.
  func remove(id: Int) throws {
    do {
      try repository.removeCustomStrategy(id: id)
      strategies = try repository.fetchCustomStrategies()
    } catch {
      Self.logger.error("Removing a custom strategy failed: \(error.localizedDescription, privacy: .public)")
      throw CustomStrategyError.storageUnavailable
    }
    didChange?()
  }

  // MARK: - Retired built-in strategies

  /// Decides, once per install, whether retired strategies should be adopted.
  ///
  /// Someone who already used the app had those strategies, so they keep them
  /// as their own. A new install never saw them and starts with the defaults.
  func prepareAdoption(isExistingInstall: @autoclosure () -> Bool) {
    // Recorded even when storage failed to open: by the next launch a new
    // install has a saved catalog too, and would pass for an existing one.
    guard adoptionState == nil else { return }
    adoptionState = isExistingInstall() ? .pending : .done
  }

  /// Turns strategies that left the default set into the user's own.
  func adoptRetired(_ retired: [CatalogRetiredStrategyModel]) {
    guard canAdopt, adoptionState == .pending, !retired.isEmpty else { return }
    let known = Set(strategies.map(\.id))
    do {
      for strategy in retired where !known.contains(strategy.id) {
        try persist(CustomStrategy(
          id: strategy.id,
          uuid: UUID(),
          name: strategy.strategy,
          color: strategy.color,
          phaseID: strategy.phaseID,
          createdAt: dateProvider()
        ))
      }
      adoptionState = .done
    } catch {
      // Stays pending, so the next catalog load picks up where this stopped.
      Self.logger.error("Adopting retired strategies failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  private var adoptionState: AdoptionState? {
    get {
      userDefaults.string(forKey: AppStorageKeys.retiredStrategyAdoption)
        .flatMap(AdoptionState.init)
    }
    set {
      userDefaults.set(newValue?.rawValue, forKey: AppStorageKeys.retiredStrategyAdoption)
    }
  }

  // MARK: - Helpers

  private func persist(_ strategy: CustomStrategy) throws {
    do {
      try repository.saveCustomStrategy(strategy)
    } catch {
      Self.logger.error("Saving a custom strategy failed: \(error.localizedDescription, privacy: .public)")
      throw CustomStrategyError.storageUnavailable
    }
    if let index = strategies.firstIndex(where: { $0.id == strategy.id }) {
      strategies[index] = strategy
    } else {
      strategies.append(strategy)
    }
  }

  /// Counts down from -1. Archived strategies still hold their ids.
  private func nextID() -> Int {
    min(strategies.map(\.id).min() ?? 0, 0) - 1
  }
}
