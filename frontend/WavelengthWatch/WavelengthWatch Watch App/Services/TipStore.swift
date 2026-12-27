import StoreKit

/// A tip someone can leave, as Apple sells it. The price is Apple's own text,
/// in the person's currency.
struct Tip: Identifiable, Equatable, Sendable {
  let id: String
  let name: String
  let price: String
}

enum TipOutcome: Equatable, Sendable {
  case finished
  /// Someone else has to approve it first, such as a parent.
  case waitingForApproval
  case cancelled
}

enum TipError: Error, Equatable {
  case notOnSale
  /// Apple's signature on the purchase didn't check out.
  case notVerified
}

/// Leaving a tip, as the rest of the app sees it.
///
/// A tip unlocks nothing, so nothing is recorded: not here, and not on the
/// server.
protocol TipStore: Sendable {
  /// The tips on sale, smallest first.
  func tips() async throws -> [Tip]

  func leave(_ tip: Tip) async throws -> TipOutcome

  /// Says so each time a tip goes through later than it was asked for: one that
  /// was approved, or that the app closed on. Ends when its task is cancelled.
  func lateTips() -> AsyncStream<Void>
}

/// The tips set up in App Store Connect.
struct AppStoreTips: TipStore {
  /// These can never change once they are on sale. Names and prices can.
  static let productIDs = [
    "guru.aptitude.WavelengthWatch.tip.small",
    "guru.aptitude.WavelengthWatch.tip.medium",
    "guru.aptitude.WavelengthWatch.tip.large",
  ]

  func tips() async throws -> [Tip] {
    try await Product.products(for: Self.productIDs)
      .sorted { $0.price < $1.price }
      .map { Tip(id: $0.id, name: $0.displayName, price: $0.displayPrice) }
  }

  func leave(_ tip: Tip) async throws -> TipOutcome {
    guard let product = try await Product.products(for: [tip.id]).first else { throw TipError.notOnSale }
    switch try await product.purchase() {
    case let .success(result):
      guard case let .verified(transaction) = result else { throw TipError.notVerified }
      await transaction.finish()
      return .finished
    case .pending:
      return .waitingForApproval
    case .userCancelled:
      return .cancelled
    @unknown default:
      return .cancelled
    }
  }

  func lateTips() -> AsyncStream<Void> {
    AsyncStream { continuation in
      let task = Task {
        for await result in StoreKit.Transaction.updates {
          guard case let .verified(transaction) = result, Self.productIDs.contains(transaction.productID) else { continue }
          await transaction.finish()
          // A refund arrives here too, and it isn't a tip.
          if transaction.revocationDate == nil {
            continuation.yield()
          }
        }
        continuation.finish()
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }
}
