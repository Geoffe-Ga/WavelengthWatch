import Foundation
import Testing
@testable import WavelengthWatch_Watch_App

/// A strategy logged on its own, outside the guided flow. Nobody chose a
/// feeling, so none may be saved.
@Suite("Strategy alone") @MainActor
struct StrategyAloneTests {
  private static let now = Date(timeIntervalSince1970: 1_780_000_000)
  private let catalog = CatalogTestHelper.createTestCatalog()

  private func settings(cloudSync: Bool) throws -> SyncSettings {
    let name = "StrategyAloneTests.\(cloudSync)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defaults.removePersistentDomain(forName: name)
    let settings = SyncSettings(persistence: defaults)
    settings.cloudSyncEnabled = cloudSync
    return settings
  }

  private func client(_ repository: InMemoryJournalRepository, _ api: APIClientSpy, cloudSync: Bool) throws -> JournalClient {
    try JournalClient(
      apiClient: api, repository: repository, syncSettings: settings(cloudSync: cloudSync),
      dateProvider: { Self.now }, timeZoneProvider: { .gmt },
      userDefaults: #require(UserDefaults(suiteName: "StrategyAloneTests.client"))
    )
  }

  private func entry(feeling: Int?, second: Int? = nil, strategy: Int? = nil) -> LocalJournalEntry {
    LocalJournalEntry(
      createdAt: Self.now, userID: 1, curriculumID: feeling, secondaryCurriculumID: second, strategyID: strategy
    )
  }

  // MARK: - Logging it

  @Test("saves the strategy and no feeling, from any step but the one that asks for a strategy")
  func savesNoFeeling() async throws {
    let repository = InMemoryJournalRepository()
    let viewModel = try ContentViewModel(
      catalogRepository: CatalogRepositoryMock(cached: catalog, result: .success(catalog)),
      journalRepository: repository, journalClient: client(repository, APIClientSpy(), cloudSync: false)
    )
    await viewModel.loadCatalog()
    let flow = FlowCoordinator(contentViewModel: viewModel)
    let strategy = catalog.layers[0].phases[0].strategies[0]
    let handler = LogConfirmationHandler(flowCoordinator: flow, viewModel: viewModel)

    await handler.perform(.strategy(strategy: strategy))
    flow.showReview()
    await handler.perform(.strategy(strategy: strategy))

    let saved = try repository.fetchAll()
    #expect(saved.count == 2)
    #expect(saved.allSatisfy { $0.strategyID == strategy.id && $0.curriculumID == nil && $0.secondaryCurriculumID == nil })
    #expect(viewModel.journalFeedback?.kind == .success)
  }

  @Test("both places that show a strategy ask to log just that")
  func asksForStrategyOnly() throws {
    let phase = try #require(catalog.layers.flatMap(\.phases).first { !$0.medicinal.isEmpty })
    let strategy = CatalogStrategyModel(id: 7, strategy: "Cold Shower", color: "Blue")
    let request = PresentationCoordinator.ActivePresentation.logConfirmation(LogConfirmationRequest(
      alertTitle: "Log Strategy", message: "Would you like to log \"Cold Shower\"?", action: .strategy(strategy: strategy)
    ))
    #expect(StrategyListView(phase: phase, color: .blue).logRequest(for: strategy) == request)
    #expect(StrategyCard(strategy: strategy, color: .blue).logRequest == request)
  }

  // MARK: - The old upload

  /// Its server turns down an entry without a feeling.
  @Test("the old upload leaves it on the watch, and says nothing went wrong")
  func oldUpload() async throws {
    let repository = InMemoryJournalRepository()
    let api = APIClientSpy()
    let client = try client(repository, api, cloudSync: true)
    let alone = try await client.submit(curriculumID: nil, secondaryCurriculumID: nil, strategyID: 9)
    #expect(api.lastPath == nil)
    #expect(try repository.fetch(id: alone.id)?.syncStatus == .pending)

    let felt = try await client.submit(curriculumID: 5, secondaryCurriculumID: nil, strategyID: 9)
    #expect(api.lastPath == APIPath.journal)
    #expect(try repository.fetch(id: felt.id)?.syncStatus == .synced)
  }

  @Test("the figures then come from the watch, because the old server lacks the entry", arguments: [true, false])
  func figures(hasStrategyAlone: Bool) async throws {
    let repository = InMemoryJournalRepository()
    try repository.save(entry(feeling: 1, strategy: 1))
    if hasStrategyAlone { try repository.save(entry(feeling: nil, strategy: 1)) }
    let server = CountingServer()
    let calculator = LocalAnalyticsCalculator(catalog: catalog)
    let settings = try settings(cloudSync: true)
    let (from, to) = (Self.now.addingTimeInterval(-60), Self.now)

    await AnalyticsViewModel(
      analyticsService: server, localCalculator: calculator, journalRepository: repository, syncSettings: settings
    ).loadAnalytics()
    await SelfCareViewModel(
      analyticsService: server, localCalculator: calculator, journalRepository: repository, syncSettings: settings
    ).loadSelfCare(limit: 5)
    await TemporalPatternsViewModel(
      analyticsService: server, localCalculator: calculator, journalRepository: repository, syncSettings: settings
    ).loadTemporalPatterns(startDate: from, endDate: to)
    await GrowthIndicatorsViewModel(
      analyticsService: server, localCalculator: calculator, journalRepository: repository, syncSettings: settings
    ).loadGrowthIndicators(startDate: from, endDate: to)

    #expect(server.asked == (hasStrategyAlone ? [] : ["overview", "self-care", "hours", "growth"]))
  }

  // MARK: - Reading it back

  @Test("counts as a check-in and a strategy, and changes no figure about feelings")
  func analytics() throws {
    let calculator = LocalAnalyticsCalculator(catalog: catalog)
    let feelings = catalog.layers.flatMap(\.phases).flatMap { $0.medicinal + $0.toxic }.map(\.id)
    try #require(feelings.count > 1)
    // Not equally often, because the order of equals isn't fixed.
    let felt = [entry(feeling: feelings[0], second: feelings[1]), entry(feeling: feelings[0])]
    let both = felt + [entry(feeling: nil, strategy: 1), entry(feeling: nil, strategy: 1)]
    func overview(_ entries: [LocalJournalEntry]) -> AnalyticsOverview {
      calculator.calculateOverview(entries: entries, startDate: Self.now.addingTimeInterval(-60), endDate: Self.now)
    }

    #expect(overview(both).totalEntries == 4)
    #expect(overview(both).strategiesUsed == 1)
    #expect(overview(both).secondaryEmotionsPct == 0.5)
    #expect(overview(both).medicinalRatio == overview(felt).medicinalRatio)
    #expect(
      calculator.calculateEmotionalLandscape(entries: both, limit: 5)
        == calculator.calculateEmotionalLandscape(entries: felt, limit: 5)
    )
    #expect(calculator.calculateSelfCare(entries: both, limit: 5).totalStrategyEntries == 2)
    #expect(overview(both).hasFeelings)
    #expect(!overview([entry(feeling: nil, strategy: 1)]).hasFeelings, "no ratio of nothing")
  }

  @Test("a period with only strategies is no shift away from the feelings before it")
  func noShift() {
    let calculator = LocalAnalyticsCalculator(catalog: catalog)
    let medicinal = catalog.layers.flatMap(\.phases).flatMap(\.medicinal)[0].id
    let before = LocalJournalEntry(createdAt: Self.now.addingTimeInterval(-90), userID: 1, curriculumID: medicinal)
    let entries = [before, entry(feeling: nil, strategy: 1)]
    let from = Self.now.addingTimeInterval(-60)
    #expect(calculator.calculateOverview(entries: entries, startDate: from, endDate: Self.now).medicinalTrend == 0)
    let after = entries + [entry(feeling: medicinal)]
    #expect(calculator.calculateOverview(entries: after, startDate: from, endDate: Self.now).medicinalTrend == 0)
  }

  @Test("a phase in the strategy figures opens the entries it counted, whatever they say about feelings")
  func phaseGroup() throws {
    let phase = try #require(catalog.layers.flatMap(\.phases).first { !$0.strategies.isEmpty })
    let id = phase.strategies[0].id
    let used = [entry(feeling: nil, strategy: id), entry(feeling: 1, strategy: id)]
    let others = [entry(feeling: 1), entry(feeling: nil, strategy: 9999)]
    let figures = LocalAnalyticsCalculator(catalog: catalog).calculateSelfCare(entries: used + others, limit: 5)
    let group = try #require(StrategyUsageView(analytics: figures, phases: [phase]).phaseGroups.first)
    #expect(group.totalEntries == 2)
    #expect((used + others).filter { group.entries.matches($0) }.map(\.id) == used.map(\.id))
    #expect(group.entries.title == "\(phase.name) Entries")
  }

  @Test("the history shows its strategy's name, and no feeling")
  func row() {
    let row = JournalEntryRowView(
      entry: entry(feeling: nil, strategy: 7), expressionById: [1: "Curious"], strategyNameById: [7: "Cold Shower"]
    )
    #expect(row.expression == nil)
    #expect(row.strategyName == "Cold Shower")
  }
}

@MainActor
private final class CountingServer: AnalyticsServiceProtocol {
  private(set) var asked: [String] = []
  private struct Unavailable: Error {}

  private func answer<Answer>(_ name: String) throws -> Answer {
    asked.append(name)
    throw Unavailable()
  }

  func getOverview(userId _: Int) async throws -> AnalyticsOverview { try answer("overview") }
  func getEmotionalLandscape(userId _: Int) async throws -> EmotionalLandscape { try answer("landscape") }
  func getSelfCare(userId _: Int, limit _: Int) async throws -> SelfCareAnalytics { try answer("self-care") }
  func getTemporalPatterns(userId _: Int, startDate _: Date, endDate _: Date) async throws -> TemporalPatterns {
    try answer("hours")
  }

  func getGrowthIndicators(userId _: Int, startDate _: Date, endDate _: Date) async throws -> GrowthIndicators {
    try answer("growth")
  }
}
