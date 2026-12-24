import Foundation

/// Sends one batch to the server and brings back its answer.
protocol JournalSyncTransport: Sendable {
  func exchange(_ request: JournalSyncRequest, token: String) async throws -> JournalSyncResponse
}

/// Keeps the watch's journal and the signed-in person's journal the same.
///
/// Nothing uses it yet.
@MainActor
final class JournalSync: ObservableObject {
  enum Status: Equatable {
    case idle
    case sending(stored: Int, total: Int)
    case upToDate(stored: Int)
    /// Something waits; the next try is at the earliest then.
    case waiting(until: Date?)
    /// The entries here went to another account, so nothing is sent.
    case differentAccount
  }

  static let batchSize = 200

  @Published private(set) var status: Status = .idle

  private let signIn: SignIn
  private let store: JournalSyncStore
  private let transport: JournalSyncTransport
  private let entryCount: () throws -> Int
  private let userID: Int
  private let now: () -> Date
  private var isRunning = false

  init(
    signIn: SignIn,
    store: JournalSyncStore,
    transport: JournalSyncTransport,
    entryCount: @escaping () throws -> Int,
    userID: Int,
    now: @escaping () -> Date = Date.init
  ) {
    self.signIn = signIn
    self.store = store
    self.transport = transport
    self.entryCount = entryCount
    self.userID = userID
    self.now = now
  }

  /// Sends what waits and takes in what is new, until neither side has more.
  ///
  /// - Parameter isAsked: whether a person asked, which skips the pause.
  func sync(isAsked: Bool = false) async throws {
    guard !isRunning else { return }
    isRunning = true
    defer { isRunning = false }

    guard case let .signedIn(account) = await signIn.state else {
      status = .idle
      return
    }
    try store.claim(for: account.id)
    guard try store.accountID() == account.id else {
      status = .differentAccount
      return
    }
    try store.queueUnsentEntries(now: now())
    if !isAsked, let next = try store.nextTry(), next > now() {
      status = .waiting(until: next)
      return
    }

    var hasMore = true
    while hasMore {
      let changes = try store.waitingChanges(limit: Self.batchSize)
      let cursor = try store.cursor()
      status = try .sending(stored: store.storedCount(), total: entryCount())

      let response: JournalSyncResponse
      do {
        let token = try await signIn.currentToken()
        response = try await transport.exchange(
          JournalSyncRequest(cursor: cursor, changes: changes), token: token
        )
      } catch {
        try store.recordFailedTry(of: changes, now: now())
        status = try .waiting(until: store.nextTry())
        throw error
      }
      // The person may have signed out while the answer was on its way.
      guard case .signedIn(account) = await signIn.state else {
        status = .idle
        return
      }

      try store.apply(response, userID: userID, now: now())
      // Logged while the answer was on its way.
      try store.queueUnsentEntries(now: now())

      let answered = Set(response.accepted + response.rejected.map(\.changeID))
      let isStuck = !changes.contains { answered.contains($0.changeID) } && response.cursor <= cursor
      hasMore = try response.more || store.waitingCount() > 0
      if hasMore, isStuck {
        try store.recordFailedTry(of: changes, now: now())
        status = try .waiting(until: store.nextTry())
        return
      }
    }
    status = try .upToDate(stored: store.storedCount())
  }
}
