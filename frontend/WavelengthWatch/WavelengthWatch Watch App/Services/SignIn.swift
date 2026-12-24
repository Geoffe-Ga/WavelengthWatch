import Foundation

/// Who is signed in.
struct SignInAccount: Codable, Equatable, Sendable {
  /// The sign-in service's own ID, which stays the same if the email changes.
  let id: String
  let email: String?
}

/// What someone needs to approve this watch on another device.
struct SignInCode: Equatable, Sendable {
  let userCode: String
  /// Short enough to type.
  let address: URL
  /// The same page with the code filled in, for a QR code.
  let addressWithCode: URL?
}

enum SignInState: Equatable, Sendable {
  case signedOut
  case waiting(SignInCode)
  case signedIn(SignInAccount)
  /// The sign-in was cancelled elsewhere or ran out.
  case needsSignIn(SignInAccount)
}

enum SignInError: Error, Equatable {
  case notSignedIn
  case denied
  case codeExpired
  /// The network, the service or the Keychain can't be reached right now.
  case unavailable
}

/// Signing in, as the rest of the app sees it.
///
/// Nothing outside the type that implements this knows how someone signs in,
/// so another way (Apple's web sign-in sheet, say) can replace it.
protocol SignIn: Sendable {
  var state: SignInState { get async }

  /// The state now, then every change to it.
  func states() async -> AsyncStream<SignInState>

  /// Returns once someone has signed in. Cancelling the task gives up.
  func start() async throws

  /// A token that is good now, renewed first if it must be.
  func currentToken() async throws -> String

  /// Forgets the sign-in on this watch. Journal entries stay.
  func signOut() async
}
