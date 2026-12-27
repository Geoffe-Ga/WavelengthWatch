import Testing
@testable import WavelengthWatch_Watch_App

private let small = Tip(id: "small", name: "Small tip", price: "$1.99")
private let kind = Tip(id: "kind", name: "Kind tip", price: "$4.99")

/// Tips, with a made-up store in place of Apple's.
@Suite("Tips") @MainActor
struct TipTests {
  private struct FakeStore: TipStore {
    var onSale: Result<[Tip], TipError> = .success([small, kind])
    var outcome: Result<TipOutcome, TipError> = .success(.finished)
    var lateCount = 0

    func tips() async throws -> [Tip] { try onSale.get() }

    func leave(_: Tip) async throws -> TipOutcome { try outcome.get() }

    func lateTips() -> AsyncStream<Void> {
      AsyncStream { continuation in
        for _ in 0 ..< lateCount {
          continuation.yield()
        }
        continuation.finish()
      }
    }
  }

  /// Answers differently from one tip to the next.
  private final class ChangingStore: TipStore, @unchecked Sendable {
    @MainActor var outcome = TipOutcome.finished

    func tips() async throws -> [Tip] { [small, kind] }

    @MainActor
    func leave(_: Tip) async throws -> TipOutcome { outcome }

    func lateTips() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
  }

  /// Someone taps a second tip while the first is being bought.
  private final class ImpatientStore: TipStore, @unchecked Sendable {
    @MainActor weak var viewModel: TipViewModel?
    @MainActor private(set) var asked: [Tip] = []
    @MainActor private(set) var buyingMeanwhile: Tip?

    func tips() async throws -> [Tip] { [small, kind] }

    @MainActor
    func leave(_ tip: Tip) async throws -> TipOutcome {
      asked.append(tip)
      if asked.count == 1 {
        await viewModel?.leave(kind)
        buyingMeanwhile = viewModel?.buying
      }
      return .finished
    }

    func lateTips() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
  }

  // MARK: - Finding them

  @Test("shows Apple's names and prices once they are there")
  func loads() async {
    let viewModel = TipViewModel(store: FakeStore())
    #expect(viewModel.isLoading)

    await viewModel.load()

    #expect(viewModel.tips == [small, kind])
    #expect(viewModel.notice == nil)
    #expect(!viewModel.isLoading)
  }

  @Test("says so when there are none, or Apple can't be reached", arguments: [
    Result<[Tip], TipError>.success([]), .failure(.notOnSale),
  ])
  func unavailable(onSale: Result<[Tip], TipError>) async {
    let viewModel = TipViewModel(store: FakeStore(onSale: onSale))
    await viewModel.load()
    #expect(viewModel.tips.isEmpty)
    #expect(viewModel.notice == .unavailable)
    #expect(!viewModel.isLoading)
  }

  // MARK: - Leaving one

  @Test("says what came of it, and nothing when it was cancelled", arguments: [
    (Result<TipOutcome, TipError>.success(.finished), TipViewModel.Notice?.some(.thanks)),
    (.success(.waitingForApproval), .waitingForApproval),
    (.success(.cancelled), nil),
    (.failure(.notOnSale), .notCharged),
    (.failure(.notVerified), .unconfirmed),
  ])
  func leaves(outcome: Result<TipOutcome, TipError>, expected: TipViewModel.Notice?) async {
    let viewModel = TipViewModel(store: FakeStore(outcome: outcome))
    await viewModel.load()

    await viewModel.leave(small)

    #expect(viewModel.notice == expected)
    #expect(viewModel.buying == nil)
    #expect(viewModel.tips.count == 2)
  }

  @Test("never says to simply try again when the tip may be paid")
  func warnsWhenUnconfirmed() {
    #expect(TipView.message(for: .unconfirmed).contains("purchase history"))
  }

  @Test("cancelling a second tip leaves the first one waiting")
  func keepsWaiting() async {
    let store = ChangingStore()
    let viewModel = TipViewModel(store: store)

    store.outcome = .waitingForApproval
    await viewModel.leave(small)
    store.outcome = .cancelled
    await viewModel.leave(kind)

    #expect(viewModel.notice == .waitingForApproval)
  }

  @Test("buys one at a time")
  func buysOneAtATime() async {
    let store = ImpatientStore()
    let viewModel = TipViewModel(store: store)
    store.viewModel = viewModel

    await viewModel.leave(small)

    #expect(store.asked == [small])
    #expect(store.buyingMeanwhile == small)
    #expect(viewModel.buying == nil)
  }

  // MARK: - Afterwards

  @Test("says thanks for a tip that went through later")
  func thanksLater() async {
    let viewModel = TipViewModel(store: FakeStore(outcome: .success(.waitingForApproval), lateCount: 1))
    await viewModel.leave(small)

    await viewModel.listen()

    #expect(viewModel.notice == .thanks)
  }

  @Test("keeps the thanks when Apple can't be reached")
  func thanksOutlastsAFailedLoad() async {
    let viewModel = TipViewModel(store: FakeStore(onSale: .failure(.notOnSale), lateCount: 1))
    await viewModel.listen()
    await viewModel.load()
    #expect(viewModel.notice == .thanks)
  }

  @Test("forgets the thanks when the screen closes, but not an approval still to come")
  func forgetsTheNotice() async {
    let done = TipViewModel(store: FakeStore())
    await done.leave(small)
    done.forgetNotice()
    #expect(done.notice == nil)

    let waiting = TipViewModel(store: FakeStore(outcome: .success(.waitingForApproval)))
    await waiting.leave(small)
    waiting.forgetNotice()
    #expect(waiting.notice == .waitingForApproval)
  }

  @Test("asks Apple for the three tips set up in App Store Connect")
  func productIDs() {
    #expect(AppStoreTips.productIDs == [
      "guru.aptitude.WavelengthWatch.tip.small",
      "guru.aptitude.WavelengthWatch.tip.medium",
      "guru.aptitude.WavelengthWatch.tip.large",
    ])
  }
}
