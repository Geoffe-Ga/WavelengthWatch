import Foundation
import Testing
@testable import WavelengthWatch_Watch_App

/// A server that keeps changes in memory, following the rules in #501.
private actor PretendServer: JournalSyncTransport {
  private(set) var log: [JournalChange] = []
  private(set) var batches: [Int] = []
  private var seen: Set<UUID> = []
  private var failures = 0
  private var lostAnswers = 0
  private var refused: [UUID: String] = [:]
  private var ignoresEverything = false
  private var beforeAnswer: (@Sendable () async -> Void)?

  func fail(_ times: Int) { failures = times }
  func loseAnswers(_ times: Int) { lostAnswers = times }
  func refuse(_ id: UUID, _ reason: String) { refused[id] = reason }
  func ignoreEverything() { ignoresEverything = true }
  func run(beforeAnswer work: @escaping @Sendable () async -> Void) { beforeAnswer = work }
  func add(_ change: JournalChange) { log.append(change) }

  func exchange(_ request: JournalSyncRequest, token: String) async throws -> JournalSyncResponse {
    #expect(token == "token")
    batches.append(request.changes.count)
    if failures > 0 { failures -= 1; throw URLError(.notConnectedToInternet) }
    if ignoresEverything {
      return JournalSyncResponse(accepted: [], rejected: [], changes: [], cursor: request.cursor, more: false)
    }
    var accepted: [UUID] = [], rejected: [JournalSyncResponse.Rejection] = []
    for change in request.changes {
      if let reason = refused[change.entryID] {
        rejected.append(.init(changeID: change.changeID, reason: reason))
        continue
      }
      accepted.append(change.changeID)
      if seen.insert(change.changeID).inserted { log.append(change) }
    }
    if lostAnswers > 0 { lostAnswers -= 1; throw URLError(.timedOut) }
    await beforeAnswer?()
    let news = Array(log.dropFirst(request.cursor).prefix(200))
    let cursor = request.cursor + news.count
    return JournalSyncResponse(
      accepted: accepted, rejected: rejected, changes: news, cursor: cursor, more: cursor < log.count
    )
  }
}

private actor PretendSignIn: SignIn {
  var state: SignInState
  init(_ state: SignInState) { self.state = state }
  func become(_ state: SignInState) { self.state = state }
  func states() -> AsyncStream<SignInState> { AsyncStream { $0.finish() } }
  func start() async throws {}
  func currentToken() async throws -> String { "token" }
  func signOut() async { state = .signedOut }
}

@MainActor
private final class Watch {
  static let start = Date(timeIntervalSince1970: 1_780_000_000.123456)

  final class Hands { var now = Watch.start }

  let database = JournalDatabase(path: ":memory:")
  let server: PretendServer
  let signIn: PretendSignIn
  let store: JournalSyncStore
  let sync: JournalSync
  let clock = Hands()

  init(server: PretendServer = PretendServer(), state: SignInState = Watch.signedIn("user_1")) throws {
    self.server = server
    self.signIn = PretendSignIn(state)
    try database.open()
    self.store = try JournalSyncStore(database: database)
    self.sync = JournalSync(
      signIn: signIn, store: store, transport: server, entryCount: database.count,
      userID: 7, now: { [clock] in clock.now }
    )
  }

  nonisolated static func signedIn(_ id: String) -> SignInState {
    .signedIn(SignInAccount(id: id, email: nil))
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

    #expect(await watch.server.batches.prefix(3) == [200, 200, 112])
    #expect(await Set(watch.server.log.map(\.entryID)) == Set(before.map(\.id)))
    #expect(watch.sync.status == .upToDate(stored: 512))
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
    #expect(watch.sync.status == .upToDate(stored: 250))
  }

  @Test("keeps trying without a limit, with pauses of up to an hour")
  func pauses() async throws {
    let watch = try Watch()
    try watch.log()
    await watch.server.fail(40)
    var pauses: [Int] = []
    for tries in 1 ... 40 {
      await #expect(throws: URLError.self) { try await watch.sync.sync() }
      let next = try #require(try watch.store.nextTry())
      #expect(watch.sync.status == .waiting(until: next))
      pauses.append(Int(next.timeIntervalSince(watch.clock.now).rounded()))

      watch.clock.now = next.addingTimeInterval(-1)
      try await watch.sync.sync()
      #expect(await watch.server.batches.count == tries, "tried again too early")
      watch.clock.now = next
    }
    #expect(pauses.prefix(4) == [30, 60, 120, 240])
    #expect(pauses.last == 3600)
    try await watch.sync.sync()
    #expect(watch.sync.status == .upToDate(stored: 1))
  }

  @Test("a refused entry stays, with the reason, and doesn't hold up the others")
  func refused() async throws {
    let watch = try Watch()
    let entries = try watch.log(3)
    await watch.server.refuse(entries[1].id, "unknown feeling")
    try await watch.sync.sync()
    try await watch.sync.sync()

    #expect(try watch.store.rejections() == [entries[1].id: "unknown feeling"])
    #expect(try watch.database.count() == 3)
    #expect(watch.sync.status == .upToDate(stored: 2))
    #expect(await watch.server.batches.last == 0)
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
    let correction = JournalSyncResponse(
      accepted: [], rejected: [], changes: [put(entry.id, curriculum: 9)], cursor: 1, more: false
    )
    try watch.store.apply(correction, userID: 7, now: Watch.start)
    #expect(try watch.database.fetch(id: entry.id)?.curriculumID == 12)

    let accepted = JournalSyncResponse(accepted: [entry.id], rejected: [], changes: [], cursor: 2, more: false)
    try watch.store.apply(accepted, userID: 7, now: Watch.start)
    try watch.store.apply(correction, userID: 7, now: Watch.start)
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
    #expect(watch.sync.status == .upToDate(stored: 1))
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

  @Test("an answer that comes after signing out is dropped")
  func signedOutMeanwhile() async throws {
    let watch = try Watch()
    try watch.log()
    await watch.server.add(put())
    let signIn = watch.signIn
    await watch.server.run { await signIn.signOut() }
    try await watch.sync.sync()
    #expect(try watch.database.count() == 1)
    #expect(try watch.store.cursor() == 0)
    #expect(watch.sync.status == .idle)
  }

  @Test("a server that answers nothing useful isn't asked forever")
  func stuck() async throws {
    let watch = try Watch()
    try watch.log()
    await watch.server.ignoreEverything()
    try await watch.sync.sync()
    #expect(await watch.server.batches == [1])
    #expect(try watch.store.waitingCount() == 1)
  }

  @Test("an answer that can't be kept whole isn't kept at all")
  func allOrNothing() throws {
    let watch = try Watch()
    try watch.store.claim(for: "user_1")
    let undated = JournalChange(changeID: UUID(), entryID: UUID(), kind: .put)
    let response = JournalSyncResponse(accepted: [], rejected: [], changes: [put(), undated], cursor: 2, more: false)
    #expect(throws: JournalDatabaseError.self) {
      try watch.store.apply(response, userID: 7, now: Watch.start)
    }
    #expect(try watch.database.count() == 0)
    #expect(try watch.store.cursor() == 0)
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

/// The same numbers every time for the same seed.
private struct Dice: RandomNumberGenerator {
  var state: UInt64
  mutating func next() -> UInt64 {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return state ^ (state >> 29)
  }
}
