import Foundation
import Testing
@testable import WavelengthWatch_Watch_App

/// The user's own strategies as the rest of the app sees them: in the catalog,
/// the lists, the journal, syncing and analytics.
@MainActor
struct OwnStrategiesTests {
  private static let coldShowerID = 3

  private func strategy(
    id: Int,
    name: String,
    phaseID: Int = 1,
    isArchived: Bool = false
  ) -> CustomStrategy {
    CustomStrategy(
      id: id,
      uuid: UUID(),
      name: name,
      color: "Red",
      phaseID: phaseID,
      createdAt: Date(timeIntervalSince1970: 0),
      isArchived: isArchived
    )
  }

  private func draft(_ name: String, id: Int? = nil) -> CustomStrategyDraft {
    CustomStrategyDraft(id: id, name: name, color: "Red", phaseID: 1)
  }

  private func offeredNames(in catalog: CatalogResponseModel) -> [String] {
    catalog.layers
      .first { $0.id == CatalogLayerModel.strategiesLayerID }?
      .phases.first?
      .strategies.map(\.strategy) ?? []
  }

  private func makeViewModel(
    repository: InMemoryJournalRepository = InMemoryJournalRepository(),
    catalog: CatalogResponseModel = SampleData.catalog,
    isExistingInstall: Bool = false
  ) async throws -> ContentViewModel {
    let defaults = try #require(UserDefaults(suiteName: "OwnStrategiesTests.\(UUID().uuidString)"))
    let store = CustomStrategyStore(repository: repository, userDefaults: defaults)
    store.prepareAdoption(isExistingInstall: isExistingInstall)
    let viewModel = ContentViewModel(
      catalogRepository: CatalogRepositoryMock(result: .success(catalog)),
      journalRepository: repository,
      journalClient: JournalClientMock(),
      customStrategyStore: store
    )
    await viewModel.loadCatalog()
    return viewModel
  }

  // MARK: - Catalog

  @Test("a catalog saved by an earlier version still loads")
  func catalog_decodesWithoutRetiredStrategies() throws {
    let json = Data(#"{"phase_order": ["Rising"], "layers": []}"#.utf8)

    let catalog = try JSONDecoder().decode(CatalogResponseModel.self, from: json)

    #expect(catalog == CatalogResponseModel(phaseOrder: ["Rising"], layers: []))
  }

  @Test("retired strategies are read from the backend and kept in the cache")
  func catalog_roundTripsRetiredStrategies() throws {
    let json = Data(#"""
    {"phase_order": [], "layers": [], "retired_strategies":
      [{"id": 41, "strategy": "I Belong Here Ritual", "color": "Blue", "phase_id": 3}]}
    """#.utf8)

    let catalog = try JSONDecoder().decode(CatalogResponseModel.self, from: json)
    let cached = try JSONDecoder().decode(
      CatalogResponseModel.self,
      from: JSONEncoder().encode(catalog)
    )

    #expect(catalog.retiredStrategies.map(\.strategy) == ["I Belong Here Ritual"])
    #expect(cached == catalog)
  }

  @Test("own strategies join their phase and no emotion layer")
  func catalog_includesActiveStrategies() {
    let catalog = SampleData.catalog.including([
      strategy(id: -1, name: "Knitting"),
      strategy(id: -2, name: "Elsewhere", phaseID: 2),
    ])

    #expect(offeredNames(in: catalog) == ["Cold Shower", "Knitting"])
    #expect(catalog.layers.dropFirst() == SampleData.catalog.layers.dropFirst())
  }

  @Test("the user's version replaces a catalog strategy with the same id")
  func catalog_prefersOwnVersion() {
    let renamed = strategy(id: Self.coldShowerID, name: "Icy Shower")
    #expect(offeredNames(in: SampleData.catalog.including([renamed])) == ["Icy Shower"])

    let deleted = strategy(id: Self.coldShowerID, name: "Icy Shower", isArchived: true)
    let catalog = SampleData.catalog.including([deleted])
    #expect(offeredNames(in: catalog).isEmpty)
    #expect(catalog.retiredStrategies.map(\.strategy) == ["Icy Shower"])
  }

  // MARK: - Lists

  @Test("an added strategy shows up at once and outlives a refresh")
  func viewModel_showsAddedStrategy() async throws {
    let viewModel = try await makeViewModel()

    try viewModel.saveOwnStrategy(draft("Knitting"))

    #expect(viewModel.strategyPhases.first?.strategies.map(\.strategy) == ["Cold Shower", "Knitting"])
    #expect(viewModel.isOwnStrategy(id: -1))
    #expect(!viewModel.isOwnStrategy(id: Self.coldShowerID))

    await viewModel.loadCatalog()
    #expect(viewModel.strategyPhases.first?.strategies.count == 2)
  }

  @Test("the name of a built-in strategy can't be added again")
  func viewModel_refusesBuiltInName() async throws {
    let viewModel = try await makeViewModel()

    #expect(throws: CustomStrategyError.alreadyInPhase) {
      try viewModel.saveOwnStrategy(draft("cold shower"))
    }
  }

  @Test("editing can keep the strategy's own name")
  func viewModel_editsStrategy() async throws {
    let viewModel = try await makeViewModel()
    try viewModel.saveOwnStrategy(draft("Knitting"))

    var edit = draft("Knitting", id: -1)
    edit.color = "Teal"
    try viewModel.saveOwnStrategy(edit)

    #expect(viewModel.strategyPhases.first?.strategies.last?.color == "Teal")
    #expect(viewModel.ownStrategies.count == 1)
  }

  @Test("the color choices are the emotion layers, in the model's order")
  func viewModel_listsColors() async throws {
    let viewModel = try await makeViewModel()

    #expect(viewModel.strategyColors.first == "Beige")
    #expect(viewModel.strategyColors.last == "Clear Light")
    #expect(!viewModel.strategyColors.contains("Strategies"))
  }

  @Test("an upgraded install keeps retired strategies as its own")
  func viewModel_adoptsRetiredStrategies() async throws {
    var catalog = SampleData.catalog
    catalog.retiredStrategies = [
      CatalogRetiredStrategyModel(id: 41, strategy: "I Belong Here Ritual", color: "Blue", phaseID: 1),
    ]

    let upgraded = try await makeViewModel(catalog: catalog, isExistingInstall: true)
    #expect(upgraded.ownStrategies.map(\.id) == [41])
    #expect(try offeredNames(in: #require(upgraded.loadedCatalog)) == ["Cold Shower", "I Belong Here Ritual"])

    let new = try await makeViewModel(catalog: catalog)
    #expect(new.ownStrategies.isEmpty)
    #expect(try offeredNames(in: #require(new.loadedCatalog)) == ["Cold Shower"])
  }

  // MARK: - Past entries

  @Test("entries keep the name of a strategy that was deleted or retired")
  func pastEntries_keepNames() async throws {
    let repository = InMemoryJournalRepository()
    var fetched = SampleData.catalog
    fetched.retiredStrategies = [
      CatalogRetiredStrategyModel(id: 10, strategy: "Kirtan", color: "Purple", phaseID: 1),
    ]
    let viewModel = try await makeViewModel(repository: repository, catalog: fetched)
    try viewModel.saveOwnStrategy(draft("Knitting"))
    let entries = [-1, 10].map {
      LocalJournalEntry(createdAt: Date(), userID: 1, curriculumID: 1, strategyID: $0)
    }
    for entry in entries {
      try repository.save(entry)
    }

    try viewModel.deleteOwnStrategy(id: -1)

    let catalog = try #require(viewModel.loadedCatalog)
    #expect(offeredNames(in: catalog) == ["Cold Shower"])
    let names = JournalEntryListView.buildStrategyLookup(catalog: catalog)
    #expect(names[-1] == "Knitting")
    #expect(names[10] == "Kirtan")
    let analytics = LocalAnalyticsCalculator(catalog: catalog)
      .calculateSelfCare(entries: entries, limit: 5)
    #expect(Set(analytics.topStrategies.map(\.strategy)) == ["Knitting", "Kirtan"])
    #expect(analytics.strategyGroups.first?.strategies.count == 2)
  }

  // MARK: - Syncing

  @Test(
    "only a catalog strategy is named to the backend",
    arguments: [(-1, nil), (41, 41), (nil, nil)] as [(Int?, Int?)]
  )
  func sync_withholdsOwnStrategies(strategyID: Int?, uploaded: Int?) async throws {
    let settings = SyncSettings(persistence: MockSyncSettingsPersistence())
    settings.cloudSyncEnabled = true
    let repository = InMemoryJournalRepository()
    let apiClient = APIClientSpy()
    let client = JournalClient(apiClient: apiClient, repository: repository, syncSettings: settings)

    let entry = try await client.submit(
      curriculumID: 1,
      secondaryCurriculumID: nil,
      strategyID: strategyID,
      initiatedBy: .self_initiated
    )

    #expect(try uploadedStrategyID(apiClient) == uploaded)
    #expect(try repository.fetch(id: entry.id)?.strategyID == strategyID)
  }

  @Test("a retried upload withholds the user's own strategy too")
  func sync_queueWithholdsOwnStrategies() async throws {
    let entry = LocalJournalEntry(createdAt: Date(), userID: 1, curriculumID: 1, strategyID: -1)
    let apiClient = APIClientSpy()
    let service = JournalSyncService(
      queue: MockJournalQueue(pendingEntries: [entry]),
      apiClient: apiClient,
      networkMonitor: MockNetworkMonitor(isConnected: true)
    )

    try await service.sync()

    #expect(apiClient.lastPath == APIPath.journal)
    #expect(try uploadedStrategyID(apiClient) == nil)
  }

  private func uploadedStrategyID(_ apiClient: APIClientSpy) throws -> Int? {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(JournalPayload.self, from: #require(apiClient.lastBody)).strategyID
  }

  // MARK: - Analytics

  @Test("with cloud sync on, own strategies are still counted")
  func analytics_staysLocal() async throws {
    let settings = SyncSettings(persistence: MockSyncSettingsPersistence())
    settings.cloudSyncEnabled = true
    let repository = InMemoryJournalRepository()
    let contentViewModel = try await makeViewModel(repository: repository)
    #expect(!contentViewModel.needsLocalStrategyAnalytics)
    try contentViewModel.saveOwnStrategy(draft("Knitting"))
    #expect(contentViewModel.needsLocalStrategyAnalytics)
    try repository.save(LocalJournalEntry(
      createdAt: Date(), userID: 1, curriculumID: 1, strategyID: -1
    ))
    let calculator = try LocalAnalyticsCalculator(catalog: #require(contentViewModel.loadedCatalog))
    // The spy throws on every read, so a figure can only be local.
    let service = AnalyticsService(apiClient: APIClientSpy())

    let selfCare = SelfCareViewModel(
      analyticsService: service,
      localCalculator: calculator,
      journalRepository: repository,
      syncSettings: settings,
      usesLocalDataOnly: contentViewModel.needsLocalStrategyAnalytics
    )
    await selfCare.loadSelfCare(limit: 5)
    #expect(selfCare.topStrategies.map(\.strategy) == ["Knitting"])
  }

  @Test("local-only analytics don't ask the backend, even with cloud sync on")
  func analytics_skipsBackend() async {
    let settings = SyncSettings(persistence: MockSyncSettingsPersistence())
    settings.cloudSyncEnabled = true
    let service = CountingAnalyticsService()

    await AnalyticsViewModel(
      analyticsService: service, syncSettings: settings, usesLocalDataOnly: true
    ).loadAnalytics()
    await SelfCareViewModel(
      analyticsService: service, syncSettings: settings, usesLocalDataOnly: true
    ).loadSelfCare(limit: 5)
    #expect(service.calls == 0)

    await AnalyticsViewModel(analyticsService: service, syncSettings: settings).loadAnalytics()
    await SelfCareViewModel(analyticsService: service, syncSettings: settings).loadSelfCare(limit: 5)
    #expect(service.calls == 2)
  }
}

/// Counts the requests and answers none.
private final class CountingAnalyticsService: AnalyticsServiceProtocol {
  private(set) var calls = 0

  private func refuse<T>() throws -> T {
    calls += 1
    throw URLError(.notConnectedToInternet)
  }

  func getOverview(userId _: Int) async throws -> AnalyticsOverview {
    try refuse()
  }

  func getEmotionalLandscape(userId _: Int) async throws -> EmotionalLandscape {
    try refuse()
  }

  func getSelfCare(userId _: Int, limit _: Int) async throws -> SelfCareAnalytics {
    try refuse()
  }

  func getTemporalPatterns(userId _: Int, startDate _: Date, endDate _: Date) async throws -> TemporalPatterns {
    try refuse()
  }

  func getGrowthIndicators(userId _: Int, startDate _: Date, endDate _: Date) async throws -> GrowthIndicators {
    try refuse()
  }
}
