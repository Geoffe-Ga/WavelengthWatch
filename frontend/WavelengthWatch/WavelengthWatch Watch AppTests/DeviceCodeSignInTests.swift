import Foundation
import Security
import Testing
@testable import WavelengthWatch_Watch_App

struct DeviceCodeSignInTests {
  // MARK: - Signing in

  @Test("signs in once the code is approved, asking no faster than it may")
  func signsIn() async throws {
    let world = World()
    await world.service.answerTokens([
      .refusal("authorization_pending"), .refusal("slow_down"), .refusal("authorization_pending"), .tokens(1),
    ])
    let signIn = world.signIn()

    try await signIn.start()

    #expect(await signIn.state == .signedIn(World.account))
    #expect(try await signIn.currentToken() == "access-1")
    #expect(world.clock.pauses == [7, 7, 12, 12])
    let asked = await world.service.forms(to: "/device")
    #expect(asked == [["client_id": "client", "scope": "openid email offline_access"]])
    let polled = await world.service.forms(to: "/token")
    #expect(polled.count == 4)
    #expect(polled.allSatisfy {
      $0 == [
        "client_id": "client", "device_code": "device+secret/",
        "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
      ]
    })
  }

  @Test("shows the code while waiting, and says who signed in after")
  func announcesStates() async throws {
    let world = World()
    await world.service.answerTokens([.tokens(1)])
    let signIn = world.signIn()
    var states = await signIn.states().makeAsyncIterator()
    #expect(await states.next() == .signedOut)

    try await signIn.start()

    #expect(try await states.next() == .waiting(SignInCode(
      userCode: "BCDF-GHJK",
      address: #require(URL(string: "https://accounts.example.com/device")),
      addressWithCode: URL(string: "https://accounts.example.com/device?user_code=BCDF-GHJK")
    )))
    #expect(await states.next() == .signedIn(World.account))
  }

  @Test("a refused, expired or broken sign-in ends signed out", arguments: [
    ("access_denied", SignInError.denied), ("expired_token", .codeExpired), ("invalid_client", .unavailable),
  ])
  func endsWithoutSigningIn(answer: String, expected: SignInError) async {
    let world = World()
    await world.service.answerTokens([.refusal(answer)])
    let signIn = world.signIn()

    await #expect(throws: expected) { try await signIn.start() }

    #expect(await signIn.state == .signedOut)
    #expect(world.store.data == nil)
    #expect(await world.service.forms(to: "/token").count == 1)
  }

  @Test("stops asking when the code runs out, and a new try gets a new code")
  func codeRunsOut() async throws {
    let world = World()
    await world.service.answerTokens(Array(repeating: .refusal("authorization_pending"), count: 86))
    let signIn = world.signIn()

    await #expect(throws: SignInError.codeExpired) { try await signIn.start() }
    #expect(world.clock.pauses.reduce(0, +) >= 600)
    #expect(await world.service.forms(to: "/token").count == 86)

    await world.service.answerTokens([.tokens(1)])
    try await signIn.start()
    #expect(await world.service.forms(to: "/device").count == 2)
  }

  @Test("waits longer while the network is away, and carries on when it returns")
  func survivesALostNetwork() async throws {
    let world = World()
    await world.service.answerTokens([.offline, .status(503), .tokens(1)])
    let signIn = world.signIn()

    try await signIn.start()

    #expect(world.clock.pauses == [7, 14, 28])
    #expect(await signIn.state == .signedIn(World.account))
  }

  @Test("goes back to the normal pace once the service answers")
  func paceRecovers() async throws {
    let world = World()
    await world.service.answerTokens([.offline, .offline, .refusal("authorization_pending"), .tokens(1)])
    try await world.signIn().start()
    #expect(world.clock.pauses == [7, 14, 28, 7])
  }

  @Test("an approval that came while the watch slept still counts")
  func asksOnceMoreAfterTheDeadline() async throws {
    let world = World()
    world.clock.sleepsThrough = 700
    await world.service.answerTokens([.tokens(1)])
    let signIn = world.signIn()
    try await signIn.start()
    #expect(await signIn.state == .signedIn(World.account))
  }

  @Test("leaving the screen stops asking")
  func cancellingStops() async {
    let world = World()
    world.clock.blocksWhenPausing = true
    let signIn = world.signIn()
    var states = await signIn.states().makeAsyncIterator()
    _ = await states.next()

    let task = Task { try await signIn.start() }
    _ = await states.next()
    task.cancel()

    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(await signIn.state == .signedOut)
    #expect(await world.service.forms(to: "/token").isEmpty)
  }

  @Test("refuses a service that isn't the one it was told to use", arguments: [
    ("https://evil.example.com", "https"), ("https://clerk.example.com", "http"),
  ])
  func checksTheMetadata(issuer: String, scheme: String) async {
    let world = World()
    await world.service.describe(issuer: issuer, scheme: scheme)
    let signIn = world.signIn()

    await #expect(throws: SignInError.unavailable) { try await signIn.start() }
    #expect(await world.service.forms(to: "/device").isEmpty)
  }

  // MARK: - Renewing

  @Test("a token that still has a minute is used as it is")
  func reusesAGoodToken() async throws {
    let world = try await World.signedIn()
    world.clock.advance(3600 - 61)
    #expect(try await world.signIn().currentToken() == "access-1")
    #expect(await world.service.forms(to: "/token").count == 1)
  }

  /// Clerk cancels the sign-in when a refresh token is used twice.
  @Test("many callers at once cause one renewal")
  func renewsOnce() async throws {
    let world = try await World.signedIn()
    await world.service.answerTokens([.tokens(2)])
    world.clock.advance(3600)
    let signIn = world.signIn()

    let tokens = try await withThrowingTaskGroup(of: String.self) { group in
      for _ in 1 ... 20 {
        group.addTask { try await signIn.currentToken() }
      }
      return try await group.reduce(into: [String]()) { $0.append($1) }
    }

    #expect(tokens == Array(repeating: "access-2", count: 20))
    let renewals = await world.service.forms(to: "/token").dropFirst()
    #expect(Array(renewals) == [["client_id": "client", "grant_type": "refresh_token", "refresh_token": "refresh-1"]])
  }

  @Test("the new refresh token is used next, also after a restart")
  func keepsTheNewRefreshToken() async throws {
    let world = try await World.signedIn()
    await world.service.answerTokens([.tokens(2), .tokens(3)])
    world.clock.advance(3600)
    #expect(try await world.signIn().currentToken() == "access-2")
    world.clock.advance(3600)
    #expect(try await world.signIn().currentToken() == "access-3")
    #expect(await world.service.forms(to: "/token").compactMap { $0["refresh_token"] } == ["refresh-1", "refresh-2"])
  }

  @Test("a new token isn't handed out until it is saved, and isn't asked for twice")
  func savesBeforeUse() async throws {
    let world = try await World.signedIn()
    await world.service.answerTokens([.tokens(2)])
    world.clock.advance(3600)
    let signIn = world.signIn()
    #expect(await signIn.state == .signedIn(World.account))

    world.store.refusesToSave = true
    await #expect(throws: SignInError.unavailable) { try await signIn.currentToken() }
    await #expect(throws: SignInError.unavailable) { try await signIn.currentToken() }
    world.store.refusesToSave = false

    #expect(try await signIn.currentToken() == "access-2")
    #expect(await world.service.forms(to: "/token").count == 2)
    #expect(try await world.signIn().currentToken() == "access-2")
  }

  @Test("a renewal is finished even if the one who asked has gone")
  func renewalOutlivesItsCaller() async throws {
    let world = try await World.signedIn()
    await world.service.answerTokens([.tokens(2)])
    await world.service.holdTokens()
    world.clock.advance(3600)
    let signIn = world.signIn()

    let caller = Task { try await signIn.currentToken() }
    await world.service.waitUntilHolding()
    caller.cancel()
    await world.service.releaseTokens()

    #expect(try await signIn.currentToken() == "access-2")
    #expect(await world.service.forms(to: "/token").count == 2)
  }

  @Test("a sign-in cancelled elsewhere asks to sign in again, also after a restart")
  func cancelledElsewhere() async throws {
    let world = try await World.signedIn()
    await world.service.answerTokens([.refusal("invalid_grant")])
    world.clock.advance(3600)
    let signIn = world.signIn()

    await #expect(throws: SignInError.notSignedIn) { try await signIn.currentToken() }
    #expect(await signIn.state == .needsSignIn(World.account))
    #expect(await world.signIn().state == .needsSignIn(World.account))
    await #expect(throws: SignInError.notSignedIn) { try await signIn.currentToken() }
    #expect(await world.service.forms(to: "/token").count == 2)
  }

  @Test("trouble that may pass doesn't sign anyone out", arguments: [
    Answer.offline, .status(500), .status(429), .refusal("invalid_client"),
  ])
  func passingTrouble(answer: Answer) async throws {
    let world = try await World.signedIn()
    await world.service.answerTokens([answer, .tokens(2)])
    world.clock.advance(3600)
    let signIn = world.signIn()

    await #expect(throws: SignInError.unavailable) { try await signIn.currentToken() }
    #expect(await signIn.state == .signedIn(World.account))
    #expect(try await signIn.currentToken() == "access-2")
  }

  @Test("a locked Keychain isn't taken for being signed out")
  func lockedKeychain() async throws {
    let world = try await World.signedIn()
    let signIn = world.signIn()
    world.store.refusesToLoad = true
    await #expect(throws: SignInError.unavailable) { try await signIn.currentToken() }
    world.store.refusesToLoad = false
    #expect(try await signIn.currentToken() == "access-1")
  }

  // MARK: - Signing out

  @Test("signing out revokes the refresh token and keeps nothing")
  func signsOut() async throws {
    let world = try await World.signedIn()
    let signIn = world.signIn()

    await signIn.signOut()

    #expect(await signIn.state == .signedOut)
    #expect(world.store.data == nil)
    #expect(await world.service.forms(to: "/revoke") == [
      ["client_id": "client", "token": "refresh-1", "token_type_hint": "refresh_token"],
    ])
    await #expect(throws: SignInError.notSignedIn) { try await signIn.currentToken() }
  }

  @Test("signing out works without a network")
  func signsOutOffline() async throws {
    let world = try await World.signedIn()
    await world.service.goOffline()
    let signIn = world.signIn()
    await signIn.signOut()
    #expect(await signIn.state == .signedOut)
    #expect(world.store.data == nil)
  }

  @Test("signing out during a renewal doesn't leave the new token behind")
  func signsOutDuringRenewal() async throws {
    let world = try await World.signedIn()
    await world.service.answerTokens([.tokens(2)])
    await world.service.holdTokens()
    world.clock.advance(3600)
    let signIn = world.signIn()

    let caller = Task { try await signIn.currentToken() }
    await world.service.waitUntilHolding()
    var states = await signIn.states().makeAsyncIterator()
    #expect(await states.next() == .signedIn(World.account))
    let signingOut = Task { await signIn.signOut() }
    // Signed out at once, while the renewal is still waiting for its answer.
    #expect(await states.next() == .signedOut)
    #expect(world.store.data == nil)
    await world.service.releaseTokens()
    await signingOut.value

    await #expect(throws: SignInError.notSignedIn) { try await caller.value }
    #expect(await signIn.state == .signedOut)
    #expect(world.store.data == nil)
    #expect(await world.service.forms(to: "/revoke").map { $0["token"] } == ["refresh-2"])
  }

  @Test("a renewal from before a sign-out doesn't get in the way of the next sign-in", .timeLimit(.minutes(1)))
  func signsInAgainDuringAnOldRenewal() async throws {
    let world = try await World.signedIn()
    await world.service.holdTokens()
    world.clock.advance(3600)
    let signIn = world.signIn()
    let caller = Task { try await signIn.currentToken() }
    await world.service.waitUntilHolding()
    var states = await signIn.states().makeAsyncIterator()
    _ = await states.next()
    let signingOut = Task { await signIn.signOut() }
    #expect(await states.next() == .signedOut)

    // Only the renewal already waiting stays held.
    await world.service.stopHoldingNewRequests()
    await world.service.answerTokens([.tokens(5), .tokens(6)])
    try await signIn.start()
    #expect(try await signIn.currentToken() == "access-5")

    await world.service.releaseTokens()
    await signingOut.value
    await #expect(throws: SignInError.notSignedIn) { try await caller.value }
    #expect(try await signIn.currentToken() == "access-5")
    #expect(await world.service.forms(to: "/revoke").map { $0["token"] } == ["refresh-6"])
  }
}

/// Uses the simulator's real Keychain, under a name of its own.
struct KeychainStoreTests {
  @Test func keepsReplacesAndDeletes() throws {
    let store = KeychainStore(service: "tests.\(UUID().uuidString)", account: "test")
    defer { try? store.delete() }

    #expect(try store.load() == nil)
    try store.save(Data("one".utf8))
    #expect(try store.load() == Data("one".utf8))
    try store.save(Data("two".utf8))
    #expect(try store.load() == Data("two".utf8))

    // This device only, and not in iCloud.
    var found: CFTypeRef?
    let query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword, kSecAttrService: store.service,
      kSecAttrSynchronizable: kSecAttrSynchronizableAny, kSecReturnAttributes: true,
    ]
    #expect(SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess)
    let attributes = try #require(found as? [CFString: Any])
    #expect(attributes[kSecAttrAccessible] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    #expect(attributes[kSecAttrSynchronizable] as? Bool != true)

    try store.delete()
    #expect(try store.load() == nil)
    #expect(throws: Never.self) { try store.delete() }
  }
}

@MainActor
struct AccountViewModelTests {
  @Test func withoutAClientThereIsNoAccount() async {
    let viewModel = AccountViewModel(signIn: nil)
    await viewModel.start()
    #expect(!viewModel.isAvailable)
    #expect(viewModel.state == .signedOut)
    #expect(viewModel.problem == nil)
  }

  @Test func saysWhatWentWrongAndForgetsItOnTheNextTry() async {
    let world = World()
    await world.service.answerTokens([.refusal("access_denied"), .tokens(1)])
    let viewModel = AccountViewModel(signIn: world.signIn())

    await viewModel.start()
    #expect(viewModel.problem == .denied)
    await viewModel.start()
    #expect(viewModel.problem == nil)
    #expect(await viewModel.latestState() == .signedIn(World.account))
  }

  @Test func theAddressIsShortEnoughToType() throws {
    let url = try #require(URL(string: "https://accounts.example.com/device?user_code=BCDF"))
    #expect(TypedAddress.lines(url) == ["accounts.example.com", "/device"])
  }
}

// MARK: - A made-up sign-in service

enum Answer: Sendable {
  case tokens(Int)
  case refusal(String)
  case status(Int)
  case offline
}

/// Everything around a `DeviceCodeSignIn`, with no real clock or network.
/// Calling `signIn()` again is like restarting the app.
private struct World {
  static let account = SignInAccount(id: "user_1", email: "a@example.com")

  let clock = FakeClock()
  let store = FakeStore()
  let service = FakeService()

  func signIn() -> DeviceCodeSignIn {
    DeviceCodeSignIn(
      configuration: SignInConfiguration(
        issuer: URL(string: "https://clerk.example.com")!, clientID: "client",
        deletionPage: URL(string: "https://accounts.example.com/delete")!
      ),
      transport: service,
      store: store,
      now: { clock.now },
      pause: { try await clock.pause($0) }
    )
  }

  static func signedIn() async throws -> World {
    let world = World()
    await world.service.answerTokens([.tokens(1)])
    try await world.signIn().start()
    return world
  }
}

private final class FakeClock: @unchecked Sendable {
  private let lock = NSLock()
  private var time = Date(timeIntervalSince1970: 1_768_000_000)
  private var recorded: [TimeInterval] = []
  private var blocks = false
  private var extraSleep: TimeInterval = 0

  var now: Date { lock.withLock { time } }
  var pauses: [TimeInterval] { lock.withLock { recorded } }
  /// Makes a pause last until its task is cancelled.
  var blocksWhenPausing: Bool {
    get { lock.withLock { blocks } }
    set { lock.withLock { blocks = newValue } }
  }

  /// Added to each pause, as when the app is suspended during it.
  var sleepsThrough: TimeInterval {
    get { lock.withLock { extraSleep } }
    set { lock.withLock { extraSleep = newValue } }
  }

  func advance(_ seconds: TimeInterval) {
    lock.withLock { time += seconds }
  }

  func pause(_ seconds: TimeInterval) async throws {
    if blocksWhenPausing {
      // Ends only by cancellation.
      for await _ in AsyncStream<Never>.makeStream().stream {}
      throw CancellationError()
    }
    lock.withLock {
      recorded.append(seconds)
      time += seconds + extraSleep
    }
  }
}

private final class FakeStore: SecretStore, @unchecked Sendable {
  private let lock = NSLock()
  private var kept: Data?
  private var savingFails = false
  private var loadingFails = false

  var data: Data? { lock.withLock { kept } }
  var refusesToSave: Bool {
    get { lock.withLock { savingFails } }
    set { lock.withLock { savingFails = newValue } }
  }

  var refusesToLoad: Bool {
    get { lock.withLock { loadingFails } }
    set { lock.withLock { loadingFails = newValue } }
  }

  func load() throws -> Data? {
    if refusesToLoad { throw KeychainStore.Failure(status: -25308) }
    return data
  }

  func save(_ data: Data) throws {
    if refusesToSave { throw KeychainStore.Failure(status: -25308) }
    lock.withLock { kept = data }
  }

  func delete() throws {
    lock.withLock { kept = nil }
  }
}

private actor FakeService: SignInTransport {
  private var tokenAnswers: [Answer] = []
  private var requests: [(path: String, form: [String: String])] = []
  private var issuer = "https://clerk.example.com"
  private var scheme = "https"
  private var isOffline = false
  private var isHolding = false
  private var held: [CheckedContinuation<Void, Never>] = []
  private var watchers: [CheckedContinuation<Void, Never>] = []

  func answerTokens(_ answers: [Answer]) { tokenAnswers = answers }
  func describe(issuer: String, scheme: String) { (self.issuer, self.scheme) = (issuer, scheme) }
  func goOffline() { isOffline = true }
  func forms(to path: String) -> [[String: String]] { requests.filter { $0.path == path }.map(\.form) }

  func holdTokens() { isHolding = true }
  func waitUntilHolding() async {
    if held.isEmpty { await withCheckedContinuation { watchers.append($0) } }
  }

  func stopHoldingNewRequests() { isHolding = false }

  func releaseTokens() {
    isHolding = false
    held.forEach { $0.resume() }
    held = []
  }

  func send(_ request: URLRequest) async throws -> (data: Data, status: Int) {
    if isOffline { throw URLError(.notConnectedToInternet) }
    let path = request.url?.path() ?? ""
    if path == "/.well-known/oauth-authorization-server" {
      return (Data("""
        {"issuer": "\(issuer)", "device_authorization_endpoint": "\(scheme)://clerk.example.com/device",
         "token_endpoint": "https://clerk.example.com/token", "revocation_endpoint": "https://clerk.example.com/revoke"}
      """.utf8), 200)
    }
    var components = URLComponents()
    components.percentEncodedQuery = request.httpBody.map { String(decoding: $0, as: UTF8.self) }
    let form = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    requests.append((path, form))
    switch path {
    case "/device":
      return (Data("""
        {"device_code": "device+secret/", "user_code": "BCDF-GHJK",
         "verification_uri": "https://accounts.example.com/device",
         "verification_uri_complete": "https://accounts.example.com/device?user_code=BCDF-GHJK",
         "expires_in": 600, "interval": 7}
      """.utf8), 200)
    case "/token":
      if isHolding {
        await withCheckedContinuation { continuation in
          held.append(continuation)
          watchers.forEach { $0.resume() }
          watchers = []
        }
        // As URLSession does when the task that sent the request is cancelled.
        if Task.isCancelled { throw URLError(.cancelled) }
      }
      return try answerToken()
    default:
      return (Data(), 200)
    }
  }

  private func answerToken() throws -> (data: Data, status: Int) {
    guard !tokenAnswers.isEmpty else { return (Data(#"{"error": "invalid_grant"}"#.utf8), 400) }
    switch tokenAnswers.removeFirst() {
    case let .tokens(number):
      let claims = Data(#"{"sub": "user_1", "email": "a@example.com"}"#.utf8).base64EncodedString()
        .replacingOccurrences(of: "=", with: "")
      return (Data("""
        {"access_token": "access-\(number)", "refresh_token": "refresh-\(number)",
         "id_token": "e30.\(claims).c2ln", "expires_in": 3600, "token_type": "Bearer"}
      """.utf8), 200)
    case let .refusal(error): return (Data(#"{"error": "\#(error)"}"#.utf8), 400)
    case let .status(status): return (Data(), status)
    case .offline: throw URLError(.notConnectedToInternet)
    }
  }
}
