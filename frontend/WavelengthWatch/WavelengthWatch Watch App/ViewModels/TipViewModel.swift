import Foundation

/// What the tip screen shows. Nothing else in the app depends on it.
@MainActor
final class TipViewModel: ObservableObject {
  enum Notice: Hashable {
    case thanks
    case waitingForApproval
    case failed
    /// Apple has no tips to show, or can't be reached.
    case unavailable
  }

  @Published private(set) var tips: [Tip] = []
  /// The tip being bought right now.
  @Published private(set) var buying: Tip?
  @Published private(set) var notice: Notice?

  var isLoading: Bool { tips.isEmpty && notice == nil }

  private let store: TipStore

  init(store: TipStore) {
    self.store = store
  }

  func load() async {
    do {
      tips = try await store.tips()
      if tips.isEmpty {
        notice = .unavailable
      } else if notice == .unavailable {
        notice = nil
      }
    } catch where Task.isCancelled || error is CancellationError {
      // The person left the screen.
    } catch {
      // Tips that were already found can still be tried.
      if tips.isEmpty { notice = .unavailable }
    }
  }

  func leave(_ tip: Tip) async {
    guard buying == nil else { return }
    buying = tip
    notice = nil
    defer { buying = nil }
    do {
      switch try await store.leave(tip) {
      case .finished: notice = .thanks
      case .waitingForApproval: notice = .waitingForApproval
      case .cancelled: break
      }
    } catch {
      notice = .failed
    }
  }

  /// Runs for as long as the app does, because a tip can be approved days later.
  func listen() async {
    for await _ in store.lateTips() {
      notice = .thanks
    }
  }

  /// What was said stays said once, but an approval is still awaited.
  func forgetNotice() {
    if notice == .thanks || notice == .failed {
      notice = nil
    }
  }
}
