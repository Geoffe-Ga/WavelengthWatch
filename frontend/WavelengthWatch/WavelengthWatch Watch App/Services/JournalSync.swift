import Combine
import Foundation

/// Keeps the watch's journal and the signed-in person's journal the same.
@MainActor
final class JournalSync: ObservableObject {
  enum Status: Equatable {
    /// Nothing has happened since the app started.
    case idle
    case sending
    case upToDate
    /// Something went wrong. The next try is at the earliest then.
    case waiting(until: Date?)
    /// The server doesn't accept the sign-in.
    case notAllowed
    /// The entries here went to another account, so nothing is sent.
    case differentAccount
    /// The journal was erased somewhere else. Nothing is sent until the person
    /// says so.
    case gone
  }

  /// The entries on this watch.
  struct Counts: Equatable {
    var total = 0
    /// Those the server listed as its own.
    var stored = 0
  }

  static let batchSize = 200

  @Published private(set) var status: Status = .idle
  @Published private(set) var counts = Counts()
  @Published private(set) var refusals: [JournalSyncStore.Refusal] = []

  private let signIn: SignIn
  private let store: JournalSyncStore
  private let transport: JournalSyncTransport
  private let userID: Int
  private let now: () -> Date
  private let timeZone: () -> TimeZone
  private var isRunning = false
  private var signInWatch: Task<Void, Never>?
  private var connectionWatch: AnyCancellable?

  init(
    signIn: SignIn,
    store: JournalSyncStore,
    transport: JournalSyncTransport,
    userID: Int,
    now: @escaping () -> Date = Date.init,
    timeZone: @escaping () -> TimeZone = { .current }
  ) {
    self.signIn = signIn
    self.store = store
    self.transport = transport
    self.userID = userID
    self.now = now
    self.timeZone = timeZone
  }

  deinit {
    signInWatch?.cancel()
  }

  // MARK: - When

  /// Syncs now, after signing in, and when the network comes back.
  func start(isConnected: some Publisher<Bool, Never>) {
    signInWatch = Task { [weak self, signIn] in
      var last: SignInState?
      for await state in await signIn.states() where state != last {
        self?.signInChanged(to: state, isLaunch: last == nil)
        last = state
      }
    }
    connectionWatch = isConnected
      // What it says before it has looked, and the first thing it finds.
      .dropFirst().removeDuplicates().dropFirst()
      .filter(\.self)
      .sink { [weak self] _ in self?.syncSoon(isAsked: true) }
  }

  private func signInChanged(to state: SignInState, isLaunch: Bool) {
    if case .signedIn = state {
      syncSoon(isAsked: !isLaunch)
    } else {
      status = .idle
    }
  }

  /// - Parameter isAsked: whether there is a reason not to wait out a pause.
  func syncSoon(isAsked: Bool = false) {
    // What went wrong is in `status`.
    Task { try? await sync(isAsked: isAsked) }
  }

  /// Sends the entries here as a new journal, after the old one was erased.
  func startNewJournal() {
    guard (try? store.startOver()) != nil else { return }
    syncSoon(isAsked: true)
  }

  // MARK: - Syncing

  /// Sends what waits and takes in what is new, until neither side has more.
  func sync(isAsked: Bool = false) async throws {
    guard !isRunning else { return }
    isRunning = true
    defer {
      isRunning = false
      try? count()
    }

    guard case let .signedIn(account) = await signIn.state else {
      status = .idle
      return
    }
    try store.claim(for: account.id)
    guard try store.accountID() == account.id else {
      status = .differentAccount
      return
    }
    guard try !store.isGone() else {
      status = .gone
      return
    }
    if let pause = try store.pause(), pause.until > now(), pause.isServers || !isAsked {
      status = .waiting(until: pause.until)
      return
    }

    do {
      try await exchangeAll(as: account)
    } catch {
      var wait: TimeInterval?
      if case let .unavailable(retryAfter) = error as? JournalSyncError { wait = retryAfter }
      if error as? JournalSyncError == .gone {
        try store.markGone()
        status = .gone
      } else {
        try store.recordFailedTry(now: now(), retryAfter: wait)
        status = try error as? JournalSyncError == .notAllowed
          ? .notAllowed : .waiting(until: store.pause()?.until)
      }
      throw error
    }
  }

  private func exchangeAll(as account: SignInAccount) async throws {
    var hasStartedOver = false
    var hasMore = true
    while hasMore {
      let place = try store.place()
      // The whole journal is read before anything is sent. If another device
      // erased it, this is what tells an old copy from a new one.
      if place.hasReadAll { try store.queueUnsentEntries(now: now()) }
      let changes = try place.hasReadAll ? store.waitingChanges(limit: Self.batchSize) : []
      status = .sending
      try count()

      let response: JournalSyncResponse
      do {
        response = try await exchange(JournalSyncRequest(
          journal: place.journal, cursor: place.cursor, timeZone: timeZone().identifier, changes: changes
        ))
      } catch JournalSyncError.readAgain where !hasStartedOver {
        try store.startOver()
        hasStartedOver = true
        continue
      }
      // The person may have signed out while the answer was on its way.
      guard case .signedIn(account) = await signIn.state else {
        status = .idle
        return
      }

      try store.apply(response, to: changes, userID: userID, now: now())
      let hasMoved = !response.accepted.isEmpty || !response.rejected.isEmpty
        || response.cursor > place.cursor || (!place.hasReadAll && !response.more)
      // This also finds what was logged while the answer was on its way.
      if try store.place().hasReadAll { try store.queueUnsentEntries(now: now()) }
      hasMore = try response.more || store.waitingCount() > 0
      if hasMore, !hasMoved { throw JournalSyncError.unavailable(retryAfter: nil) }
    }
    try store.recordSuccess()
    status = .upToDate
  }

  private func exchange(_ request: JournalSyncRequest) async throws -> JournalSyncResponse {
    let (signIn, transport) = (signIn, transport)
    return try await BackgroundTime.hold(for: "Sending journal entries") {
      try await transport.exchange(request, token: signIn.currentToken())
    }
  }

  private func count() throws {
    counts = try Counts(total: store.entryCount(), stored: store.storedCount())
    refusals = try store.refusals()
  }
}
