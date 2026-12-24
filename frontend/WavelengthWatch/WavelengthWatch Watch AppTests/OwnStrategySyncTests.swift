import Foundation
import Testing
@testable import WavelengthWatch_Watch_App

/// The strategies someone added, following "Strategies someone added" in
/// `backend/docs/journal-sync.md`.
@Suite("Own strategy sync") @MainActor
struct OwnStrategySyncTests {
  /// Adds one as the app does.
  @discardableResult
  private func add(_ name: String, to watch: Watch, phase: Int = 2) throws -> CustomStrategy {
    let own = shelf(of: watch)
    try own.save(.init(id: nil, name: name, color: "Green", phaseID: phase), builtInNames: [])
    return try #require(own.strategies.first { $0.name == name })
  }

  private func shelf(of watch: Watch) -> CustomStrategyStore {
    CustomStrategyStore(
      repository: JournalRepository(database: watch.database),
      userDefaults: UserDefaults(suiteName: "OwnStrategySyncTests")!, dateProvider: { [clock = watch.clock] in clock.now }
    )
  }

  private func names(_ watch: Watch) throws -> Set<String> {
    try Set(watch.database.fetchCustomStrategies().filter { !$0.isArchived }.map(\.name))
  }

  /// The name of the strategy each entry on a watch used.
  private func used(_ watch: Watch) throws -> [UUID: String] {
    let own = try Dictionary(uniqueKeysWithValues: watch.database.fetchCustomStrategies().map { ($0.id, $0.name) })
    return try Dictionary(uniqueKeysWithValues: watch.database.fetchAll().compactMap { entry in
      entry.strategyID.flatMap { own[$0] }.map { (entry.id, $0) }
    })
  }

  private func record(
    _ name: String, id: UUID = UUID(), number: Int? = nil, changedAt: Date = Watch.start, isArchived: Bool = false
  ) -> OwnStrategyRecord {
    OwnStrategyRecord(
      ownStrategyID: id, strategyID: number, name: name, color: "Blue", phaseID: 3,
      createdAt: Watch.start, changedAt: changedAt, isArchived: isArchived
    )
  }

  private func put(_ entry: UUID = UUID(), own: UUID?, source: String = "watch") -> JournalChange {
    JournalChange(
      changeID: UUID(), entryID: entry, kind: .put, createdAt: Watch.start, utcOffsetMinutes: 60,
      curriculumID: 5, ownStrategyID: own, initiatedBy: .self_initiated, source: source
    )
  }

  // MARK: - Both ways

  @Test("two watches that used the same number never mix theirs up")
  func sameNumber() async throws {
    let server = PretendServer()
    let (one, two) = try (Watch(server: server), Watch(server: server))
    let (walk, call) = try (add("Dog walk", to: one), add("Call Sam", to: two))
    #expect(walk.id == -1 && call.id == -1)
    let walked = try one.log(1, strategy: -1)[0]
    let called = try two.log(1, strategy: -1)[0]
    for watch in [one, two, one] {
      try await watch.sync.sync()
    }

    for watch in [one, two] {
      #expect(try names(watch) == ["Dog walk", "Call Sam"])
      #expect(try used(watch) == [walked.id: "Dog walk", called.id: "Call Sam"])
    }
    let log = await server.log
    #expect(log.allSatisfy { $0.strategyID == nil })
    #expect(Set(log.map(\.ownStrategyID)) == [walk.uuid, call.uuid])
  }

  @Test("a new watch gets the strategies and the entries that used them")
  func newWatch() async throws {
    let old = try Watch()
    try add("Dog walk", to: old)
    let entries = try old.log(450, strategy: -1)
    try await old.sync.sync()
    let new = try Watch(server: old.server)
    let earlier = await old.server.requests.count
    try await new.sync.sync()

    #expect(try used(new).count == entries.count)
    let asked = await old.server.requests.dropFirst(earlier).map { $0.strategies?.count }
    #expect(asked == [0, nil, nil], "asks once, and not again while there is more to read")
  }

  @Test("an own strategy goes out before the entry that names it, or with it")
  func together() async throws {
    let watch = try Watch()
    try add("Dog walk", to: watch)
    try watch.log(1, strategy: -1)
    try await watch.sync.sync()
    let requests = await watch.server.requests
    #expect(requests.map { $0.strategies?.count } == [0, 1])
    #expect(requests.map(\.changes.count) == [0, 1])
    try await watch.sync.sync()
    #expect(await watch.server.requests.last?.strategies == [], "sent once")
  }

  // MARK: - Changes

  @Test("a new name arrives everywhere, and the latest one shows")
  func renamed() async throws {
    let server = PretendServer()
    let (one, two) = try (Watch(server: server), Watch(server: server))
    let walk = try add("Dog walk", to: one)
    try one.log(1, strategy: -1)
    for watch in [one, two] {
      try await watch.sync.sync()
    }
    let there = try #require(try two.database.fetchCustomStrategies().first)
    two.clock.now += 60
    try shelf(of: two).save(.init(id: there.id, name: "Long walk", color: "Red", phaseID: 4), builtInNames: [])
    one.clock.now += 30
    try shelf(of: one).save(.init(id: walk.id, name: "Short walk", color: "Red", phaseID: 4), builtInNames: [])
    for watch in [two, one, two] {
      try await watch.sync.sync()
    }

    for watch in [one, two] {
      let own = try watch.database.fetchCustomStrategies()
      #expect(own.map(\.name) == ["Long walk"])
      #expect(own.map(\.color) == ["Red"])
      #expect(own.map(\.uuid) == [walk.uuid])
      #expect(try Array(used(watch).values) == ["Long walk"])
    }
  }

  @Test("a change counts as later than the one it replaces, even with a slow clock")
  func slowClock() async throws {
    let watch = try Watch()
    let id = UUID()
    let ahead = Watch.start.addingTimeInterval(3600)
    await watch.server.add(record("Dog walk", id: id, changedAt: ahead))
    try await watch.sync.sync()
    try shelf(of: watch).save(.init(id: -1, name: "Long walk", color: "Blue", phaseID: 3), builtInNames: [])
    try await watch.sync.sync()
    let there = try #require(await watch.server.strategies.first)
    #expect(there.name == "Long walk")
    #expect(there.changedAt > ahead && there.changedAt < ahead.addingTimeInterval(1))
    #expect(try names(watch) == ["Long walk"])
  }

  @Test("a removed one is sent as archived, used or not, and past entries keep its name")
  func removed() async throws {
    let server = PretendServer()
    let (one, two) = try (Watch(server: server), Watch(server: server))
    try add("Dog walk", to: one)
    try add("Never used", to: one)
    let entry = try one.log(1, strategy: -1)[0]
    for watch in [one, two] {
      try await watch.sync.sync()
    }
    one.clock.now += 60
    for own in try one.database.fetchCustomStrategies() {
      try shelf(of: one).remove(id: own.id)
    }
    for watch in [one, two] {
      try await watch.sync.sync()
      #expect(try names(watch).isEmpty)
      #expect(try used(watch) == [entry.id: "Dog walk"])
    }
    #expect(await server.strategies.allSatisfy(\.isArchived))
    #expect(await server.strategies.count == 2)
  }

  @Test("one that was archived elsewhere while it was being edited comes back as a new one")
  func editedAfterArchiving() throws {
    let watch = try Watch()
    let walk = try add("Dog walk", to: watch)
    try watch.log(1, strategy: -1)
    try shelf(of: watch).remove(id: walk.id)
    try shelf(of: watch).save(.init(id: walk.id, name: "Long walk", color: "Blue", phaseID: 3), builtInNames: [])
    let own = try watch.database.fetchCustomStrategies()
    #expect(own.first { $0.id == walk.id }?.isArchived == true)
    #expect(own.first { $0.name == "Long walk" }?.uuid != walk.uuid)
  }

  @Test("a change made while the answer is on its way still waits, and goes next")
  func changedMeanwhile() async throws {
    let watch = try Watch()
    let walk = try add("Dog walk", to: watch)
    let own = shelf(of: watch)
    let hasChanged = Flag()
    await watch.server.run { @MainActor in
      guard !hasChanged.isSet, await !watch.server.strategies.isEmpty else { return }
      hasChanged.isSet = true
      try? own.save(.init(id: walk.id, name: "Long walk", color: "Green", phaseID: 2), builtInNames: [])
    }
    try await watch.sync.sync()
    #expect(await watch.server.strategies.map(\.name) == ["Long walk"])
    #expect(try names(watch) == ["Long walk"])
    #expect(watch.sync.status == .upToDate)
  }

  @Test("sending again after a lost answer does no harm")
  func lostAnswer() async throws {
    let watch = try Watch()
    let walk = try add("Dog walk", to: watch)
    try await watch.sync.sync()
    try shelf(of: watch).save(.init(id: walk.id, name: "Long walk", color: "Green", phaseID: 2), builtInNames: [])
    await watch.server.loseAnswers(1)
    await #expect(throws: URLError.self) { try await watch.sync.sync() }
    #expect(try names(watch) == ["Long walk"])
    try await watch.sync.sync(isAsked: true)
    #expect(await watch.server.strategies.map(\.name) == ["Long walk"])
    #expect(await watch.server.requests.last?.strategies?.count == 1)
  }

  // MARK: - Built-in ones that were kept

  @Test("one that used to be built in is matched by its number, and entries name it by that")
  func retired() async throws {
    let server = PretendServer()
    let (one, two) = try (Watch(server: server), Watch(server: server))
    for watch in [one, two] {
      try watch.database.saveCustomStrategy(CustomStrategy(
        id: 41, uuid: UUID(), name: "I Belong Here Ritual", color: "Purple", phaseID: 1, createdAt: Watch.start
      ))
      try watch.log(1, strategy: 41)
      try await watch.sync.sync()
    }
    try await one.sync.sync()
    let new = try Watch(server: server)
    try await new.sync.sync()

    #expect(await server.strategies.map(\.strategyID) == [41])
    #expect(await server.log.allSatisfy { $0.strategyID == 41 && $0.ownStrategyID == nil })
    for watch in [one, two, new] {
      #expect(try watch.database.fetchCustomStrategies().map(\.id) == [41])
      #expect(try watch.database.fetchAll().map(\.strategyID) == [41, 41])
    }
  }

  // MARK: - After a restore, and in a new journal

  @Test("after a restore all of them wait again, archived ones too, before the old list comes back")
  func restored() async throws {
    let watch = try Watch()
    let walk = try add("Dog walk", to: watch)
    try add("Call Sam", to: watch)
    let entry = try watch.log(1, strategy: -1)[0]
    try await watch.sync.sync()
    let old = await watch.server.strategies.filter { $0.name == "Dog walk" }
    watch.clock.now += 60
    try shelf(of: watch).save(.init(id: walk.id, name: "Long walk", color: "Green", phaseID: 2), builtInNames: [])
    try shelf(of: watch).remove(id: -2)
    try await watch.sync.sync()

    await watch.server.restore(first: 0, strategies: old)
    let earlier = await watch.server.requests.count
    try await watch.sync.sync()
    let requests = await watch.server.requests.dropFirst(earlier)
    #expect(requests.map { $0.strategies?.count } == [0, 0, 2], "refused, read again, sent all of them")
    let there = await watch.server.strategies
    #expect(Set(there.map(\.name)) == ["Long walk", "Call Sam"])
    #expect(there.first { $0.name == "Call Sam" }?.isArchived == true)
    #expect(try names(watch) == ["Long walk"])
    #expect(try used(watch) == [entry.id: "Long walk"])
  }

  @Test("an entry the backup has without its strategy gets it again")
  func restoredWithoutStrategy() async throws {
    let watch = try Watch()
    try add("Dog walk", to: watch)
    let entry = try watch.log(1, strategy: -1)[0]
    try await watch.sync.sync()
    await watch.server.restore(first: 0)
    await watch.server.add(put(entry.id, own: nil))
    try await watch.sync.sync()
    #expect(try used(watch) == [entry.id: "Dog walk"])
    #expect(await watch.server.log.last?.ownStrategyID != nil)
  }

  @Test("a new journal gets all of them, with what the last one refused")
  func newJournal() async throws {
    let watch = try Watch()
    let walk = try add("Dog walk", to: watch)
    try add("Call Sam", to: watch)
    try watch.log(1, strategy: -1)
    await watch.server.refuse(walk.uuid, "bad_name")
    try await watch.sync.sync()
    #expect(watch.sync.refusedStrategies.map(\.name) == ["Dog walk"])
    #expect(watch.sync.refusedStrategies.map(\.reason) == ["bad_name"])
    #expect(watch.sync.status == .upToDate)
    #expect(try names(watch) == ["Dog walk", "Call Sam"], "the list from the server doesn't take it away")
    try await watch.sync.sync()
    #expect(await watch.server.requests.last?.strategies == [], "not sent again as it is")

    await watch.server.erase()
    await watch.server.refuse(UUID(), "")
    await #expect(throws: JournalSyncError.gone) { try await watch.sync.sync() }
    await watch.server.takeAll()
    try await watch.sync.startNewJournal()
    #expect(await Set(watch.server.strategies.map(\.name)) == ["Dog walk", "Call Sam"])
    #expect(watch.sync.refusedStrategies.isEmpty)
  }

  @Test("changing a refused one sends it again")
  func refusedThenChanged() async throws {
    let watch = try Watch()
    let walk = try add("Dog walk", to: watch)
    await watch.server.refuse(walk.uuid, "bad_name")
    try await watch.sync.sync()
    await watch.server.takeAll()
    try shelf(of: watch).save(.init(id: walk.id, name: "Long walk", color: "Green", phaseID: 2), builtInNames: [])
    try await watch.sync.sync()
    #expect(await watch.server.strategies.map(\.name) == ["Long walk"])
    #expect(watch.sync.refusedStrategies.isEmpty)
  }

  @Test("a refused change stays as typed, until the strategy is removed elsewhere")
  func refusedChange() async throws {
    let server = PretendServer()
    let (one, two) = try (Watch(server: server), Watch(server: server))
    let walk = try add("Dog walk", to: one)
    for watch in [one, two] {
      try await watch.sync.sync()
    }
    one.clock.now += 60
    try shelf(of: one).save(.init(id: walk.id, name: "Long walk", color: "Green", phaseID: 2), builtInNames: [])
    await server.refuse(walk.uuid, "bad_name")
    for _ in 1 ... 2 {
      try await one.sync.sync(isAsked: true)
      #expect(try names(one) == ["Long walk"])
      #expect(one.sync.refusedStrategies.map(\.name) == ["Long walk"])
    }

    await server.takeAll()
    two.clock.now += 120
    try shelf(of: two).remove(id: -1)
    try await two.sync.sync(isAsked: true)
    try await one.sync.sync(isAsked: true)
    #expect(try names(one).isEmpty)
    #expect(one.sync.refusedStrategies.isEmpty)
  }

  @Test("two with the same name from two watches can each get another color, but not be made alike by hand")
  func sameName() async throws {
    let server = PretendServer()
    let (one, two) = try (Watch(server: server), Watch(server: server))
    for watch in [one, two, one] {
      if try names(watch).isEmpty { try add("Dog walk", to: watch) }
      try await watch.sync.sync(isAsked: true)
    }
    let own = shelf(of: one)
    #expect(own.active.count == 2)
    try own.save(.init(id: -1, name: "Dog walk", color: "Red", phaseID: 2), builtInNames: [])
    #expect(own.active.first { $0.id == -1 }?.color == "Red")
    #expect(throws: CustomStrategyError.alreadyInPhase) {
      try own.save(.init(id: nil, name: "dog walk", color: "Red", phaseID: 2), builtInNames: [])
    }
    try own.save(.init(id: -1, name: "Call Sam", color: "Red", phaseID: 2), builtInNames: [])
    #expect(throws: CustomStrategyError.alreadyInPhase) {
      try own.save(.init(id: -1, name: "Dog walk", color: "Red", phaseID: 2), builtInNames: [])
    }
  }

  @Test("one the server lost without saying so goes again, and isn't lost here")
  func missing() async throws {
    let watch = try Watch()
    try add("Dog walk", to: watch)
    try await watch.sync.sync()
    await watch.server.forgetStrategies()
    try await watch.sync.sync()
    #expect(await watch.server.strategies.map(\.name) == ["Dog walk"])
    #expect(try names(watch) == ["Dog walk"])
  }

  @Test("after an erase, strategies alone aren't sent to a new journal without asking")
  func erasedWithOnlyStrategies() async throws {
    let watch = try Watch()
    try add("Dog walk", to: watch)
    try await watch.sync.sync()
    await watch.server.erase()
    #expect(try watch.sync.journalWasErased(from: "user_1") == nil)
    try await watch.sync.sync(isAsked: true)
    #expect(watch.sync.status == .gone)
    #expect(await watch.server.strategies.isEmpty)
    try await watch.sync.startNewJournal()
    #expect(await watch.server.strategies.count == 1)
  }

  // MARK: - What went out before

  /// A journal as the version before this one left it: entries that went out
  /// without their own strategy.
  private func sentBefore(_ watch: Watch, stored: Int, waiting: Int) async throws -> [LocalJournalEntry] {
    let entries = try watch.log(stored + waiting, strategy: -1)
    try watch.store.queueUnsentEntries(now: Watch.start)
    let journal = await watch.server.open()
    for entry in entries {
      await watch.server.add(JournalChange(
        changeID: entry.id, entryID: entry.id, kind: .put, createdAt: entry.createdAt, curriculumID: 12,
        initiatedBy: .self_initiated, source: "watch"
      ))
    }
    for entry in entries.prefix(stored) {
      try watch.database.execRaw("""
        DELETE FROM pending_change WHERE entry_id = '\(entry.id.uuidString)';
        INSERT INTO stored_entry (entry_id, is_listed) VALUES ('\(entry.id.uuidString)', 1);
      """)
    }
    try watch.database.execRaw("""
      UPDATE sync_state SET account_id = 'user_1', journal_id = '\(journal.uuidString)', cursor = \(stored),
        has_read_all = 1, has_corrected = 0
    """)
    return entries
  }

  @Test("entries that went out without their own strategy get it, once, with a new change")
  func corrects() async throws {
    let watch = try Watch()
    let walk = try add("Dog walk", to: watch)
    try watch.log(1, strategy: 3)
    let entries = try await sentBefore(watch, stored: 2, waiting: 1)
    let before = try watch.database.fetchAll()
    try await watch.sync.sync()

    let log = await watch.server.log
    for entry in entries {
      let changes = log.filter { $0.entryID == entry.id }
      #expect(changes.map(\.ownStrategyID) == [nil, walk.uuid])
      #expect(Set(changes.map(\.changeID)).count == 2)
      #expect(changes.last?.curriculumID == 12)
      #expect(changes.last?.initiatedBy == .self_initiated)
    }
    #expect(log.count == 7, "the entry with a built-in strategy goes once")
    #expect(try watch.database.fetchAll() == before)

    let new = try Watch(server: watch.server)
    try await new.sync.sync()
    #expect(try used(new).count == 3)
    try await watch.sync.sync()
    #expect(await watch.server.log.count == 7)
  }

  @Test("a correction keeps what the goblin changed in the meantime")
  func correctsAfterReading() async throws {
    let watch = try Watch()
    let walk = try add("Dog walk", to: watch)
    let entry = try await sentBefore(watch, stored: 1, waiting: 0)[0]
    await watch.server.add(JournalChange(
      changeID: UUID(), entryID: entry.id, kind: .put, createdAt: entry.createdAt, curriculumID: 9,
      initiatedBy: .self_initiated, source: "goblin"
    ))
    try await watch.sync.sync()
    let last = try #require(await watch.server.log.last)
    #expect(last.curriculumID == 9)
    #expect(last.ownStrategyID == walk.uuid)
    #expect(try used(watch) == [entry.id: "Dog walk"])
  }

  @Test("later, a correction that takes the strategy away does")
  func takenAway() async throws {
    let watch = try Watch()
    try add("Dog walk", to: watch)
    let entry = try watch.log(1, strategy: -1)[0]
    try await watch.sync.sync()
    await watch.server.add(put(entry.id, own: nil, source: "goblin"))
    try await watch.sync.sync()
    #expect(try watch.database.fetch(id: entry.id)?.strategyID == nil)
    #expect(await watch.server.log.count == 2)
  }

  // MARK: - Out of order

  @Test("an entry that names a strategy this watch hasn't heard of gets it later")
  func unknownYet() async throws {
    let watch = try Watch()
    let id = UUID()
    let change = put(own: id)
    await watch.server.add(change)
    try await watch.sync.sync()
    #expect(try watch.database.fetch(id: change.entryID)?.strategyID == nil)

    // It still says so if it has to be sent again.
    await watch.server.restore(first: 0)
    try await watch.sync.sync()
    #expect(await watch.server.log.map(\.ownStrategyID) == [id])

    await watch.server.add(record("Dog walk", id: id))
    try await watch.sync.sync()
    #expect(try used(watch) == [change.entryID: "Dog walk"])
  }

  @Test("a new one never takes a number that an entry still uses")
  func freeNumber() async throws {
    let watch = try Watch()
    let entry = try watch.log(1, strategy: -7)[0]
    await watch.server.add(record("Dog walk"))
    try await watch.sync.sync()
    #expect(try watch.database.fetchCustomStrategies().map(\.id) == [-8])
    #expect(try watch.database.fetch(id: entry.id)?.strategyID == -7)
  }

  @Test("more than 500 go in parts, and those there is no room for are said")
  func many() async throws {
    let watch = try Watch()
    for number in 1 ... 502 {
      try watch.database.saveCustomStrategy(CustomStrategy(
        id: -number, uuid: UUID(), name: "Walk \(number)", color: "Green", phaseID: 2,
        createdAt: Watch.start.addingTimeInterval(Double(number))
      ))
    }
    try await watch.sync.sync()
    #expect(await watch.server.strategies.count == 500)
    #expect(watch.sync.refusedStrategies.map(\.reason) == ["strategies_full", "strategies_full"])
    #expect(try names(watch).count == 502)
    #expect(watch.sync.status == .upToDate)
  }

  @Test("two watches end up with the same strategies, whatever gets lost on the way", arguments: 1 ... 20)
  func twoWatches(seed: UInt64) async throws {
    var dice = Dice(state: seed)
    let server = PretendServer()
    let watches = try [Watch(server: server), Watch(server: server)]
    var logged: [UUID: UUID] = [:]
    for step in 1 ... 60 {
      let watch = watches[Int.random(in: 0 ... 1, using: &dice)]
      watch.clock.now += Double.random(in: 0 ... 60, using: &dice)
      let own = shelf(of: watch)
      let one = own.active.randomElement(using: &dice)
      switch (Int.random(in: 0 ... 6, using: &dice), one) {
      case (0, _), (1, nil): try add("New \(step)", to: watch)
      case let (1, one?):
        try own.save(.init(id: one.id, name: "Name \(step)", color: "Red", phaseID: 1), builtInNames: [])
      case let (2, one?): try own.remove(id: one.id)
      case let (3, one?): try logged[watch.log(1, strategy: one.id)[0].id] = one.uuid
      case (4, _): await server.loseAnswers(1)
      default: try? await watch.sync.sync(isAsked: true)
      }
    }
    await server.loseAnswers(0)
    for watch in watches + watches {
      try await watch.sync.sync(isAsked: true)
    }

    let there = await server.strategies
    for watch in watches {
      let own = try watch.database.fetchCustomStrategies()
      #expect(own.count == there.count)
      for one in there {
        let copy = try #require(own.first { $0.uuid == one.ownStrategyID })
        #expect(copy.name == one.name && copy.isArchived == one.isArchived)
      }
      let numbers = Dictionary(uniqueKeysWithValues: own.map { ($0.id, $0.uuid) })
      let used = try watch.database.fetchAll().map { entry in (entry.id, entry.strategyID.flatMap { numbers[$0] }) }
      #expect(Dictionary(uniqueKeysWithValues: used) == logged.mapValues(Optional.some))
    }
    #expect(await server.log.count == logged.count, "nothing is sent twice")
  }

  @Test("says where the words go, and why one was refused")
  func words() {
    #expect(OwnStrategyFormView.whereWordsGo(hasAccounts: false) == "Your words stay on this watch.")
    #expect(OwnStrategyFormView.whereWordsGo(hasAccounts: true).contains("in your account"))
    let explain = JournalSyncSection.explanation(ofStrategy:)
    #expect(explain("bad_name").contains("name"))
    #expect(explain("strategies_full").contains("no room"))
    #expect(explain("bad_date").contains("date"))
  }

  // MARK: - Going back a version, and staying switched off

  @Test("what an earlier version changed, added or removed is found")
  func earlierVersion() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appending(path: "journal.sqlite").path
    let server = PretendServer()
    let first = try Watch(server: server, path: path)
    try add("Dog walk", to: first)
    try add("Call Sam", to: first)
    try await first.sync.sync()
    first.database.close()

    // Without the sync store, as in a build that has it switched off.
    let earlier = JournalDatabase(path: path)
    try earlier.open()
    var walk = try #require(try earlier.fetchCustomStrategies().first { $0.name == "Dog walk" })
    walk.name = "Long walk"
    try earlier.saveCustomStrategy(walk)
    try earlier.removeCustomStrategy(id: -2)
    try earlier.saveCustomStrategy(CustomStrategy(
      id: -3, uuid: UUID(), name: "Tea", color: "Green", phaseID: 2, createdAt: Watch.start
    ))
    earlier.close()

    let again = try Watch(server: server, path: path)
    try await again.sync.sync()
    try await again.sync.sync()
    #expect(await Set(server.strategies.filter { !$0.isArchived }.map(\.name)) == ["Long walk", "Tea"])
    #expect(try names(again) == ["Long walk", "Tea"])
    again.database.close()
  }

  @Test("switched off, nothing about own strategies is kept or changed")
  func switchedOff() throws {
    let database = JournalDatabase(path: ":memory:")
    try database.open()
    let own = CustomStrategyStore(repository: JournalRepository(database: database))
    try own.save(.init(id: nil, name: "Dog walk", color: "Green", phaseID: 2), builtInNames: [])
    try own.remove(id: -1)
    #expect(try database.fetchCustomStrategies().isEmpty)
    #expect(throws: JournalDatabaseError.self) { try database.execRaw("SELECT 1 FROM own_strategy_sync") }
  }

  @Test("the app's own copy is read again when something arrives, and only then")
  func tellsTheApp() async throws {
    let watch = try Watch()
    let own = shelf(of: watch)
    var times = 0
    watch.sync.strategiesDidChange = {
      times += 1
      own.reload()
    }
    try await watch.sync.sync()
    #expect(times == 0)
    await watch.server.add(record("Dog walk"))
    try await watch.sync.sync()
    #expect(times == 1)
    #expect(own.active.map(\.name) == ["Dog walk"])
    // With an old copy this would have taken -1 again.
    try own.save(.init(id: nil, name: "Tea", color: "Green", phaseID: 2), builtInNames: [])
    #expect(own.active.map(\.id) == [-1, -2])
    try await watch.sync.sync()
    #expect(times == 1)
  }

  @Test("saving or removing one says so, for a sync to follow")
  func saysSo() throws {
    let watch = try Watch()
    let own = shelf(of: watch)
    var times = 0
    own.didChange = { times += 1 }
    try own.save(.init(id: nil, name: "Dog walk", color: "Green", phaseID: 2), builtInNames: [])
    try own.remove(id: -1)
    #expect(times == 2)
  }

  @Test("erasing this watch's entries drops the names of removed ones, and the others wait for a new journal")
  func erasedHere() async throws {
    let watch = try Watch()
    try add("Dog walk", to: watch)
    try add("Call Sam", to: watch)
    try watch.log(1, strategy: -2)
    try shelf(of: watch).remove(id: -2)
    try await watch.sync.sync()
    try watch.sync.eraseEntriesHere()
    #expect(try watch.database.fetchCustomStrategies().map(\.name) == ["Dog walk"])
    #expect(try watch.store.waitingStrategies(limit: 9).map(\.name) == ["Dog walk"])
  }

  @Test("after erasing the account and then this watch, the strategies left here still aren't sent without asking")
  func erasedBoth() async throws {
    let watch = try Watch()
    try add("Dog walk", to: watch)
    try watch.log(1, strategy: -1)
    try await watch.sync.sync()
    await watch.server.erase()
    #expect(try watch.sync.journalWasErased(from: "user_1") == 1)
    try watch.sync.eraseEntriesHere()
    try await watch.sync.sync(isAsked: true)
    #expect(watch.sync.status == .gone)
    #expect(await watch.server.strategies.isEmpty)

    try shelf(of: watch).remove(id: -1)
    try watch.sync.eraseEntriesHere()
    #expect(try watch.store.presence() == .there && watch.store.accountID() == nil, "nothing left to ask about")
  }
}

@MainActor
private final class Flag { var isSet = false }
