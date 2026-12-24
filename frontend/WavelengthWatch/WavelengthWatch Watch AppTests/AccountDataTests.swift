import Foundation
import Testing
@testable import WavelengthWatch_Watch_App

/// The account's side of an erase or a download, over a pretend journal.
private actor PretendAccountData: AccountDataTransport {
  let journal: PretendServer
  private(set) var erasures = 0
  private(set) var downloads = 0
  private var failure: (any Error)?
  private var losesAnswer = false
  private var beforeErasing: (@Sendable () async -> Void)?
  private var beforeDownloading: (@Sendable () async -> Void)?

  init(journal: PretendServer) { self.journal = journal }

  func fail(with error: any Error) { failure = error }
  func recover() { (failure, losesAnswer) = (nil, false) }
  func loseAnswer() { losesAnswer = true }
  func runBeforeDownloading(_ work: @escaping @Sendable () async -> Void) { beforeDownloading = work }
  func runBeforeErasing(_ work: @escaping @Sendable () async -> Void) { beforeErasing = work }

  func download(token: String, to file: URL) async throws {
    #expect(token == "token")
    downloads += 1
    await beforeDownloading?()
    if let failure { throw failure }
    try Data("{}".utf8).write(to: file, options: .withoutOverwriting)
  }

  func erase(token: String) async throws {
    #expect(token == "token")
    await beforeErasing?()
    if let failure { throw failure }
    erasures += 1
    await journal.erase()
    if losesAnswer { throw URLError(.timedOut) }
  }
}

/// A watch with a journal in a folder of its own, and the account screens.
@MainActor
private final class Setting {
  let folder: URL
  let watch: Watch
  let server: PretendAccountData
  let account: AccountViewModel

  init(_ state: SignInState = Watch.signedIn("user_1")) throws {
    self.folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    self.watch = try Watch(state: state, path: folder.appending(path: "journal.sqlite").path)
    self.server = PretendAccountData(journal: watch.server)
    self.account = AccountViewModel(
      signIn: watch.signIn, journalSync: watch.sync, server: server,
      downloadFolder: folder.appending(path: "download")
    )
  }

  /// A failed erase starts a sync of its own, which another would not wait for.
  func syncAfterOthers() async throws {
    while watch.sync.isRunning {
      await Task.yield()
    }
    try await watch.sync.sync(isAsked: true)
  }

  func files() throws -> Set<String> {
    try Set(FileManager.default.contentsOfDirectory(atPath: folder.path))
  }

  deinit { try? FileManager.default.removeItem(at: folder) }
}

@Suite("Account data") @MainActor
struct AccountDataTests {
  // MARK: - Erasing

  @Test("erases the account's data, signs out, and keeps this watch's entries")
  func erases() async throws {
    let setting = try Setting()
    try setting.watch.log(3)
    try await setting.watch.sync.sync()
    let before = try setting.watch.database.fetchAll()

    await setting.account.eraseData()
    #expect(setting.account.erasure == .erased(entriesHere: 3))
    #expect(await setting.watch.server.log.isEmpty)
    #expect(await setting.watch.signIn.state == .signedOut)
    #expect(try setting.watch.database.fetchAll() == before)
  }

  @Test("after an erase, signing in again sends nothing until the person says so")
  func signsInAgain() async throws {
    let setting = try Setting()
    try setting.watch.log(3)
    try await setting.watch.sync.sync()
    await setting.account.eraseData()
    let asked = await setting.watch.server.requests.count

    await setting.watch.signIn.become(Watch.signedIn("user_1"))
    try await setting.watch.sync.sync(isAsked: true)
    #expect(setting.watch.sync.status == .gone)
    #expect(await setting.watch.server.requests.count == asked)

    try await setting.watch.sync.startNewJournal()
    #expect(await setting.watch.server.log.count == 3)
  }

  @Test("entries never sent stay with the account that was signed in")
  func neverSynced() async throws {
    let setting = try Setting()
    try setting.watch.log(2)
    await setting.account.eraseData()
    #expect(setting.account.erasure == .erased(entriesHere: 2))
    await setting.watch.signIn.become(Watch.signedIn("user_2"))
    try await setting.watch.sync.sync(isAsked: true)
    #expect(setting.watch.sync.status == .differentAccount)
    #expect(await setting.watch.server.requests.isEmpty)
  }

  @Test("another account's data can be erased without touching these entries, or asking about them")
  func anotherAccount() async throws {
    let setting = try Setting()
    try setting.watch.log(3)
    try await setting.watch.sync.sync()
    await setting.watch.signIn.become(Watch.signedIn("user_2"))

    await setting.account.eraseData()
    #expect(await setting.server.erasures == 1)
    #expect(setting.account.erasure == .erased(entriesHere: nil))
    await setting.account.eraseEntriesHere()
    #expect(try setting.watch.database.count() == 3)
    #expect(try setting.watch.store.presence() == .there)
    #expect(try setting.watch.store.accountID() == "user_1")
  }

  @Test("with nothing on this watch, there is nothing to ask, and the next sign-in just works")
  func emptyWatch() async throws {
    let setting = try Setting()
    try await setting.watch.sync.sync()
    await setting.account.eraseData()
    #expect(setting.account.erasure == .erased(entriesHere: nil))
    await setting.watch.signIn.become(Watch.signedIn("user_2"))
    try setting.watch.log()
    try await setting.watch.sync.sync(isAsked: true)
    #expect(setting.watch.sync.counts == .init(total: 1, stored: 1))
  }

  @Test("what an earlier erase came to can't erase anything after the next sign-in")
  func staleErasure() async throws {
    let setting = try Setting()
    try setting.watch.log(3)
    await setting.account.eraseData()
    await setting.watch.signIn.become(Watch.signedIn("user_2"))
    await setting.account.eraseEntriesHere()
    #expect(try setting.watch.database.count() == 3)
    setting.account.prepareErasure()
    #expect(setting.account.erasure == .idle)
  }

  @Test("only the account that was signed in at the yes is erased", .timeLimit(.minutes(1)))
  func switchedMeanwhile() async throws {
    let setting = try Setting()
    let (watch, account) = (setting.watch, setting.account)
    let gate = Gate()
    await watch.server.run { await gate.pass() }
    let syncing = Task { try await watch.sync.sync() }
    await gate.waitForArrival()
    let erasing = Task { await account.eraseData() }
    while !watch.sync.isStopped {
      await Task.yield()
    }
    await watch.signIn.become(Watch.signedIn("user_2"))
    await gate.open()
    try await syncing.value
    await erasing.value
    #expect(account.erasure == .failed(.notAllowed))
    #expect(await setting.server.erasures == 0)
  }

  @Test("an erase without an answer, before the first sync, isn't followed by a new journal")
  func lostAnswerBeforeFirstSync() async throws {
    let setting = try Setting()
    try setting.watch.log(3)
    await setting.server.loseAnswer()
    await setting.account.eraseData()
    try await setting.syncAfterOthers()
    #expect(setting.watch.sync.status == .maybeGone)

    // A later no says nothing about the first try.
    await setting.server.recover()
    await setting.server.fail(with: AccountDataError.tooMany)
    await setting.account.eraseData()
    try await setting.syncAfterOthers()
    #expect(setting.watch.sync.status == .maybeGone)

    // Nobody else is told that they asked.
    await setting.watch.signIn.become(Watch.signedIn("user_2"))
    try await setting.syncAfterOthers()
    #expect(setting.watch.sync.status == .differentAccount)
    #expect(await setting.watch.server.requests.isEmpty)
  }

  @Test("a clear no before the first sync leaves everything as it was")
  func refusedBeforeFirstSync() async throws {
    let setting = try Setting()
    try setting.watch.log(3)
    await setting.server.fail(with: AccountDataError.notAllowed)
    await setting.account.eraseData()
    await setting.watch.signIn.become(Watch.signedIn("user_2"))
    try await setting.syncAfterOthers()
    #expect(setting.watch.sync.counts == .init(total: 3, stored: 3))
  }

  @Test("nothing syncs between the erase and the sign-out")
  func signedOutFirst() async throws {
    let setting = try Setting()
    let (watch, account) = (setting.watch, setting.account)
    await watch.signIn.runBeforeSigningOut { try? await watch.sync.sync(isAsked: true) }
    await account.eraseData()
    #expect(account.erasure == .erased(entriesHere: nil))
    #expect(await watch.server.requests.isEmpty)
  }

  @Test("when the server doesn't say it is gone, the person stays signed in and nothing changes")
  func failure() async throws {
    let setting = try Setting()
    try setting.watch.log(3)
    try await setting.watch.sync.sync()
    for (error, shown) in [
      (URLError(.notConnectedToInternet) as any Error, AccountDataError.unavailable),
      (AccountDataError.notAllowed, .notAllowed), (SignInError.notSignedIn, .notAllowed),
    ] {
      await setting.server.fail(with: error)
      await setting.account.eraseData()
      #expect(setting.account.erasure == .failed(shown))
      await setting.account.eraseEntriesHere()
    }
    #expect(await setting.watch.signIn.state == Watch.signedIn("user_1"))
    #expect(try setting.watch.store.presence() == .there)
    #expect(try setting.watch.database.count() == 3)
    #expect(await setting.watch.server.log.count == 3)
  }

  @Test("an erase whose answer was lost can be asked for again")
  func lostAnswer() async throws {
    let setting = try Setting()
    try setting.watch.log()
    try await setting.watch.sync.sync()
    await setting.server.loseAnswer()
    await setting.account.eraseData()
    #expect(setting.account.erasure == .failed(.unavailable))
    await setting.server.recover()
    await setting.account.eraseData()
    #expect(setting.account.erasure == .erased(entriesHere: 1))
  }

  @Test("a sync under way ends first, and none starts during the erase", .timeLimit(.minutes(1)))
  func duringSync() async throws {
    let setting = try Setting()
    try setting.watch.log(500)
    let (watch, account) = (setting.watch, setting.account)
    let gate = Gate()
    await watch.server.run { await gate.pass() }
    // Tries to sync while the server is erasing.
    await setting.server.runBeforeErasing { try? await watch.sync.sync(isAsked: true) }

    let syncing = Task { try await watch.sync.sync() }
    await gate.waitForArrival()
    let erasing = Task { await account.eraseData() }
    // Or the erase didn't wait for it.
    while !watch.sync.isStopping, account.erasure == .working || account.erasure == .idle {
      await Task.yield()
    }
    #expect(await setting.server.erasures == 0, "waits for the request on its way")
    await gate.open()
    try await syncing.value
    await erasing.value

    #expect(account.erasure == .erased(entriesHere: 500))
    #expect(await watch.server.requests.count == 1)
    #expect(await watch.server.log.isEmpty)
    #expect(await watch.server.journal == nil)
  }

  // MARK: - This watch's copy

  @Test("erases this watch's entries, and every copy of them, only when asked")
  func erasesHere() async throws {
    let setting = try Setting()
    try setting.watch.log(3)
    try setting.watch.database.execRaw(
      "INSERT INTO custom_strategy (id, uuid, name, color, phase_id, created_at) VALUES (-1, 'a', 'Walk', 'Beige', 1, 0)"
    )
    try await setting.watch.sync.sync()
    let copies = ["journal-before-sync.sqlite", "journal-before-sync-retry.sqlite", "journal_queue.sqlite"]
    for name in copies + ["catalog.json"] {
      try Data("x".utf8).write(to: setting.folder.appending(path: name))
    }
    await setting.account.eraseEntriesHere()
    #expect(try setting.watch.database.count() == 3, "not before the account's data is gone")

    await setting.account.eraseData()
    #expect(try setting.files().isSuperset(of: copies))
    await setting.account.eraseEntriesHere()
    #expect(setting.account.erasure == .erasedHereToo)
    #expect(try setting.watch.database.count() == 0)
    #expect(try setting.files().isDisjoint(with: copies))
    #expect(try setting.files().contains("catalog.json"))
    #expect(try setting.watch.database.fetchCustomStrategies().count == 1)

    // Nothing of what was written is left in the file either.
    let id = try #require(await setting.watch.server.requests.last?.changes.first?.entryID)
    let bytes = try Data(contentsOf: setting.folder.appending(path: "journal.sqlite"))
    #expect(bytes.range(of: Data(id.uuidString.utf8)) == nil)

    // The watch can start again, with any account.
    await setting.watch.signIn.become(Watch.signedIn("user_2"))
    try setting.watch.log()
    try await setting.watch.sync.sync(isAsked: true)
    #expect(setting.watch.sync.counts == .init(total: 1, stored: 1))
  }

  @Test("says so when this watch's copy can't be erased, and leaves the journal whole")
  func cannotEraseHere() async throws {
    let setting = try Setting()
    try setting.watch.log(3)
    // A folder where the copy would be can't be removed as a file.
    let blocker = setting.folder.appending(path: "journal-before-sync.sqlite")
    try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
    await setting.account.eraseData()
    await setting.account.eraseEntriesHere()
    #expect(setting.account.erasure == .notErasedHere(entriesHere: 3))
    #expect(try setting.watch.database.count() == 3)

    try FileManager.default.removeItem(at: blocker)
    await setting.account.eraseEntriesHere()
    #expect(setting.account.erasure == .erasedHereToo)
  }

  // MARK: - Downloading

  @Test("a download is ready to share, and doesn't outlive the sign-in")
  func downloads() async throws {
    let setting = try Setting()
    for _ in 1 ... 2 {
      await setting.account.downloadData()
      guard case let .ready(file) = setting.account.download else {
        Issue.record("not ready"); return
      }
      #expect(FileManager.default.fileExists(atPath: file.path))
    }
    await setting.account.signOut()
    #expect(setting.account.download == .idle)
    #expect(try !setting.files().contains("download"))
  }

  @Test("a download that was left can't touch the one after it", .timeLimit(.minutes(1)), arguments: [true, false])
  func leftDownload(isCancelled: Bool) async throws {
    let setting = try Setting()
    let account = setting.account
    let gate = Gate()
    await setting.server.runBeforeDownloading { await gate.pass() }
    let left = Task { await account.downloadData() }
    await gate.waitForArrival()
    if isCancelled { left.cancel() }
    account.forgetDownload()
    await setting.server.runBeforeDownloading {}
    await account.downloadData()
    let ready = account.download
    await gate.open()
    await left.value
    #expect(account.download == ready)
    guard case let .ready(file) = ready else {
      Issue.record("not ready"); return
    }
    #expect(FileManager.default.fileExists(atPath: file.path))
  }

  @Test("a sign-in that ends elsewhere takes the file with it", .timeLimit(.minutes(1)))
  func signInEnds() async throws {
    let setting = try Setting()
    await setting.watch.signIn.waitForListener()
    await setting.account.downloadData()
    await setting.watch.signIn.become(.needsSignIn(SignInAccount(id: "user_1", email: nil)))
    while setting.account.download != .failed(.notAllowed) {
      await Task.yield()
    }
    #expect(try !setting.files().contains("download"))
  }

  @Test("a download that ends after the sign-in did isn't kept")
  func endsTooLate() async throws {
    let setting = try Setting()
    let signIn = setting.watch.signIn
    await setting.server.runBeforeDownloading {
      await signIn.become(.needsSignIn(SignInAccount(id: "user_1", email: nil)))
    }
    await setting.account.downloadData()
    #expect(setting.account.download == .failed(.notAllowed))
    let kept = FileManager.default.enumerator(atPath: setting.folder.appending(path: "download").path)?.allObjects ?? []
    #expect(kept.isEmpty)
  }

  @Test("a file left from before the app closed is removed at launch")
  func leftOver() async throws {
    let setting = try Setting()
    await setting.account.downloadData()
    #expect(try setting.files().contains("download"))
    _ = AccountViewModel(signIn: setting.watch.signIn, downloadFolder: setting.folder.appending(path: "download"))
    #expect(try !setting.files().contains("download"))
  }

  @Test("a download that fails says why")
  func downloadFails() async throws {
    let setting = try Setting()
    await setting.server.fail(with: AccountDataError.tooMany)
    await setting.account.downloadData()
    #expect(setting.account.download == .failed(.tooMany))

    await setting.watch.signIn.become(.signedOut)
    await setting.account.downloadData()
    #expect(setting.account.download == .failed(.notAllowed))
    #expect(await setting.server.downloads == 1)
  }

  // MARK: - Requests

  private static let status = [
    (401, AccountDataError.notAllowed), (403, .notAllowed), (429, .tooMany), (500, .unavailable), (503, .unavailable),
    (302, .unavailable),
  ]

  private func transport(_ log: Requests, _ status: Int, base: String = "https://example.com") throws -> AccountDataServer {
    let answer: @Sendable (URLRequest) async throws -> HTTPURLResponse = { request in
      await log.add(request)
      return try #require(HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil))
    }
    return try AccountDataServer(
      baseURL: #require(URL(string: base)),
      send: { try await (Data(), answer($0)) },
      fetch: {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data("answer".utf8).write(to: file)
        await log.add(file)
        return try await (file, answer($0))
      }
    )
  }

  @Test("asks for the file and the erase as the contract says")
  func requests() async throws {
    let log = Requests()
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try await transport(log, 200).download(token: "secret", to: file)
    #expect(try Data(contentsOf: file) == Data("answer".utf8))
    try await transport(log, 204).erase(token: "secret")

    let sent = await log.requests
    #expect(sent.map(\.httpMethod) == ["GET", "DELETE"])
    #expect(sent.map(\.url?.absoluteString) == [
      "https://example.com/api/v2/journal/export", "https://example.com/api/v2/journal",
    ])
    #expect(sent.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer secret" })
  }

  @Test("only the right answer counts, and nothing else is kept", arguments: status + [(204, .unavailable), (200, .unavailable)])
  func answers(status: Int, expected: AccountDataError) async throws {
    let log = Requests()
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    if status != 200 {
      await #expect(throws: expected) { try await transport(log, status).download(token: "secret", to: file) }
      let temporary = try #require(await log.files.first)
      #expect(!FileManager.default.fileExists(atPath: temporary.path))
      #expect(!FileManager.default.fileExists(atPath: file.path))
    }
    if status != 204 {
      await #expect(throws: expected) { try await transport(log, status).erase(token: "secret") }
    }
  }

  @Test("a token never goes over an open connection")
  func tokenStaysPut() async throws {
    let log = Requests()
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let server = try transport(log, 200, base: "http://example.com")
    await #expect(throws: URLError.self) { try await server.download(token: "secret", to: file) }
    await #expect(throws: URLError.self) { try await server.erase(token: "secret") }
    #expect(await log.requests.isEmpty)
  }

  // MARK: - Words

  @Test("remembers and says when it last synced")
  func lastSync() async throws {
    let setting = try Setting()
    try await setting.watch.sync.sync()
    let date = try #require(setting.watch.sync.lastSync)
    #expect(abs(date.timeIntervalSince(Watch.start)) < 0.001)
    setting.watch.clock.now += 100
    await setting.watch.server.fail(1)
    await #expect(throws: URLError.self) { try await setting.watch.sync.sync() }
    #expect(setting.watch.sync.lastSync == date, "a failed one doesn't count")

    let say = { JournalSyncSection.lastSync(date, now: date.addingTimeInterval($0)) }
    #expect(say(-5) == "Synced just now.")
    #expect(say(59) == "Synced just now.")
    #expect(say(125) == "Synced 2 minutes ago.")
    #expect(say(3 * 86400) == "Synced 3 days ago.")
    #expect(!JournalSyncSection.showsLastSync(.gone))
    try setting.watch.store.startNewJournal(for: "user_2")
    #expect(try setting.watch.store.lastSync() == nil, "that was with another account")
  }

  @Test("the question names the entries, and a lost answer isn't called a success or a failure")
  func words() {
    #expect(EraseDataView.question(entries: 1).hasPrefix("1 entry is still on this watch"))
    #expect(EraseDataView.question(entries: 512).hasPrefix("512 entries are still on this watch"))
    #expect(EraseDataView.message(for: .unavailable).hasPrefix("Can't tell whether"))
  }

  @Test("finishing the first screen leaves an old choice alone when nobody was asked")
  func firstScreen() {
    let settings = SyncSettings(persistence: MockSyncSettingsPersistence())
    let viewModel = SyncSettingsViewModel(syncSettings: settings)
    viewModel.completeOnboarding(usesOldUpload: true)
    #expect(settings.cloudSyncEnabled)
    viewModel.completeOnboarding()
    #expect(settings.cloudSyncEnabled)
    #expect(settings.hasCompletedOnboarding)
  }
}

private actor Requests {
  private(set) var requests: [URLRequest] = []
  private(set) var files: [URL] = []
  func add(_ request: URLRequest) { requests.append(request) }
  func add(_ file: URL) { files.append(file) }
}

/// Holds whoever passes until it opens.
private actor Gate {
  private var isOpen = false
  private var held: [CheckedContinuation<Void, Never>] = []
  private var hasArrived = false

  func pass() async {
    hasArrived = true
    if !isOpen { await withCheckedContinuation { held.append($0) } }
  }

  func waitForArrival() async {
    while !hasArrived { await Task.yield() }
  }

  func open() {
    isOpen = true
    held.forEach { $0.resume() }
    held = []
  }
}
