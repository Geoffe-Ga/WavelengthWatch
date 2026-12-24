import Combine
import Foundation
import OSLog

/// Keeps the watch's journal and the signed-in person's journal the same.
@MainActor
final class JournalSync: ObservableObject {
  enum Status: Equatable {
    /// Nothing has happened since the app started.
    case idle
    case sending
    case upToDate
    /// Something went wrong. It tries again then, or sooner when asked, unless
    /// it was the server that said how long to wait.
    case waiting(until: Date, canAsk: Bool)
    /// The server doesn't accept the sign-in.
    case notAllowed
    /// The entries here went to another account, so nothing is sent.
    case differentAccount
    /// The journal was erased. Nothing is sent until the person says so.
    case gone
    /// The person asked to erase it and no answer came. The same goes.
    case maybeGone
  }

  /// The entries on this watch.
  struct Counts: Equatable {
    var total = 0
    /// Those the server listed as its own.
    var stored = 0
  }

  static let batchSize = 200
  static let mostStrategies = 500

  @Published private(set) var status: Status = .idle
  @Published private(set) var counts = Counts()
  /// When both sides last had the same.
  @Published private(set) var lastSync: Date?
  @Published private(set) var refusals: [JournalSyncStore.Refusal] = []
  @Published private(set) var refusedStrategies: [JournalSyncStore.RefusedStrategy] = []

  /// Called when someone's own strategies changed here because of sync.
  var strategiesDidChange: (() -> Void)?

  private let signIn: SignIn
  private let store: JournalSyncStore
  private let transport: JournalSyncTransport
  private let userID: Int
  private let now: () -> Date
  private let timeZone: () -> TimeZone
  private let sleep: @Sendable (TimeInterval) async throws -> Void
  private let logger = Logger(subsystem: "com.wavelengthwatch.watch", category: "JournalSync")
  private(set) var isRunning = false
  /// Nothing may start while this is set, and what runs stops at the next step.
  private(set) var isStopped = false
  private var stopped: CheckedContinuation<Void, Never>?
  private var retry: Task<Void, Never>?
  private var signInWatch: Task<Void, Never>?
  private var connectionWatch: AnyCancellable?

  init(
    signIn: SignIn,
    store: JournalSyncStore,
    transport: JournalSyncTransport,
    userID: Int,
    now: @escaping () -> Date = Date.init,
    timeZone: @escaping () -> TimeZone = { .current },
    sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
  ) {
    self.signIn = signIn
    self.store = store
    self.transport = transport
    self.userID = userID
    self.now = now
    self.timeZone = timeZone
    self.sleep = sleep
  }

  deinit {
    signInWatch?.cancel()
    retry?.cancel()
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

  /// Sends every entry here to the account signed in now, after the old
  /// journal was erased or someone chose to use another account.
  func startNewJournal() async throws {
    guard !isRunning, !isStopped, case let .signedIn(account) = await signIn.state else { return }
    try store.startNewJournal(for: account.id)
    try await sync(isAsked: true)
  }

  // MARK: - Erasing

  /// Whether `whileStopped` still waits for a sync to end.
  var isStopping: Bool { stopped != nil }

  /// Does something once no request is on its way, and keeps new ones from
  /// starting meanwhile. A sync beside an erase could start the journal again.
  func whileStopped<T>(_ work: () async throws -> T) async rethrows -> T {
    isStopped = true
    defer { isStopped = false }
    if isRunning { await withCheckedContinuation { stopped = $0 } }
    return try await work()
  }

  /// To call before asking the server to erase the journal, in case no answer
  /// comes. If the server gave this watch no journal ID yet, it can't tell the
  /// watch later that the journal is gone, and would start a new one.
  ///
  /// - Returns: what to do if the server says no. It undoes only this, because
  ///   an earlier erase without an answer may still have worked.
  func journalMayBeErased(from accountID: String) throws -> () throws -> Void {
    let owner = try store.accountID()
    guard [nil, accountID].contains(owner), try store.place().journal == nil,
          try store.presence() == .there else { return {} }
    // Claimed too, so that nobody else is told they asked for it.
    try store.claim(for: accountID)
    try store.setPresence(.unknown)
    return { [store] in
      try store.setPresence(.there)
      if owner == nil { try store.unclaim() }
    }
  }

  /// Nothing is sent to the account again until the person says so. Without
  /// entries or strategies here there is nothing to ask, and the next sign-in
  /// starts afresh.
  ///
  /// - Returns: how many entries stay on this watch. Nil when there are none,
  ///   or when they go with another account and so aren't what was erased.
  func journalWasErased(from accountID: String) throws -> Int? {
    guard try [nil, accountID].contains(store.accountID()) else { return nil }
    retry?.cancel()
    try count()
    guard try counts.total > 0 || store.hasStrategies() else {
      try store.startNewJournal(for: nil)
      return nil
    }
    try store.claim(for: accountID)
    try store.setPresence(.erased)
    status = .gone
    return counts.total == 0 ? nil : counts.total
  }

  /// Erases every entry on this watch, and every copy of them.
  func eraseEntriesHere() throws {
    do {
      try store.eraseEntries()
    } catch {
      // From the file system or SQLite, so never an entry.
      logger.error("Entries not erased: \(error.localizedDescription, privacy: .public)")
      throw error
    }
    strategiesDidChange?()
    try count()
  }

  private func wait(until time: Date, canAsk: Bool) {
    status = .waiting(until: time, canAsk: canAsk)
    retry?.cancel()
    let pause = max(0, time.timeIntervalSince(now()))
    retry = Task { [weak self, sleep] in
      guard await (try? sleep(pause)) != nil, !Task.isCancelled else { return }
      self?.syncSoon()
    }
  }

  // MARK: - Syncing

  /// Sends what waits and takes in what is new, until neither side has more.
  func sync(isAsked: Bool = false) async throws {
    guard !isRunning else { return }
    isRunning = true
    defer {
      isRunning = false
      try? count()
      stopped?.resume()
      stopped = nil
    }

    guard case let .signedIn(account) = await signIn.state else {
      status = .idle
      return
    }
    guard try [nil, account.id].contains(store.accountID()) else {
      status = .differentAccount
      return
    }
    switch try store.presence() {
    case .there: break
    case .erased: status = .gone; return
    case .unknown: status = .maybeGone; return
    }
    if let pause = try store.pause(), pause.until > now(), pause.isServers || !isAsked {
      // What to do about a sign-in that wasn't accepted is worth more to say.
      if status != .notAllowed { wait(until: pause.until, canAsk: !pause.isServers) }
      return
    }

    do {
      try await exchangeAll(as: account)
    } catch {
      // What kind of error, and never what it says: that could be an entry.
      logger.warning("Sync stopped: \(String(describing: type(of: error)), privacy: .public)")
      try stopped(by: error as? JournalSyncError)
      throw error
    }
  }

  private func stopped(by error: JournalSyncError?) throws {
    if error == .gone {
      try store.setPresence(.erased)
      status = .gone
      return
    }
    var retryAfter: TimeInterval?
    if case let .unavailable(seconds) = error { retryAfter = seconds }
    try store.recordFailedTry(now: now(), retryAfter: retryAfter)
    if error == .notAllowed {
      status = .notAllowed
    } else if let pause = try store.pause() {
      wait(until: pause.until, canAsk: !pause.isServers)
    }
  }

  private func exchangeAll(as account: SignInAccount) async throws {
    var hasStartedOver = false
    var limit = Self.batchSize
    var hasMore = true
    // Once is enough to hear of all the strategies.
    var hasStrategies = false
    while hasMore {
      guard !isStopped else {
        status = .idle
        return
      }
      // Someone else may have signed in since the last request.
      guard case .signedIn(account) = await signIn.state else {
        status = .idle
        return
      }
      let place = try store.place()
      // The whole journal is read before anything is sent. If another device
      // erased it, this is what tells an old copy from a new one.
      let canSend = try place.hasReadAll && store.hasCorrectedEntries()
      if canSend { try store.queueUnsentEntries(now: now()) }
      let changes = try canSend ? store.waitingChanges(limit: limit) : []
      let strategies = try canSend ? store.waitingStrategies(limit: Self.mostStrategies) : []
      status = .sending
      try count()

      let response: JournalSyncResponse
      do {
        response = try await exchange(JournalSyncRequest(
          journal: place.journal, cursor: place.cursor, timeZone: timeZone().identifier, changes: changes,
          strategies: strategies.isEmpty && hasStrategies ? nil : strategies
        ))
      } catch JournalSyncError.readAgain where !hasStartedOver {
        try store.startOver()
        hasStartedOver = true
        hasStrategies = false
        continue
      } catch JournalSyncError.tooMany where changes.count > 1 {
        limit = changes.count / 2
        continue
      }
      // The person may have signed out while the answer was on its way.
      guard case .signedIn(account) = await signIn.state else {
        status = .idle
        return
      }

      try store.claim(for: account.id)
      let before = try store.database.fetchCustomStrategies()
      try store.apply(response, to: changes, strategies: strategies, userID: userID, now: now())
      if try store.database.fetchCustomStrategies() != before { strategiesDidChange?() }
      hasStrategies = hasStrategies || response.strategies != nil
      if !response.more { try store.correctEntries(now: now()) }
      let hasMoved = !response.accepted.isEmpty || !response.rejected.isEmpty
        || response.cursor > place.cursor || (!canSend && !response.more)
        || response.answers(strategies)
      // This also finds what was logged while the answer was on its way.
      if try store.place().hasReadAll { try store.queueUnsentEntries(now: now()) }
      hasMore = try response.more || store.waitingCount() > 0 || !store.waitingStrategies(limit: 1).isEmpty
      // With nothing sent and nothing more to read, what waits was only just
      // logged and goes next.
      if hasMore, !hasMoved, response.more || !changes.isEmpty || !strategies.isEmpty { throw JournalSyncError.unavailable(retryAfter: nil) }
    }
    try store.recordSuccess(now: now())
    retry?.cancel()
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
    refusedStrategies = try store.refusedStrategies()
    lastSync = try store.lastSync()
  }
}

private extension JournalSyncResponse {
  /// Whether something came of sending these. One that the server neither
  /// lists nor refuses would be sent again forever.
  func answers(_ sent: [OwnStrategyRecord]) -> Bool {
    let isRefused = rejectedStrategies?.isEmpty == false
    return isRefused || sent.contains { one in
      strategies?.contains {
        $0.ownStrategyID == one.ownStrategyID || ($0.strategyID != nil && $0.strategyID == one.strategyID)
      } ?? false
    }
  }
}
