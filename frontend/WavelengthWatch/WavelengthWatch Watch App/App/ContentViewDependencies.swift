import Foundation
import os

/// Bundle of everything `ContentView` needs to wire up its root view
/// hierarchy: the live API client, repositories, queue, journal client,
/// sync service, content view-model, flow coordinator, and the
/// AppStorage-backed initial layer / phase selections.
///
/// Lives outside `ContentView` so the dependency-construction logic
/// (which has progressive fallback paths for SQLite open failures and
/// the offline journal queue) doesn't dominate the view's `init`. The
/// view then just unpacks the bundle into its `@StateObject` /
/// `@State` wrappers.
///
/// Marked `@MainActor` because the constructed types (`NetworkMonitor`,
/// `JournalClient`, `JournalSyncService`, `FlowCoordinator`,
/// `SyncSettingsViewModel`, `JournalQueue`) are themselves main-actor
/// isolated under Swift 6; building them from a nonisolated context
/// would be a data-race error. `ContentView.init` is `@MainActor` so
/// callers naturally satisfy the requirement.
@MainActor
struct ContentViewDependencies {
  let viewModel: ContentViewModel
  let flowCoordinator: FlowCoordinator
  let syncSettingsViewModel: SyncSettingsViewModel
  /// Shared sync-preferences store backing both `journalClient` and
  /// `syncSettingsViewModel`. Exposed on the bundle so a test config can
  /// inject a known state without reconstructing the whole graph.
  let syncSettings: SyncSettings
  let networkMonitor: NetworkMonitor
  let journalQueue: JournalQueue
  let syncService: JournalSyncService
  let journalClient: JournalClientProtocol
  let journalRepository: JournalRepositoryProtocol
  /// True when `makeJournalRepository` couldn't open the on-disk SQLite store
  /// and fell back to `InMemoryJournalRepository`. Journal entries logged in
  /// this session will not persist past app termination; the App layer should
  /// surface this to the user.
  let journalStorageIsEphemeral: Bool
  /// The on-disk-open failure reason (an `error.localizedDescription`) when
  /// `journalStorageIsEphemeral` is true, else `nil`. Surfaced in the Storage
  /// Error alert so the cause is legible on-device (#457 RCA).
  let journalStorageFailureReason: String?
  let catalogRepository: CatalogRepositoryProtocol
  /// Owns the dual-axis navigation selection and its reconciliation with
  /// `viewModel`; `ContentView` holds it as its single navigation state.
  let navigationViewModel: NavigationViewModel
  let accountViewModel: AccountViewModel

  private static let logger = Logger(
    subsystem: "com.wavelengthwatch.watch",
    category: "ContentViewDependencies"
  )

  /// Filesystem path for the temp-directory journal-queue fallback,
  /// composed via `URL` so it stays correct even if `NSTemporaryDirectory`
  /// ever stops returning a trailing-slash path.
  static let tempJournalQueueFallbackPath = URL(
    fileURLWithPath: NSTemporaryDirectory(),
    isDirectory: true
  )
  .appendingPathComponent("journal_queue_fallback.sqlite")
  .path

  /// Builds the live dependency graph: real API, on-disk SQLite,
  /// real network monitor. Used by the app's runtime entry point.
  @MainActor
  static func live() -> ContentViewDependencies {
    let configuration = AppConfiguration()
    let apiClient = APIClient(baseURL: configuration.apiBaseURL)
    let catalogRepository = CatalogRepository(
      remote: CatalogAPIService(apiClient: apiClient),
      cache: FileCatalogCacheStore()
    )
    let (journalRepository, journalStorageIsEphemeral, journalStorageFailureReason) = Self.makeJournalRepository()
    let syncSettings = SyncSettings()
    let signIn = configuration.signIn.map {
      DeviceCodeSignIn(
        configuration: $0,
        store: KeychainStore(service: "guru.aptitude.WavelengthWatch.sign-in", account: "clerk")
      )
    }
    // With an account, the old upload has nothing to do. Its queue file is left
    // as it is, for going back a version.
    let journalQueue = signIn == nil
      ? Self.makeJournalQueue()
      : Self.makeJournalQueue(documentsQueue: { try JournalQueue(databasePath: ":memory:") })
    let networkMonitor = NetworkMonitor()
    let journalClient = JournalClient(
      apiClient: apiClient,
      repository: journalRepository,
      syncSettings: syncSettings,
      queue: journalQueue
    )
    let journalSync = signIn.flatMap {
      Self.makeJournalSync(
        signIn: $0, repository: journalRepository,
        transport: JournalSyncServer(baseURL: configuration.apiBaseURL),
        userID: journalClient.numericUserIdentifier()
      )
    }
    journalClient.didSave = { [weak journalSync] in journalSync?.syncSoon(isAsked: true) }
    journalSync?.start(isConnected: networkMonitor.isConnectedPublisher)
    let syncService = JournalSyncService(
      queue: journalQueue,
      apiClient: apiClient,
      networkMonitor: networkMonitor
    )
    let initialLayer = UserDefaults.standard.integer(forKey: AppStorageKeys.selectedLayerIndex)
    let storedPhase = UserDefaults.standard.integer(forKey: AppStorageKeys.selectedPhaseIndex)
    // Both journal repositories store custom strategies too, so whichever one
    // opened above holds them beside the entries that use them.
    let customStrategyStore = CustomStrategyStore(
      repository: journalRepository as? CustomStrategyRepositoryProtocol ?? InMemoryJournalRepository(),
      storageIsEphemeral: journalStorageIsEphemeral
    )
    // Runs before the first fetch, so a saved catalog can only come from an
    // earlier version of the app.
    customStrategyStore.prepareAdoption(
      isExistingInstall: catalogRepository.cachedCatalog() != nil
        || ((try? journalRepository.count()) ?? 0) > 0
    )
    let viewModel = ContentViewModel(
      catalogRepository: catalogRepository,
      journalRepository: journalRepository,
      journalClient: journalClient,
      customStrategyStore: customStrategyStore,
      initialLayerIndex: initialLayer,
      initialPhaseIndex: storedPhase,
      journalStorageIsEphemeral: journalStorageIsEphemeral,
      journalStorageFailureReason: journalStorageFailureReason,
      journalUpgradeFailureReason: (journalRepository as? JournalRepository)?.upgradeFailureReason
    )
    customStrategyStore.didChange = { [weak journalSync] in journalSync?.syncSoon(isAsked: true) }
    journalSync?.strategiesDidChange = { [weak viewModel] in viewModel?.reloadOwnStrategies() }
    let flowCoordinator = FlowCoordinator(contentViewModel: viewModel)
    let syncSettingsViewModel = SyncSettingsViewModel(syncSettings: syncSettings)
    let navigationViewModel = NavigationViewModel(
      contentViewModel: viewModel,
      initialLayer: initialLayer,
      // +1: the infinite-scroll TabView treats index 0 as a "lead-in"
      // page; ContentViewModel holds the canonical zero-indexed phase.
      initialPhaseSelection: storedPhase + 1
    )
    return ContentViewDependencies(
      viewModel: viewModel,
      flowCoordinator: flowCoordinator,
      syncSettingsViewModel: syncSettingsViewModel,
      syncSettings: syncSettings,
      networkMonitor: networkMonitor,
      journalQueue: journalQueue,
      syncService: syncService,
      journalClient: journalClient,
      journalRepository: journalRepository,
      journalStorageIsEphemeral: journalStorageIsEphemeral,
      journalStorageFailureReason: journalStorageFailureReason,
      catalogRepository: catalogRepository,
      navigationViewModel: navigationViewModel,
      accountViewModel: AccountViewModel(
        signIn: signIn,
        journalSync: journalSync,
        server: AccountDataServer(baseURL: configuration.apiBaseURL),
        deletionPage: configuration.signIn?.deletionPage
      )
    )
  }

  // MARK: - Sync

  /// Nil when the journal is only in memory or couldn't be prepared for sync.
  /// The menu already says so in both cases.
  static func makeJournalSync(
    signIn: SignIn, repository: JournalRepositoryProtocol, transport: JournalSyncTransport, userID: Int
  ) -> JournalSync? {
    guard let database = try? (repository as? JournalRepository)?.openDatabase() else { return nil }
    do {
      return try JournalSync(
        signIn: signIn, store: JournalSyncStore(database: database), transport: transport, userID: userID
      )
    } catch {
      logger.warning("The journal can't be synced: \(error.localizedDescription, privacy: .public)")
      return nil
    }
  }

  // MARK: - Repository / queue construction

  /// Opens the on-disk SQLite journal repository, falling back to in-memory
  /// storage if open fails (SwiftUI previews, test harness, or a corrupted
  /// database file). The fallback keeps the app functional but entries logged
  /// in the session don't persist — callers must surface that to the user.
  ///
  /// Returns the repository plus an `isInMemoryFallback` flag so the App layer
  /// can show a "Storage Error" warning rather than silently lose data on the
  /// next app termination.
  ///
  /// `openPersistent` is injectable so the fallback branch can be tested
  /// without a genuinely corrupt database file.
  @MainActor
  static func makeJournalRepository(
    openPersistent: () throws -> JournalRepositoryProtocol = {
      let repository = JournalRepository()
      try repository.open()
      return repository
    }
  ) -> (repository: JournalRepositoryProtocol, isInMemoryFallback: Bool, failureReason: String?) {
    do {
      return try (openPersistent(), false, nil)
    } catch {
      // Carry the reason out, not just into the log: on-device Console capture
      // is unreliable, so the App layer surfaces it in the Storage Error alert
      // where a watch screenshot reveals the exact failing step (#457 RCA).
      let reason = error.localizedDescription
      logger.warning(
        "Journal database open failed: \(reason, privacy: .public). Falling back to in-memory storage."
      )
      return (InMemoryJournalRepository(), true, reason)
    }
  }

  /// Builds a `JournalQueue` with progressive fallback: documents
  /// directory → `NSTemporaryDirectory` → in-memory SQLite. The
  /// in-memory leg has no filesystem dependency, so it cannot fail in
  /// normal operation; if even that throws, the device is in a state
  /// where no offline persistence is possible and crashing surfaces
  /// the problem rather than silently dropping entries.
  ///
  /// The three legs are injectable so the fallthrough order can be
  /// tested without genuinely unwritable directories.
  ///
  /// The closure parameters are `@MainActor` because their default values
  /// construct the main-actor-isolated `JournalQueue`, and default-argument
  /// expressions evaluate outside the enclosing type's actor isolation —
  /// the annotation on the function alone does not reach them.
  @MainActor
  static func makeJournalQueue(
    documentsQueue: @MainActor () throws -> JournalQueue = { try JournalQueue() },
    tempQueue: @MainActor () throws -> JournalQueue = {
      try JournalQueue(databasePath: tempJournalQueueFallbackPath)
    },
    inMemoryQueue: @MainActor () throws -> JournalQueue = {
      try JournalQueue(databasePath: ":memory:")
    }
  ) -> JournalQueue {
    do {
      return try documentsQueue()
    } catch {
      logger.warning(
        "Documents-dir journal queue init failed: \(error.localizedDescription, privacy: .public). Trying temp dir."
      )
    }
    do {
      return try tempQueue()
    } catch {
      logger.warning(
        "Temp-dir journal queue init failed: \(error.localizedDescription, privacy: .public). Falling back to in-memory."
      )
    }
    do {
      return try inMemoryQueue()
    } catch {
      fatalError("In-memory journal queue init failed unexpectedly: \(error)")
    }
  }
}
