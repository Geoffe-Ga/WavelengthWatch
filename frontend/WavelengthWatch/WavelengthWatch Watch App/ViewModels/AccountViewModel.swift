import Foundation

/// What the account screens show. Everything else in the app works the same
/// whatever this says.
@MainActor
final class AccountViewModel: ObservableObject {
  @Published private(set) var state: SignInState = .signedOut
  @Published private(set) var problem: SignInError?

  /// False while the app has no sign-in client, which hides the account.
  var isAvailable: Bool { signIn != nil }

  /// Nil when there is no account, or the journal can't be synced.
  let journalSync: JournalSync?

  private let signIn: SignIn?
  private var observation: Task<Void, Never>?

  init(signIn: SignIn?, journalSync: JournalSync? = nil) {
    self.signIn = signIn
    self.journalSync = journalSync
    guard let signIn else { return }
    self.observation = Task { [weak self] in
      for await state in await signIn.states() {
        self?.state = state
      }
    }
  }

  deinit {
    observation?.cancel()
  }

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
    await signIn?.signOut()
  }
}
