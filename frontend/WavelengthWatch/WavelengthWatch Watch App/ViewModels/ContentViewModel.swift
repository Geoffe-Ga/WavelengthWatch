import Foundation

final class ContentViewModel: ObservableObject {
  @Published var layers: [CatalogLayerModel] = []
  @Published var phaseOrder: [String] = []
  @Published var isLoading = false
  @Published var loadErrorMessage: String?
  @Published var journalFeedback: JournalFeedback?

  /// The catalog as fetched, before the user's own strategies are folded in.
  private var baseCatalog: CatalogResponseModel?

  /// The catalog currently applied, kept whole so consumers that need a full
  /// `CatalogResponseModel` (e.g. offline analytics) can use the in-memory copy
  /// instead of re-reading the on-disk cache, which may be empty if the backend
  /// fetch succeeded but the cache write didn't persist (#468).
  @Published private(set) var loadedCatalog: CatalogResponseModel?

  /// Index in the full (unfiltered) layers array. Derived from selectedLayerId.
  @Published var selectedLayerIndex: Int {
    didSet {
      // Auto-initialize selectedLayerId from selectedLayerIndex when set directly
      // Guard to prevent infinite loops
      if layers.count > 0, selectedLayerIndex >= 0, selectedLayerIndex < layers.count {
        let layerId = layers[selectedLayerIndex].id
        if selectedLayerId != layerId {
          selectedLayerId = layerId
        }
      }
    }
  }

  @Published var selectedPhaseIndex: Int
  @Published var currentInitiatedBy: InitiatedBy = .self_initiated
  @Published var layerFilterMode: LayerFilterMode = .all {
    didSet {
      handleFilterModeChange(from: oldValue, to: layerFilterMode)
    }
  }

  /// SOURCE OF TRUTH: Which layer is currently selected, tracked by layer ID.
  /// This remains stable across filter mode changes. selectedLayerIndex is derived from this.
  @Published var selectedLayerId: Int? {
    didSet {
      // Keep selectedLayerIndex in sync when selectedLayerId changes
      // Guard to prevent infinite loops
      if let layerId = selectedLayerId,
         let fullIndex = layerIdToIndex(layerId),
         selectedLayerIndex != fullIndex
      {
        selectedLayerIndex = fullIndex
      }
    }
  }

  let catalogRepository: CatalogRepositoryProtocol
  let journalRepository: JournalRepositoryProtocol
  private let journalClient: JournalClientProtocol
  private let customStrategyStore: CustomStrategyStore

  /// True when journal storage couldn't be opened on disk and the app fell
  /// back to in-memory storage — entries logged this session won't persist.
  /// Set once at construction by `ContentViewDependencies.makeJournalRepository`;
  /// the App layer surfaces this to the user as a "Storage Error" alert.
  let journalStorageIsEphemeral: Bool

  /// The on-disk-open failure reason when `journalStorageIsEphemeral` is true,
  /// else `nil`. Passed to the Storage Error alert so the cause is legible
  /// on-device (#457 RCA).
  let journalStorageFailureReason: String?

  /// Why the journal couldn't be prepared for sync, when it couldn't. Entries
  /// are safe and logging works as before; the menu says so.
  let journalUpgradeFailureReason: String?

  /// Returns layers filtered according to the current filter mode.
  ///
  /// The filtered layers change based on `layerFilterMode`:
  /// - `.all`: All layers (0-10) for normal browsing
  /// - `.emotionsOnly`: Only emotion layers (1-10), excluding strategies
  /// - `.strategiesOnly`: Only strategies layer (0)
  var filteredLayers: [CatalogLayerModel] {
    layerFilterMode.filter(layers)
  }

  struct JournalFeedback: Identifiable, Equatable {
    enum Kind: Equatable {
      case success
      case queued(String)
      case syncing(current: Int, total: Int)
      case syncSuccess(count: Int)
      case failure(String)
    }

    let id = UUID()
    let kind: Kind
  }

  nonisolated init(
    catalogRepository: CatalogRepositoryProtocol,
    journalRepository: JournalRepositoryProtocol,
    journalClient: JournalClientProtocol,
    customStrategyStore: CustomStrategyStore = CustomStrategyStore(),
    initialLayerIndex: Int = 0,
    initialPhaseIndex: Int = 0,
    journalStorageIsEphemeral: Bool = false,
    journalStorageFailureReason: String? = nil,
    journalUpgradeFailureReason: String? = nil
  ) {
    self.catalogRepository = catalogRepository
    self.journalRepository = journalRepository
    self.journalClient = journalClient
    self.customStrategyStore = customStrategyStore
    self.selectedLayerIndex = initialLayerIndex
    self.selectedPhaseIndex = initialPhaseIndex
    self.journalStorageIsEphemeral = journalStorageIsEphemeral
    self.journalStorageFailureReason = journalStorageFailureReason
    self.journalUpgradeFailureReason = journalUpgradeFailureReason
  }

  @MainActor
  func loadCatalog(forceRefresh: Bool = false) async {
    if isLoading {
      return
    }
    isLoading = true
    loadErrorMessage = nil

    if layers.isEmpty, let cached = catalogRepository.cachedCatalog() {
      applyCatalog(cached)
    }

    do {
      let catalog = try await catalogRepository.loadCatalog(forceRefresh: forceRefresh)
      applyCatalog(catalog)
    } catch {
      if layers.isEmpty {
        loadErrorMessage = "Unable to load the catalog right now."
      }
    }

    isLoading = false
  }

  @MainActor
  func retry() async {
    await loadCatalog(forceRefresh: true)
  }

  @MainActor
  func journal(
    curriculumID: Int?,
    secondaryCurriculumID: Int? = nil,
    strategyID: Int? = nil,
    initiatedBy: InitiatedBy? = nil
  ) async {
    do {
      try await journalThrowing(
        curriculumID: curriculumID,
        secondaryCurriculumID: secondaryCurriculumID,
        strategyID: strategyID,
        initiatedBy: initiatedBy
      )
      journalFeedback = JournalFeedback(kind: .success)
    } catch JournalError.queuedForRetry {
      journalFeedback = JournalFeedback(
        kind: .queued("Saved offline. Will sync automatically.")
      )
    } catch {
      journalFeedback = JournalFeedback(kind: .failure("We couldn't log your entry. Please try again."))
    }
  }

  /// Throwing variant of journal() for use by FlowCoordinator
  ///
  /// This variant throws errors instead of converting them to journalFeedback,
  /// allowing callers to handle errors explicitly (e.g., preserve state for retry).
  @MainActor
  func journalThrowing(
    curriculumID: Int?,
    secondaryCurriculumID: Int? = nil,
    strategyID: Int? = nil,
    initiatedBy: InitiatedBy? = nil
  ) async throws {
    let effectiveInitiatedBy = initiatedBy ?? currentInitiatedBy
    _ = try await journalClient.submit(
      curriculumID: curriculumID,
      secondaryCurriculumID: secondaryCurriculumID,
      strategyID: strategyID,
      initiatedBy: effectiveInitiatedBy
    )
    // Reset to self-initiated after successful submission
    currentInitiatedBy = .self_initiated
  }

  @MainActor
  func setInitiatedBy(_ value: InitiatedBy) {
    currentInitiatedBy = value
  }

  /// Updates `journalFeedback` in response to a sync status change.
  ///
  /// Translates the service-level `JournalSyncStatus` into a user-facing
  /// `JournalFeedback` value. Single-entry syncs are skipped because they
  /// complete faster than an alert can meaningfully render; calling code
  /// should supply `totalPending` (current queue depth) so the progress
  /// message maps to "current of total" counts rather than raw percentages.
  @MainActor
  func handleSyncStatusChange(_ status: JournalSyncStatus, totalPending: Int) {
    switch status {
    case let .syncing(progress):
      guard totalPending > 1 else { return }
      let current = min(totalPending, Int((progress * Double(totalPending)).rounded()) + 1)
      journalFeedback = JournalFeedback(kind: .syncing(current: current, total: totalPending))
    case let .success(count) where count > 0:
      journalFeedback = JournalFeedback(kind: .syncSuccess(count: count))
    case .idle, .success, .error:
      break
    }
  }

  // MARK: - The user's own strategies

  /// The user's own strategies, without the ones they deleted.
  var ownStrategies: [CustomStrategy] {
    customStrategyStore.active
  }

  /// Whether strategy figures must be worked out on the watch. The backend
  /// never hears of a strategy the user typed in, so its numbers would leave
  /// those out. It does know the ones that used to be built in.
  var needsLocalStrategyAnalytics: Bool {
    customStrategyStore.strategies.contains(where: \.isUserCreated)
  }

  func isOwnStrategy(id: Int) -> Bool {
    ownStrategies.contains { $0.id == id }
  }

  /// The self-care layer's phases, with their current strategies.
  var strategyPhases: [CatalogPhaseModel] {
    layers.first { $0.id == CatalogLayerModel.strategiesLayerID }?.phases ?? []
  }

  /// The stage colors a strategy can carry, in the order of the model.
  var strategyColors: [String] {
    layers
      .filter { $0.id != CatalogLayerModel.strategiesLayerID }
      .sorted { $0.id < $1.id }
      .map(\.color)
  }

  /// Saves a new or edited strategy and shows it straight away.
  ///
  /// - Throws: `CustomStrategyError`, worded for the user.
  @MainActor
  func saveOwnStrategy(_ draft: CustomStrategyDraft) throws {
    let builtInNames = strategyPhases
      .first { $0.id == draft.phaseID }?
      .strategies
      .filter { !isOwnStrategy(id: $0.id) }
      .map(\.strategy) ?? []
    try customStrategyStore.save(draft, builtInNames: builtInNames)
    showOwnStrategies()
  }

  /// Deletes a strategy from every list. Past entries keep its name.
  ///
  /// - Throws: `CustomStrategyError`, worded for the user.
  @MainActor
  func deleteOwnStrategy(id: Int) throws {
    try customStrategyStore.remove(id: id)
    showOwnStrategies()
  }

  /// Shows what sync changed.
  @MainActor
  func reloadOwnStrategies() {
    customStrategyStore.reload()
    showOwnStrategies()
  }

  /// Rebuilds the visible catalog from the fetched one and the user's own
  /// strategies.
  @MainActor
  private func showOwnStrategies() {
    guard let baseCatalog else { return }
    let catalog = baseCatalog.including(customStrategyStore.strategies)
    loadedCatalog = catalog
    layers = catalog.layers.reversed()
  }

  // MARK: - Layer lookup

  /// Converts a layer ID to its index in the full layers array.
  func layerIdToIndex(_ layerId: Int) -> Int? {
    layers.firstIndex { $0.id == layerId }
  }

  /// Converts a layer ID to its index in the filtered layers array.
  func layerIdToFilteredIndex(_ layerId: Int) -> Int? {
    filteredLayers.firstIndex { $0.id == layerId }
  }

  /// Converts a filtered index to the corresponding layer ID.
  func filteredIndexToLayerId(_ filteredIndex: Int) -> Int? {
    guard filteredIndex >= 0, filteredIndex < filteredLayers.count else { return nil }
    return filteredLayers[filteredIndex].id
  }

  /// Converts a full array index to the corresponding layer ID.
  func indexToLayerId(_ index: Int) -> Int? {
    guard index >= 0, index < layers.count else { return nil }
    return layers[index].id
  }

  @MainActor
  private func applyCatalog(_ catalog: CatalogResponseModel) {
    baseCatalog = catalog
    customStrategyStore.adoptRetired(catalog.retiredStrategies)
    showOwnStrategies()
    phaseOrder = catalog.phaseOrder

    if selectedLayerIndex >= layers.count {
      selectedLayerIndex = max(0, layers.count - 1)
    }
    if selectedPhaseIndex >= phaseOrder.count {
      selectedPhaseIndex = max(0, phaseOrder.count - 1)
    }

    // Initialize selectedLayerId from selectedLayerIndex
    if selectedLayerId == nil, selectedLayerIndex < layers.count {
      selectedLayerId = layers[selectedLayerIndex].id
    }
  }

  /// Handles filter mode changes by preserving or clamping the selected layer ID.
  ///
  /// This method ONLY manages selectedLayerId (the source of truth).
  /// When the filter mode changes:
  /// - If the currently selected layer (by ID) exists in the new filtered set, preserve it (do nothing)
  /// - If not, clamp selectedLayerId to the first layer in the new filtered set
  ///
  /// Note: selectedLayerIndex will be synced separately by ContentView's onChange handlers.
  private func handleFilterModeChange(from oldMode: LayerFilterMode, to newMode: LayerFilterMode) {
    // Only process a real mode change, once layers are loaded and one is selected.
    guard oldMode != newMode,
          layers.count > 0,
          let currentLayerId = selectedLayerId
    else { return }

    // Check if current layer exists in new filtered set
    if layerIdToFilteredIndex(currentLayerId) != nil {
      // Layer exists in new filtered set, preserve selectedLayerId
      // Do nothing - selectedLayerId stays the same
    } else {
      // Selected layer not in new filtered set, clamp to first available layer
      guard filteredLayers.count > 0 else {
        selectedLayerId = nil
        return
      }

      // Update selectedLayerId to first layer in filtered set
      selectedLayerId = filteredLayers[0].id
    }
  }
}
