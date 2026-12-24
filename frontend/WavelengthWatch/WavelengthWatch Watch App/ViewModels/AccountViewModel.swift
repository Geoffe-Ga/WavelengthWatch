import Foundation

/// What the account screens show. Everything else in the app works the same
/// whatever this says.
@MainActor
final class AccountViewModel: ObservableObject {
  enum Download: Equatable {
    case idle
    case working
    case ready(URL)
    case failed(AccountDataError)
  }

  enum Erasure: Equatable {
    case idle
    case working
    /// The server hasn't said that the data is gone. Nothing changed here.
    case failed(AccountDataError)
    /// The account's data is gone and the watch is signed out.
    /// - Parameter entriesHere: how many entries this watch still has. Nil when
    ///   there is nothing to ask: it has none, or they go with another account.
    case erased(entriesHere: Int?)
    /// The person wanted this watch's copy gone too, and it isn't.
    case notErasedHere(entriesHere: Int)
    case erasedHereToo
  }

  @Published private(set) var state: SignInState = .signedOut
  @Published private(set) var problem: SignInError?
  @Published private(set) var download: Download = .idle
  @Published private(set) var erasure: Erasure = .idle

  /// False while the app has no sign-in client, which hides the account.
  var isAvailable: Bool { signIn != nil }

  /// Nil when there is no account, or the journal can't be synced.
  let journalSync: JournalSync?

  /// The page that deletes the whole account.
  let deletionPage: URL?

  private let signIn: SignIn?
  private let server: AccountDataTransport?
  /// Holds the last download and nothing else.
  private let downloadFolder: URL
  private var observation: Task<Void, Never>?

  init(
    signIn: SignIn?, journalSync: JournalSync? = nil, server: AccountDataTransport? = nil, deletionPage: URL? = nil,
    downloadFolder: URL = FileManager.default.temporaryDirectory.appending(path: "account-download")
  ) {
    self.signIn = signIn
    self.journalSync = journalSync
    self.server = server
    self.deletionPage = deletionPage
    self.downloadFolder = downloadFolder
    guard let signIn else { return }
    // One may be left from before the app was closed.
    forgetDownload()
    self.observation = Task { [weak self] in
      for await state in await signIn.states() {
        self?.state = state
      }
    }
  }

  deinit {
    observation?.cancel()
  }

  // MARK: - Signing in and out

  /// Shows a code and waits for it. Cancelling the task stops asking.
  func start() async {
    guard let signIn else { return }
    problem = nil
    do {
      try await signIn.start()
    } catch where Task.isCancelled || error is CancellationError {
      // The person left the screen.
    } catch {
      problem = error as? SignInError ?? .unavailable
    }
  }

  /// The state itself, for code that can't wait for `state` to be published.
  func latestState() async -> SignInState {
    await signIn?.state ?? .signedOut
  }

  func signOut() async {
    forgetDownload()
    await signIn?.signOut()
  }

  // MARK: - Taking the data away

  /// Fetches everything the account holds, as a file to share. Cancelling the
  /// task stops it.
  func downloadData() async {
    guard let server, download != .working else { return }
    forgetDownload()
    download = .working
    let file = downloadFolder.appending(path: "wavelengthwatch-journal.json")
    do {
      let (_, token) = try await personAndToken()
      try FileManager.default.createDirectory(at: downloadFolder, withIntermediateDirectories: true)
      try await server.download(token: token, to: file)
      try Task.checkCancellation()
      download = .ready(file)
    } catch where Task.isCancelled {
      forgetDownload()
    } catch {
      download = .failed(Self.dataError(error))
    }
  }

  func forgetDownload() {
    try? FileManager.default.removeItem(at: downloadFolder)
    download = .idle
  }

  // MARK: - Erasing

  /// Erases what the account holds, then signs out. The entries on this watch
  /// stay until `eraseEntriesHere()`.
  func eraseData() async {
    guard erasure != .working else { return }
    erasure = .working
    do {
      let entriesHere = if let journalSync {
        try await journalSync.whileStopped { try await self.eraseFromAccount() }
      } else {
        try await eraseFromAccount()
      }
      await signOut()
      erasure = .erased(entriesHere: entriesHere)
    } catch {
      erasure = .failed(Self.dataError(error))
      journalSync?.syncSoon()
    }
  }

  private func eraseFromAccount() async throws -> Int? {
    guard let server else { throw AccountDataError.unavailable }
    let (person, token) = try await personAndToken()
    try await BackgroundTime.hold(for: "Deleting your data") {
      try await server.erase(token: token)
    }
    // It is gone, whatever happens here: the next sync would find that out too.
    return (try? journalSync?.journalWasErased(from: person.id)) ?? nil
  }

  /// Erases this watch's copy, after `eraseData()` and only when the person
  /// says so. It may be the last one.
  func eraseEntriesHere() {
    let entriesHere: Int
    switch erasure {
    case let .erased(entries?), let .notErasedHere(entries): entriesHere = entries
    default: return
    }
    do {
      try journalSync?.eraseEntriesHere()
      erasure = .erasedHereToo
    } catch {
      erasure = .notErasedHere(entriesHere: entriesHere)
    }
  }

  /// The person left the screen, which keeps this watch's copy.
  func leaveErasure() {
    if erasure != .working { erasure = .idle }
  }

  // MARK: - Helpers

  /// Who is signed in, with a token that is certainly theirs.
  private func personAndToken() async throws -> (person: SignInAccount, token: String) {
    guard let signIn, case let .signedIn(person) = await signIn.state else { throw AccountDataError.notAllowed }
    let token = try await signIn.currentToken()
    guard case .signedIn(person) = await signIn.state else { throw AccountDataError.notAllowed }
    return (person, token)
  }

  private static func dataError(_ error: any Error) -> AccountDataError {
    switch error {
    case let error as AccountDataError: error
    case SignInError.notSignedIn: .notAllowed
    default: .unavailable
    }
  }
}
