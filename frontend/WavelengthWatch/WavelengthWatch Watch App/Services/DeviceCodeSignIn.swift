import Foundation

/// Signs in by showing a short code that is approved on another device
/// (OAuth's device authorization grant, RFC 8628).
///
/// The service cancels the whole sign-in if a refresh token is ever used
/// twice. So one renewal runs at a time, it isn't stopped halfway when its
/// caller goes away, and its result is saved before anything uses it.
actor DeviceCodeSignIn: SignIn {
  private struct Tokens: Codable {
    var access: String
    var refresh: String
    var expiresAt: Date
  }

  /// What the Keychain holds. No tokens means someone has to sign in again.
  private struct Record: Codable {
    var account: SignInAccount
    var tokens: Tokens?
  }

  private struct Metadata: Decodable {
    let issuer: String
    let deviceAuthorizationEndpoint: URL
    let tokenEndpoint: URL
    let revocationEndpoint: URL?
  }

  private struct DeviceCode: Decodable {
    let deviceCode: String
    let userCode: String
    let verificationUri: URL
    let verificationUriComplete: URL?
    let expiresIn: Double
    let interval: Double?
  }

  private struct TokenAnswer: Decodable {
    let accessToken: String
    let refreshToken: String?
    let idToken: String?
    let expiresIn: Double
  }

  private struct Refusal: Decodable, Error {
    let error: String
  }

  private static let scope = "openid email offline_access"
  /// Renew this long before a token runs out, so it lasts the request.
  private static let renewalMargin: TimeInterval = 60
  /// RFC 8628: 5 seconds unless the service says otherwise, and 5 more each
  /// time it says to slow down.
  private static let pollingStep: TimeInterval = 5
  private static let longestPause: TimeInterval = 60

  private let configuration: SignInConfiguration
  private let transport: SignInTransport
  private let store: SecretStore
  private let now: @Sendable () -> Date
  private let pause: @Sendable (TimeInterval) async throws -> Void

  private var record: Record?
  private var isLoaded = false
  /// The Keychain refused the latest record. It must be saved before its
  /// tokens are used, because the refresh token it replaced is spent.
  private var isUnsaved = false
  private var code: SignInCode?
  private var metadata: Metadata?
  private var renewal: Task<String, Error>?
  private var listeners: [UUID: AsyncStream<SignInState>.Continuation] = [:]

  init(
    configuration: SignInConfiguration,
    transport: SignInTransport = URLSessionSignInTransport(),
    store: SecretStore,
    now: @escaping @Sendable () -> Date = { Date() },
    pause: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
  ) {
    self.configuration = configuration
    self.transport = transport
    self.store = store
    self.now = now
    self.pause = pause
  }

  // MARK: - State

  var state: SignInState {
    try? load()
    if let code { return .waiting(code) }
    guard let record else { return .signedOut }
    return record.tokens == nil ? .needsSignIn(record.account) : .signedIn(record.account)
  }

  func states() -> AsyncStream<SignInState> {
    let id = UUID()
    let (stream, continuation) = AsyncStream.makeStream(of: SignInState.self)
    continuation.onTermination = { [weak self] _ in
      Task { await self?.removeListener(id) }
    }
    listeners[id] = continuation
    continuation.yield(state)
    return stream
  }

  private func removeListener(_ id: UUID) {
    listeners[id] = nil
  }

  private func announce() {
    let state = state
    for listener in listeners.values {
      listener.yield(state)
    }
  }

  // MARK: - Signing in

  func start() async throws {
    defer {
      code = nil
      announce()
    }
    let metadata = try await loadMetadata()
    let answer: DeviceCode = try await askForCode(metadata)
    let deadline = now().addingTimeInterval(answer.expiresIn)
    code = SignInCode(
      userCode: answer.userCode,
      address: answer.verificationUri,
      addressWithCode: answer.verificationUriComplete
    )
    announce()

    let tokens = try await waitForApproval(of: answer, until: deadline, at: metadata.tokenEndpoint)
    guard let refresh = tokens.refreshToken, let account = Self.account(fromIDToken: tokens.idToken) else {
      throw SignInError.unavailable
    }
    try keep(Record(account: account, tokens: Tokens(
      access: tokens.accessToken,
      refresh: refresh,
      expiresAt: now().addingTimeInterval(tokens.expiresIn)
    )))
  }

  private func askForCode(_ metadata: Metadata) async throws -> DeviceCode {
    do {
      return try await post(metadata.deviceAuthorizationEndpoint, ["scope": Self.scope])
    } catch is Refusal {
      throw SignInError.unavailable
    }
  }

  private func waitForApproval(
    of code: DeviceCode, until deadline: Date, at endpoint: URL
  ) async throws -> TokenAnswer {
    var interval = max(code.interval ?? Self.pollingStep, 1)
    while true {
      try await pause(interval)
      try Task.checkCancellation()
      guard now() < deadline else { throw SignInError.codeExpired }
      do {
        return try await post(endpoint, [
          "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
          "device_code": code.deviceCode,
        ])
      } catch let refusal as Refusal {
        switch refusal.error {
        case "authorization_pending": break
        case "slow_down": interval += Self.pollingStep
        case "access_denied": throw SignInError.denied
        case "expired_token": throw SignInError.codeExpired
        default: throw SignInError.unavailable
        }
      } catch SignInError.unavailable {
        // The network may come back while the code is still good.
        interval = min(interval * 2, max(interval, Self.longestPause))
      }
    }
  }

  // MARK: - Tokens

  func currentToken() async throws -> String {
    try load()
    if let renewal { return try await renewal.value }
    guard let tokens = record?.tokens else { throw SignInError.notSignedIn }
    if isUnsaved { try saveRecord() }
    if tokens.expiresAt.timeIntervalSince(now()) > Self.renewalMargin {
      return tokens.access
    }
    let task = Task { try await renew(using: tokens.refresh) }
    renewal = task
    return try await task.value
  }

  private func renew(using refreshToken: String) async throws -> String {
    defer { renewal = nil }
    let answer: TokenAnswer
    do {
      answer = try await post(loadMetadata().tokenEndpoint, [
        "grant_type": "refresh_token",
        "refresh_token": refreshToken,
      ])
    } catch let refusal as Refusal {
      guard refusal.error == "invalid_grant", let account = record?.account else {
        throw SignInError.unavailable
      }
      try? keep(Record(account: account, tokens: nil))
      announce()
      throw SignInError.notSignedIn
    }
    guard let account = record?.account else { throw SignInError.notSignedIn }
    try keep(Record(account: account, tokens: Tokens(
      access: answer.accessToken,
      refresh: answer.refreshToken ?? refreshToken,
      expiresAt: now().addingTimeInterval(answer.expiresIn)
    )))
    return answer.accessToken
  }

  // MARK: - Signing out

  func signOut() async {
    // A renewal under way would otherwise put a new token back.
    _ = try? await renewal?.value
    try? load()
    let refreshToken = record?.tokens?.refresh
    record = nil
    isUnsaved = false
    isLoaded = true
    // If the Keychain can't delete, an empty value still removes the tokens.
    do { try store.delete() } catch { try? store.save(Data()) }
    announce()

    guard let refreshToken, let endpoint = try? await loadMetadata().revocationEndpoint else { return }
    _ = try? await send(endpoint, ["token": refreshToken, "token_type_hint": "refresh_token"])
  }

  // MARK: - Keeping the record

  private func load() throws {
    guard !isLoaded else { return }
    do {
      record = try store.load().flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
      isLoaded = true
    } catch {
      // A locked Keychain says nothing about whether someone is signed in.
      throw SignInError.unavailable
    }
  }

  private func keep(_ newRecord: Record) throws {
    record = newRecord
    isLoaded = true
    try saveRecord()
  }

  private func saveRecord() throws {
    isUnsaved = true
    do {
      try store.save(JSONEncoder().encode(record))
      isUnsaved = false
    } catch {
      throw SignInError.unavailable
    }
  }

  // MARK: - Requests

  private func loadMetadata() async throws -> Metadata {
    if let metadata { return metadata }
    let address = configuration.issuer.appending(path: ".well-known/oauth-authorization-server")
    let (data, status) = try await send(URLRequest(url: address))
    guard status == 200, let found = try? Self.decoder.decode(Metadata.self, from: data),
          URL(string: found.issuer) == configuration.issuer,
          [found.deviceAuthorizationEndpoint, found.tokenEndpoint, found.revocationEndpoint]
            .allSatisfy({ $0 == nil || $0?.scheme == "https" })
    else { throw SignInError.unavailable }
    metadata = found
    return found
  }

  /// Throws `Refusal` when the service answers with an OAuth error.
  private func post<Answer: Decodable>(_ url: URL, _ fields: [String: String]) async throws -> Answer {
    let (data, status) = try await send(url, fields)
    if status == 200, let answer = try? Self.decoder.decode(Answer.self, from: data) {
      return answer
    }
    if (400 ... 499).contains(status), status != 429, let refusal = try? Self.decoder.decode(Refusal.self, from: data) {
      throw refusal
    }
    throw SignInError.unavailable
  }

  private func send(_ url: URL, _ fields: [String: String]) async throws -> (data: Data, status: Int) {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.httpBody = Self.form(fields.merging(["client_id": configuration.clientID]) { $1 })
    return try await send(request)
  }

  private func send(_ request: URLRequest) async throws -> (data: Data, status: Int) {
    do {
      return try await transport.send(request)
    } catch {
      try Task.checkCancellation()
      throw SignInError.unavailable
    }
  }

  private static let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return decoder
  }()

  private static func form(_ fields: [String: String]) -> Data {
    let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    let pairs = fields.sorted { $0.key < $1.key }.map { key, value in
      "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")"
    }
    return Data(pairs.joined(separator: "&").utf8)
  }

  /// Reads who signed in from an ID token that came straight from the token
  /// endpoint over TLS, which is what vouches for it here (OpenID Connect
  /// Core 3.1.3.7). The server checks the access token's signature itself.
  private static func account(fromIDToken token: String?) -> SignInAccount? {
    struct Claims: Decodable {
      let sub: String
      let email: String?
    }
    guard let parts = token?.split(separator: "."), parts.count == 3 else { return nil }
    var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
    guard let data = Data(base64Encoded: payload),
          let claims = try? JSONDecoder().decode(Claims.self, from: data) else { return nil }
    return SignInAccount(id: claims.sub, email: claims.email)
  }
}
