import Foundation

/// A self-care strategy that belongs to the person wearing the watch.
///
/// It sits beside the built-in ones wherever strategies are chosen, logged or
/// counted. The words can be personal, so they stay on the watch: cloud sync
/// has no sign-in yet, and must not carry them until it does.
struct CustomStrategy: Identifiable, Equatable {
  /// Negative for one the user typed in, so it can never collide with a catalog
  /// strategy. Positive for one that used to be built in (see
  /// `CustomStrategyStore.adoptRetired`): keeping its id keeps the journal
  /// entries that already point at it.
  let id: Int
  /// Unique across devices, which `id` is not: two watches both start at -1.
  /// Nothing reads it yet; it is what a synced copy will be matched by.
  let uuid: UUID
  var name: String
  /// Stage color name, matching `CatalogStrategyModel.color`.
  var color: String
  var phaseID: Int
  let createdAt: Date
  /// Deleted by the user, but kept because a journal entry still needs the name.
  var isArchived: Bool = false

  /// Whether the user typed this one in, rather than keeping one that used to
  /// be built in.
  var isUserCreated: Bool {
    id < 0
  }

  var catalogStrategy: CatalogStrategyModel {
    CatalogStrategyModel(id: id, strategy: name, color: color)
  }
}

/// What the add/edit form hands over to be checked and saved.
struct CustomStrategyDraft: Equatable {
  /// The strategy being edited, or nil for a new one.
  var id: Int?
  var name: String
  var color: String
  var phaseID: Int
}

/// Why a strategy couldn't be saved, worded for the person typing it.
enum CustomStrategyError: LocalizedError, Equatable {
  case emptyName
  case nameTooLong(limit: Int)
  case alreadyInPhase
  case storageUnavailable

  var errorDescription: String? {
    switch self {
    case .emptyName: "Give your strategy a name."
    case let .nameTooLong(limit): "Keep the name to \(limit) characters or fewer."
    case .alreadyInPhase: "That strategy is already in this phase."
    case .storageUnavailable: "Your change couldn't be saved. Please try again."
    }
  }
}
