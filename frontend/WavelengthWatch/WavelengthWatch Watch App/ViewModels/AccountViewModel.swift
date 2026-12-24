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

  enum Erasure: Hashable {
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
  /// Which download is the latest, so that one that was left can't touch it.
  private var downloadCount = 0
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
        // The file goes when the sign-in does, however that ended.
        if case .signedIn = state { continue }
        if case .ready = self?.download {
          self?.forgetDownload()
          self?.download = .failed(.notAllowed)
        }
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
    guard let server else { return }
    forgetDownload()
    download = .working
    let thisDownload = downloadCount
    let folder = downloadFolder.appending(path: "\(thisDownload)")
    let file = folder.appending(path: "wavelengthwatch-journal.json")
    do {
      let person = try await signedInPerson()
      let token = try await token(for: person)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try await server.download(token: token, to: file)
      try Task.checkCancellation()
      guard await latestState() == .signedIn(person) else { throw AccountDataError.notAllowed }
      guard thisDownload == downloadCount else { throw CancellationError() }
      download = .ready(file)
    } catch {
      try? FileManager.default.removeItem(at: folder)
      guard thisDownload == downloadCount else { return }
      if Task.isCancelled {
        forgetDownload()
      } else {
        download = .failed(Self.dataError(error))
      }
    }
  }

  /// Not when the screen closes: whatever it was shared with may still be
  /// reading it.
  func forgetDownload() {
    downloadCount += 1
    try? FileManager.default.removeItem(at: downloadFolder)
    download = .idle
  }

  // MARK: - Erasing

  /// To call when the screen opens: what an earlier erase came to says nothing
  /// about who is signed in now.
  func prepareErasure() {
    if erasure != .working { erasure = .idle }
  }

  /// Erases what the account holds, then signs out. The entries on this watch
  /// stay until `eraseEntriesHere()`.
  func eraseData() async {
    guard erasure != .working else { return }
    erasure = .working
    do {
      // The one who said yes, even if someone else signs in meanwhile.
      let person = try await signedInPerson()
      let entriesHere = if let journalSync {
        try await journalSync.whileStopped { try await self.eraseAccount(of: person) }
      } else {
        try await eraseAccount(of: person)
      }
      erasure = .erased(entriesHere: entriesHere)
    } catch {
      erasure = .failed(Self.dataError(error))
      journalSync?.syncSoon()
    }
  }

  private func eraseAccount(of person: SignInAccount) async throws -> Int? {
    guard let server else { throw AccountDataError.unavailable }
    let token = try await token(for: person)
    let undo = try journalSync?.journalMayBeErased(from: person.id)
    do {
      try await BackgroundTime.hold(for: "Deleting your data") {
        try await server.erase(token: token)
      }
    } catch let error as AccountDataError where error != .unavailable {
      try undo?()
      throw error
    }
    // It is gone, whatever happens here: the next sync would find that out too.
    let entriesHere = (try? journalSync?.journalWasErased(from: person.id)) ?? nil
    // Before syncing goes on, or it could start the journal again.
    await signOut()
    return entriesHere
  }

  /// Erases this watch's copy, after `eraseData()` and only when the person
  /// says so. It may be the last one.
  func eraseEntriesHere() async {
    // Once someone signs in, the entries are theirs to sync again.
    guard await latestState() == .signedOut else { return }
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

  // MARK: - Helpers

  private func signedInPerson() async throws -> SignInAccount {
    guard case let .signedIn(person) = await latestState() else { throw AccountDataError.notAllowed }
    return person
  }

  /// A token that is certainly this person's.
  private func token(for person: SignInAccount) async throws -> String {
    guard let signIn else { throw AccountDataError.notAllowed }
    let token = try await signIn.currentToken()
    guard await latestState() == .signedIn(person) else { throw AccountDataError.notAllowed }
    return token
  }

  private static func dataError(_ error: any Error) -> AccountDataError {
    switch error {
    case let error as AccountDataError: error
    case SignInError.notSignedIn: .notAllowed
    default: .unavailable
    }
  }
}
