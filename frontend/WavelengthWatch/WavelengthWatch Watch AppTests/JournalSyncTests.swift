import Combine
import Foundation
import Testing
@testable import WavelengthWatch_Watch_App

/// A server that keeps changes in memory, following
/// `backend/docs/journal-sync.md`. Changes are numbered from 1.
actor PretendServer: JournalSyncTransport {
  private(set) var journal: UUID?
  private(set) var log: [JournalChange] = []
  private(set) var requests: [JournalSyncRequest] = []
  private(set) var strategies: [OwnStrategyRecord] = []
  private var isRestored = false
  private var failures: [any Error] = []
  private var lostAnswers = 0
  private var limit = 200
  private var refused: [UUID: String] = [:]
  private var ignoresEverything = false
  private var beforeAnswer: (@Sendable () async -> Void)?
  private var beforeFailing: (@Sendable () async -> Void)?

  var batches: [Int] { requests.map(\.changes.count) }
  /// How many changes came in each request that had any.
  var sent: [Int] { batches.filter { $0 > 0 } }

  func fail(_ times: Int, with error: any Error = URLError(.notConnectedToInternet)) {
    failures = Array(repeating: error, count: times)
  }

  func take(atMost limit: Int) { self.limit = limit }
  func loseAnswers(_ times: Int) { lostAnswers = times }
  func refuse(_ id: UUID, _ reason: String) { refused[id] = reason }
  func takeAll() { refused = [:] }
  func forgetStrategies() { strategies = [] }
  func ignoreEverything() { ignoresEverything = true }

  /// Starts a journal, as a first sync does.
  func open() -> UUID {
    let journal = journal ?? UUID()
    self.journal = journal
    return journal
  }

  func run(beforeAnswer work: @escaping @Sendable () async -> Void) { beforeAnswer = work }
  func runBeforeFailing(_ work: @escaping @Sendable () async -> Void) { beforeFailing = work }
  func add(_ change: JournalChange) { log.append(change) }

  func add(_ strategy: OwnStrategyRecord) { _ = keep(strategy) }

  func erase() {
    (journal, log, strategies) = (nil, [], [])
  }

  /// Puts back a backup that has only the first changes, and these strategies.
  func restore(first count: Int, strategies: [OwnStrategyRecord] = []) {
    (journal, log, isRestored) = (UUID(), Array(log.prefix(count)), true)
    self.strategies = strategies
  }

  /// The latest change to one shows, and an archived one stays archived. One
  /// that used to be built in is also known by its number.
  private func keep(_ sent: OwnStrategyRecord) -> String? {
    if let reason = refused[sent.ownStrategyID] { return reason }
    guard let index = strategies.firstIndex(where: {
      $0.ownStrategyID == sent.ownStrategyID || ($0.strategyID != nil && $0.strategyID == sent.strategyID)
    }) else {
      if strategies.count >= 500 { return "strategies_full" }
      strategies.append(sent)
      return nil
    }
    let isArchived = strategies[index].isArchived || sent.isArchived
    if sent.changedAt > strategies[index].changedAt {
      strategies[index].name = sent.name
      strategies[index].color = sent.color
      strategies[index].phaseID = sent.phaseID
      strategies[index].changedAt = sent.changedAt
    }
    strategies[index].isArchived = isArchived
    return nil
  }

  func exchange(_ request: JournalSyncRequest, token: String) async throws -> JournalSyncResponse {
    #expect(token == "token")
    #expect(request.timeZone == "Asia/Kolkata")
    #expect(request.changes.count <= 200)
    #expect((request.strategies?.count ?? 0) <= 500)
    if request.changes.count > limit {
      requests.append(request)
      throw JournalSyncError.tooMany
    }
    requests.append(request)
    if !failures.isEmpty {
      await beforeFailing?()
      throw failures.removeFirst()
    }
    if journal == nil {
      if request.journal != nil || request.cursor > 0 { throw JournalSyncError.gone }
      journal = UUID()
    }
    let journal = journal!
    if let known = request.journal, known != journal {
      throw isRestored ? JournalSyncError.readAgain : .gone
    }
    if request.cursor > (request.journal == nil ? 0 : log.count) { throw JournalSyncError.readAgain }
    if ignoresEverything {
      return JournalSyncResponse(
        journal: journal, accepted: [], rejected: [], changes: [], cursor: request.cursor, more: false
      )
    }

    var accepted: [UUID] = [], rejected: [JournalSyncResponse.Rejection] = []
    for (index, change) in request.changes.enumerated() {
      if let reason = refused[change.entryID] {
        rejected.append(.init(index: index, reason: reason))
        continue
      }
      accepted.append(change.changeID)
      let isDeleted = log.contains { $0.entryID == change.entryID && $0.kind == .delete }
      if !isDeleted, !log.contains(where: { $0.changeID == change.changeID }) { log.append(change) }
    }
    let rejectedStrategies = request.strategies?.enumerated().compactMap { index, one in
      keep(one).map { JournalSyncResponse.Rejection(index: index, reason: $0) }
    }
    if lostAnswers > 0 { lostAnswers -= 1; throw URLError(.timedOut) }
    let shelf = request.strategies == nil ? nil : strategies
    await beforeAnswer?()
    let news = Array(log.dropFirst(request.cursor).prefix(200))
    let cursor = request.cursor + news.count
    return JournalSyncResponse(
      journal: journal, accepted: accepted, rejected: rejected, changes: news, cursor: cursor,
      more: cursor < log.count, strategies: shelf, rejectedStrategies: rejectedStrategies
    )
  }
}

actor PretendSignIn: SignIn {
  var state: SignInState
  private var listener: AsyncStream<SignInState>.Continuation?
  private var beforeSigningOut: (@Sendable () async -> Void)?

  init(_ state: SignInState) { self.state = state }
  func become(_ state: SignInState) {
    self.state = state
    listener?.yield(state)
  }

  func states() -> AsyncStream<SignInState> {
    let (stream, continuation) = AsyncStream.makeStream(of: SignInState.self)
    continuation.yield(state)
    listener = continuation
    return stream
  }

  func waitForListener() async {
    while listener == nil { await Task.yield() }
  }

  func start() async throws {}
  func currentToken() async throws -> String { "token" }
  func signOut() async {
    await beforeSigningOut?()
    become(.signedOut)
  }

  func runBeforeSigningOut(_ work: @escaping @Sendable () async -> Void) { beforeSigningOut = work }
}

@MainActor
final class Watch {
  static let start = Date(timeIntervalSince1970: 1_780_000_000.123456)

  final class Hands: @unchecked Sendable { var now = Watch.start }

  let database: JournalDatabase
  let server: PretendServer
  let signIn: PretendSignIn
  let store: JournalSyncStore
  let sync: JournalSync
  let clock: Hands

  init(
    server: PretendServer = PretendServer(), state: SignInState = Watch.signedIn("user_1"), path: String = ":memory:",
    clock: Hands = Hands(),
    sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { _ in throw CancellationError() }
  ) throws {
    self.database = JournalDatabase(path: path)
    self.clock = clock
    self.server = server
    self.signIn = PretendSignIn(state)
    try database.open()
    self.store = try JournalSyncStore(database: database, now: { [clock] in clock.now })
    self.sync = JournalSync(
      signIn: signIn, store: store, transport: server,
      userID: 7, now: { [clock] in clock.now }, timeZone: { TimeZone(identifier: "Asia/Kolkata")! },
      sleep: sleep
    )
  }

  nonisolated static func signedIn(_ id: String) -> SignInState {
    .signedIn(SignInAccount(id: id, email: nil))
  }

  func waitUntilUpToDate() async {
    while sync.status != .upToDate {
      await Task.yield()
    }
  }

  @discardableResult
  func log(_ count: Int = 1, strategy: Int? = 3) throws -> [LocalJournalEntry] {
    let first = try database.count()
    let entries = (0 ..< count).map { index in
      LocalJournalEntry(
        createdAt: Self.start.addingTimeInterval(Double(first + index) * 60), userID: 7, curriculumID: 12,
        secondaryCurriculumID: nil, strategyID: strategy, initiatedBy: .self_initiated,
        entryType: .emotion, utcOffsetMinutes: -480
      )
    }
    try entries.forEach(database.insert)
    return entries
  }
}

private func answer(
  accepted: [UUID] = [], rejected: [JournalSyncResponse.Rejection] = [], changes: [JournalChange] = [],
  cursor: Int = 1
) -> JournalSyncResponse {
  JournalSyncResponse(
    journal: UUID(), accepted: accepted, rejected: rejected, changes: changes, cursor: cursor, more: false
  )
}

private func put(_ entry: UUID = UUID(), curriculum: Int = 5) -> JournalChange {
  JournalChange(
    changeID: UUID(), entryID: entry, kind: .put, createdAt: Watch.start, utcOffsetMinutes: 60,
    curriculumID: curriculum, initiatedBy: .scheduled, source: "goblin"
  )
}

@Suite("Journal sync") @MainActor
struct JournalSyncTests {
  @Test("the first sync sends every entry, 200 at a time, and says how many are safe")
  func firstSync() async throws {
    let watch = try Watch()
    try watch.log(512)
    let before = try watch.database.fetchAll()
    try await watch.sync.sync()

    #expect(await watch.server.batches == [0, 200, 200, 112], "asks what is there before it sends anything")
    #expect(await Set(watch.server.log.map(\.entryID)) == Set(before.map(\.id)))
    #expect(watch.sync.status == .upToDate)
    #expect(watch.sync.counts == .init(total: 512, stored: 512))
    #expect(try watch.database.fetchAll() == before)
  }

  @Test("doing it twice changes nothing")
  func twice() async throws {
    let watch = try Watch()
    try watch.log(3)
    try await watch.sync.sync()
    let before = try watch.database.fetchAll()
    try await watch.sync.sync()
    #expect(await watch.server.log.count == 3)
    #expect(await watch.server.batches.last == 0)
    #expect(try watch.database.fetchAll() == before)
  }

  @Test("carries on after an answer is lost, and nothing is doubled")
  func lostAnswer() async throws {
    let watch = try Watch()
    try watch.log(250)
    await watch.server.loseAnswers(1)
    await #expect(throws: URLError.self) { try await watch.sync.sync() }
    #expect(try watch.store.storedCount() == 0)

    try await watch.sync.sync(isAsked: true)
    #expect(await watch.server.log.count == 250)
    #expect(try watch.database.count() == 250)
    #expect(watch.sync.counts == .init(total: 250, stored: 250))
  }

  @Test("keeps trying without a limit, with pauses of up to an hour")
  func pauses() async throws {
    let watch = try Watch()
    try watch.log()
    await watch.server.fail(40)
    var pauses: [Int] = []
    for tries in 1 ... 40 {
      await #expect(throws: URLError.self) { try await watch.sync.sync() }
      let next = try #require(try watch.store.pause()?.until)
      #expect(watch.sync.status == .waiting(until: next, canAsk: true))
      pauses.append(Int(next.timeIntervalSince(watch.clock.now).rounded()))

      watch.clock.now = next.addingTimeInterval(-1)
      try await watch.sync.sync()
      #expect(await watch.server.batches.count == tries, "tried again too early")
      watch.clock.now = next
    }
    #expect(pauses.prefix(4) == [30, 60, 120, 240])
    #expect(pauses.last == 3600)
    try await watch.sync.sync()
    #expect(watch.sync.status == .upToDate)
    #expect(try watch.store.pause() == nil)
  }

  @Test("a refused entry stays, with the reason, and doesn't hold up the others")
  func refused() async throws {
    let watch = try Watch()
    let entries = try watch.log(3)
    await watch.server.refuse(entries[1].id, "unknown_feeling")
    try await watch.sync.sync()
    try await watch.sync.sync()

    #expect(watch.sync.refusals.map(\.id) == [entries[1].id])
    #expect(watch.sync.refusals.first?.reason == "unknown_feeling")
    #expect(try watch.database.count() == 3)
    #expect(watch.sync.status == .upToDate)
    #expect(watch.sync.counts == .init(total: 3, stored: 2))
    #expect(await watch.server.sent == [3])
  }

  @Test("an entry added elsewhere arrives, and isn't sent back")
  func arrives() async throws {
    let watch = try Watch()
    let change = put()
    await watch.server.add(change)
    try await watch.sync.sync()
    let entry = try #require(try watch.database.fetchAll().first)
    #expect(entry.id == change.entryID)
    #expect(entry.curriculumID == 5)
    #expect(entry.utcOffsetMinutes == 60)
    #expect(entry.initiatedBy == .scheduled)
    try await watch.sync.sync()
    #expect(await watch.server.batches.allSatisfy { $0 == 0 })
  }

  @Test("the echo of an entry doesn't touch a strategy only this watch knows")
  func ownStrategy() async throws {
    let watch = try Watch()
    try watch.log(1, strategy: -4)
    try await watch.sync.sync()
    let sent = try #require(await watch.server.log.first)
    #expect(sent.strategyID == nil)
    #expect(try watch.database.fetchAll().first?.strategyID == -4)
  }

  @Test("a correction made elsewhere changes the entry, unless a change to it waits here")
  func corrections() throws {
    let watch = try Watch()
    let entry = try watch.log()[0]
    try watch.store.claim(for: "user_1")
    try watch.store.queueUnsentEntries(now: Watch.start)
    let sent = try watch.store.waitingChanges(limit: 200)
    let correction = answer(changes: [put(entry.id, curriculum: 9)])
    try watch.store.apply(correction, to: [], userID: 7, now: Watch.start)
    #expect(try watch.database.fetch(id: entry.id)?.curriculumID == 12)

    try watch.store.apply(answer(accepted: [entry.id], cursor: 2), to: sent, userID: 7, now: Watch.start)
    try watch.store.apply(correction, to: [], userID: 7, now: Watch.start)
    #expect(try watch.database.fetch(id: entry.id)?.curriculumID == 9)
  }

  @Test("only a delete the server lists hides an entry, and it stays hidden")
  func deletes() async throws {
    let watch = try Watch()
    let entries = try watch.log(2)
    try await watch.sync.sync()
    await watch.server.add(JournalChange(changeID: UUID(), entryID: entries[0].id, kind: .delete))
    await watch.server.add(put(entries[0].id))
    try await watch.sync.sync()

    #expect(try watch.database.fetchAll().map(\.id) == [entries[1].id])
    #expect(try watch.database.count() == 1)
    #expect(try watch.database.fetch(id: entries[0].id) == nil)
    #expect(try watch.database.fetchByDateRange(from: .distantPast, to: .distantFuture).count == 1)
    #expect(try watch.database.fetchByStatus(.pending).count == 1)
    #expect(watch.sync.counts == .init(total: 1, stored: 1))
  }

  @Test("a deleted entry this watch never had doesn't come later")
  func deletedElsewhere() throws {
    let watch = try Watch()
    let id = UUID()
    try watch.store.claim(for: "user_1")
    let gone = JournalChange(changeID: UUID(), entryID: id, kind: .delete)
    try watch.store.apply(answer(changes: [gone, put(id)]), to: [], userID: 7, now: Watch.start)
    #expect(try watch.database.count() == 0)
    try watch.store.startOver()
    try watch.store.apply(answer(changes: [put(id)]), to: [], userID: 7, now: Watch.start)
    #expect(try watch.database.count() == 0)
  }

  @Test("signed out, nothing is sent")
  func signedOut() async throws {
    let account = SignInAccount(id: "user_1", email: nil)
    for state in [SignInState.signedOut, .needsSignIn(account)] {
      let watch = try Watch(state: state)
      try watch.log()
      try await watch.sync.sync(isAsked: true)
      #expect(await watch.server.batches.isEmpty)
      #expect(try watch.store.accountID() == nil)
    }
  }

  @Test("a different account gets nothing, and gives nothing")
  func differentAccount() async throws {
    let watch = try Watch()
    try watch.log()
    try await watch.sync.sync()
    let sent = await watch.server.batches.count
    try watch.log()
    await watch.server.add(put())
    await watch.signIn.become(Watch.signedIn("user_2"))
    try await watch.sync.sync(isAsked: true)
    #expect(watch.sync.status == .differentAccount)
    #expect(await watch.server.batches.count == sent)
    #expect(try watch.database.count() == 2)
  }

  @Test("moves to another account only when the person says so")
  func useThisAccount() async throws {
    let watch = try Watch()
    let entries = try watch.log(3)
    await watch.server.refuse(entries[0].id, "journal_full")
    try await watch.sync.sync()
    let before = try watch.database.fetchAll()

    let other = PretendServer()
    let moved = JournalSync(
      signIn: watch.signIn, store: watch.store, transport: other, userID: 7,
      timeZone: { TimeZone(identifier: "Asia/Kolkata")! }
    )
    await watch.signIn.become(Watch.signedIn("user_2"))
    try await moved.sync(isAsked: true)
    #expect(moved.status == .differentAccount)
    #expect(await other.requests.isEmpty)

    try await moved.startNewJournal()
    #expect(try watch.store.accountID() == "user_2")
    #expect(await other.log.count == 3)
    #expect(moved.counts == .init(total: 3, stored: 3))
    #expect(try watch.database.fetchAll() == before)
  }

  @Test("an account the server never answered for doesn't claim the journal")
  func claims() async throws {
    let watch = try Watch()
    try watch.log()
    await watch.server.fail(1, with: JournalSyncError.notAllowed)
    await #expect(throws: JournalSyncError.self) { try await watch.sync.sync() }
    #expect(try watch.store.accountID() == nil)
    #expect(try watch.store.pause() != nil)

    await watch.signIn.become(Watch.signedIn("user_2"))
    try await watch.sync.sync(isAsked: true)
    #expect(watch.sync.status == .upToDate)
    #expect(try watch.store.accountID() == "user_2")
  }

  @Test("an entry logged while the watch checks for changes goes right after")
  func loggedMeanwhile() async throws {
    let watch = try Watch()
    try watch.log()
    try await watch.sync.sync()
    let isLogged = Flag()
    await watch.server.run { @MainActor in
      if !isLogged.isSet { isLogged.isSet = true; _ = try? watch.log() }
    }
    try await watch.sync.sync()
    #expect(watch.sync.status == .upToDate)
    #expect(await watch.server.sent == [1, 1])
    #expect(watch.sync.counts == .init(total: 2, stored: 2))
  }

  @Test("one person's journal is never offered with another's sign-in")
  func switchedMeanwhile() async throws {
    let watch = try Watch()
    try watch.log(3)
    try await watch.sync.sync()
    let earlier = await watch.server.requests.count
    await watch.server.fail(1, with: JournalSyncError.readAgain)
    let signIn = watch.signIn
    await watch.server.runBeforeFailing { await signIn.become(Watch.signedIn("user_2")) }
    try await watch.sync.sync()
    #expect(await watch.server.requests.count == earlier + 1)
    try await watch.sync.sync()
    #expect(watch.sync.status == .differentAccount)
  }

  @Test("sends fewer at once when the server asks for that")
  func tooMany() async throws {
    let watch = try Watch()
    try watch.log(130)
    await watch.server.take(atMost: 50)
    try await watch.sync.sync()
    #expect(await watch.server.sent == [130, 65, 32, 32, 32, 32, 2])
    #expect(watch.sync.counts == .init(total: 130, stored: 130))
  }

  @Test("tries again by itself when the pause is over", .timeLimit(.minutes(1)))
  func triesAgain() async throws {
    let clock = Watch.Hands()
    let watch = try Watch(clock: clock) { seconds in await MainActor.run { clock.now += seconds } }
    try watch.log()
    await watch.server.fail(3)
    await #expect(throws: URLError.self) { try await watch.sync.sync() }
    await watch.waitUntilUpToDate()
    #expect(await watch.server.requests.count == 5)
    #expect(clock.now.timeIntervalSince(Watch.start).rounded() == 30 + 60 + 120)
  }

  @Test("a journal from the first versions takes an entry without a feeling", arguments: [1, 2, 7])
  func oldJournal(version: Int) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appending(path: "journal.sqlite").path
    try EarlierJournal.create(version: version, at: path)
    let watch = try Watch(path: path)
    let before = try watch.database.fetchAll()
    #expect(before.count == 2)
    var bare = put()
    bare.curriculumID = nil
    await watch.server.add(bare)
    try await watch.sync.sync()

    #expect(watch.sync.status == .upToDate)
    let added = try #require(try watch.database.fetch(id: bare.entryID))
    #expect(added.curriculumID == nil)
    #expect(try watch.database.fetchAll().filter { $0.id != bare.entryID } == before)
    #expect(await watch.server.log.count == 3)
    watch.database.close()
  }

  @Test("a row whose ID can't be read doesn't hold up the others")
  func damagedID() async throws {
    let watch = try Watch()
    try watch.log(2)
    try watch.database.execRaw("UPDATE journal_entry SET id = 'damaged' WHERE created_at = (SELECT min(created_at) FROM journal_entry)")
    try await watch.sync.sync()
    #expect(watch.sync.status == .upToDate)
    #expect(watch.sync.counts == .init(total: 2, stored: 1))
  }

  @Test("an answer that comes after signing out is dropped")
  func signedOutMeanwhile() async throws {
    let watch = try Watch()
    try watch.log()
    await watch.server.add(put())
    let signIn = watch.signIn
    await watch.server.run { await signIn.signOut() }
    try await watch.sync.sync()
    #expect(try watch.database.count() == 1)
    #expect(try watch.store.place() == .init())
    #expect(watch.sync.status == .idle)
  }

  @Test("a server that answers nothing useful isn't asked forever")
  func stuck() async throws {
    let watch = try Watch()
    try watch.log()
    await watch.server.ignoreEverything()
    await #expect(throws: JournalSyncError.self) { try await watch.sync.sync() }
    #expect(await watch.server.batches == [0, 1])
    #expect(try watch.store.waitingCount() == 1)
  }

  @Test("an answer that can't be kept whole isn't kept at all")
  func allOrNothing() throws {
    let watch = try Watch()
    try watch.store.claim(for: "user_1")
    let undated = JournalChange(changeID: UUID(), entryID: UUID(), kind: .put)
    #expect(throws: JournalDatabaseError.self) {
      try watch.store.apply(answer(changes: [put(), undated]), to: [], userID: 7, now: Watch.start)
    }
    #expect(try watch.database.count() == 0)
    #expect(try watch.store.place() == .init())
  }

  @Test("after a restore it reads the journal again, then sends what the backup lacked")
  func restored() async throws {
    let watch = try Watch()
    try watch.log(5)
    try await watch.sync.sync()
    await watch.server.restore(first: 2)
    try watch.log(1)
    let before = try watch.database.fetchAll()
    let earlier = await watch.server.requests.count
    try await watch.sync.sync()

    let requests = await watch.server.requests.dropFirst(earlier)
    #expect(requests.map(\.changes.count) == [1, 0, 4], "refused, read again, sent the rest")
    #expect(requests.dropFirst().first?.journal == nil)
    #expect(await Set(watch.server.log.map(\.entryID)) == Set(before.map(\.id)))
    #expect(await watch.server.log.count == 6)
    #expect(try watch.database.fetchAll() == before)
    #expect(watch.sync.counts == .init(total: 6, stored: 6))
  }

  @Test("a server that always says to read again isn't asked forever")
  func alwaysReadAgain() async throws {
    let watch = try Watch()
    await watch.server.fail(9, with: JournalSyncError.readAgain)
    await #expect(throws: JournalSyncError.readAgain) { try await watch.sync.sync() }
    #expect(await watch.server.batches.count == 2)
  }

  @Test("after the journal is erased elsewhere, nothing is sent until the person says so")
  func erased() async throws {
    let watch = try Watch()
    try watch.log(3)
    try await watch.sync.sync()
    await watch.server.erase()
    try watch.log(1)
    await #expect(throws: JournalSyncError.gone) { try await watch.sync.sync() }
    #expect(watch.sync.status == .gone)

    let asked = await watch.server.requests.count
    try await watch.sync.sync(isAsked: true)
    #expect(watch.sync.status == .gone)
    #expect(await watch.server.requests.count == asked)
    #expect(await watch.server.log.isEmpty)
    #expect(try watch.database.count() == 4)

    try await watch.sync.startNewJournal()
    #expect(await watch.server.log.count == 4)
    #expect(watch.sync.counts == .init(total: 4, stored: 4))
  }

  @Test("waits as long as the server asks, even when someone asks for a sync")
  func serverPause() async throws {
    let watch = try Watch()
    await watch.server.fail(1, with: JournalSyncError.unavailable(retryAfter: 7200))
    await #expect(throws: JournalSyncError.self) { try await watch.sync.sync() }
    watch.clock.now += 7199
    try await watch.sync.sync(isAsked: true)
    #expect(await watch.server.requests.count == 1)
    watch.clock.now += 1
    try await watch.sync.sync()
    #expect(watch.sync.status == .upToDate)
  }

  @Test("a sign-in the server doesn't accept is said, and everything stays")
  func notAllowed() async throws {
    let watch = try Watch()
    try watch.log()
    await watch.server.fail(1, with: JournalSyncError.notAllowed)
    await #expect(throws: JournalSyncError.notAllowed) { try await watch.sync.sync() }
    try await watch.sync.sync()
    #expect(watch.sync.status == .notAllowed, "still says so when the app comes forward")
    #expect(await watch.server.requests.count == 1)
    #expect(try watch.database.count() == 1)
  }

  @Test("only what the server lists back counts as safe")
  func listed() throws {
    let watch = try Watch()
    let entry = try watch.log()[0]
    try watch.store.claim(for: "user_1")
    try watch.store.queueUnsentEntries(now: Watch.start)
    let sent = try watch.store.waitingChanges(limit: 200)
    try watch.store.apply(answer(accepted: [entry.id]), to: sent, userID: 7, now: Watch.start)
    #expect(try watch.store.storedCount() == 0)
    #expect(try watch.store.waitingCount() == 0)
    try watch.store.apply(answer(changes: sent, cursor: 2), to: [], userID: 7, now: Watch.start)
    #expect(try watch.store.storedCount() == 1)
  }

  @Test("logging syncs when signed in, and asks nothing of the network when signed out")
  func logging() async throws {
    #expect(SyncSettings(persistence: OldUploadOn(), isReplaced: false).cloudSyncEnabled)
    let settings = SyncSettings(persistence: OldUploadOn(), isReplaced: true)
    for isSignedIn in [true, false] {
      let watch = try Watch(state: isSignedIn ? Watch.signedIn("user_1") : .signedOut)
      let client = try JournalClient(
        apiClient: NoOldUpload(), repository: JournalRepository(database: watch.database), syncSettings: settings,
        userDefaults: #require(UserDefaults(suiteName: "JournalSyncTests"))
      )
      var saves = 0
      client.didSave = { saves += 1 }
      try await client.submit(curriculumID: 4, secondaryCurriculumID: nil, strategyID: nil)
      #expect(saves == 1)
      try await watch.sync.sync(isAsked: true)
      #expect(await watch.server.log.count == (isSignedIn ? 1 : 0))
      #expect(await watch.server.requests.isEmpty == !isSignedIn)
    }
  }

  @Test("syncs after signing in", .timeLimit(.minutes(1)))
  func signingIn() async throws {
    let watch = try Watch(state: .signedOut)
    watch.sync.start(isConnected: Empty())
    await watch.signIn.waitForListener()
    await watch.signIn.become(Watch.signedIn("user_1"))
    await watch.waitUntilUpToDate()
    #expect(await watch.server.requests.count == 1)
  }

  @Test("syncs at launch", .timeLimit(.minutes(1)))
  func launch() async throws {
    let watch = try Watch()
    watch.sync.start(isConnected: Empty())
    await watch.waitUntilUpToDate()
    #expect(await watch.server.requests.count == 1)
  }

  @Test("a pause ends when the network comes back, and not at launch", .timeLimit(.minutes(1)))
  func networkReturns() async throws {
    let watch = try Watch()
    await watch.server.fail(1)
    await #expect(throws: URLError.self) { try await watch.sync.sync() }

    let network = CurrentValueSubject<Bool, Never>(false)
    watch.sync.start(isConnected: network)
    network.send(true)
    network.send(true)
    for _ in 1 ... 200 {
      await Task.yield()
    }
    #expect(await watch.server.requests.count == 1)

    network.send(false)
    network.send(true)
    await watch.waitUntilUpToDate()
    #expect(await watch.server.requests.count == 2)
  }

  @Test("says how many are safe, and nothing that isn't so")
  func words() {
    let say = JournalSyncSection.summary
    #expect(say(.upToDate, .init(total: 512, stored: 512)) == "All 512 entries are safe in your account.")
    #expect(say(.upToDate, .init(total: 512, stored: 510)) == "510 of 512 entries are safe in your account.")
    #expect(say(.sending, .init(total: 512, stored: 200)) == "Sending: 200 of 512 entries.")
    #expect(!say(.gone, .init(total: 4, stored: 4)).contains("safe"))
    #expect(!say(.differentAccount, .init(total: 4, stored: 4)).contains("safe"))
  }

  @Test("two watches end up the same, whatever gets lost on the way", arguments: 1 ... 20)
  func twoWatches(seed: UInt64) async throws {
    var dice = Dice(state: seed)
    let server = PretendServer()
    let watches = try [Watch(server: server), Watch(server: server)]
    for _ in 1 ... 30 {
      let watch = watches[Int.random(in: 0 ... 1, using: &dice)]
      switch Int.random(in: 0 ... 3, using: &dice) {
      case 0, 1: try watch.log(Int.random(in: 1 ... 5, using: &dice))
      case 2: await server.loseAnswers(1)
      default: try? await watch.sync.sync(isAsked: true)
      }
    }
    await server.loseAnswers(0)
    for watch in watches + watches {
      try await watch.sync.sync(isAsked: true)
    }

    let journals = try watches.map { try Set($0.database.fetchAll().map(\.id)) }
    #expect(journals[0] == journals[1])
    #expect(await Set(server.log.map(\.entryID)) == journals[0])
    #expect(await server.log.count == journals[0].count)
  }
}

@MainActor
private final class Flag { var isSet = false }

/// The old upload, which must stay unused.
private struct NoOldUpload: APIClientProtocol {
  func get<T: Decodable>(_ path: String) async throws -> T {
    Issue.record("asked the old server for \(path)")
    throw URLError(.cancelled)
  }

  func post<Response: Decodable>(_ path: String, body _: some Encodable) async throws -> Response {
    Issue.record("sent to the old server at \(path)")
    throw URLError(.cancelled)
  }
}

/// Someone who had turned on the old upload.
private struct OldUploadOn: SyncSettingsPersisting {
  func bool(forKey _: String) -> Bool { true }
  func set(_: Bool, forKey _: String) {}
  func double(forKey _: String) -> Double { 0 }
  func set(_: Double, forKey _: String) {}
  func removeObject(forKey _: String) {}
}

/// The same numbers every time for the same seed.
struct Dice: RandomNumberGenerator {
  var state: UInt64
  mutating func next() -> UInt64 {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return state ^ (state >> 29)
  }
}
