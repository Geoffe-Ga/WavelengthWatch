import Foundation
import OSLog

protocol BundleProtocol {
  func object(forInfoDictionaryKey key: String) -> Any?
  func path(forResource name: String?, ofType ext: String?) -> String?
}

extension Bundle: BundleProtocol {}

/// The Clerk client this app signs in with. Public by design: there is no
/// secret in the app.
struct SignInConfiguration: Equatable, Sendable {
  let issuer: URL
  let clientID: String
  /// The page that deletes the whole account.
  let deletionPage: URL
}

struct AppConfiguration {
  private static let logger = Logger(subsystem: "com.wavelengthwatch.watch", category: "AppConfiguration")
  private static let placeholderURL = URL(string: "https://api.not-configured.local")!

  let apiBaseURL: URL

  /// Nil unless `CLERK_ISSUER`, `CLERK_CLIENT_ID` and `ACCOUNT_DELETION_URL` are
  /// all set, which keeps signing in out of the app. An app that offers an
  /// account has to offer its deletion too.
  let signIn: SignInConfiguration?

  init(bundle: BundleProtocol = Bundle.main) {
    self.signIn = Self.loadSignIn(from: bundle)
    let rawValue = Self.load("API_BASE_URL", from: bundle)

    guard
      let urlString = rawValue,
      !urlString.isEmpty,
      let url = URL(string: urlString)
    else {
      Self.logger.fault("Missing API_BASE_URL; falling back to placeholder host \(Self.placeholderURL.absoluteString, privacy: .public)")
      self.apiBaseURL = Self.placeholderURL
      return
    }

    if url == Self.placeholderURL {
      Self.logger.warning("API_BASE_URL is still pointing at the placeholder host. Configure a real backend before shipping.")
    }

    self.apiBaseURL = url
  }

  private static func loadSignIn(from bundle: BundleProtocol) -> SignInConfiguration? {
    guard let clientID = load("CLERK_CLIENT_ID", from: bundle), !clientID.isEmpty,
          let issuer = load("CLERK_ISSUER", from: bundle).flatMap({ URL(string: $0) }),
          issuer.scheme == "https",
          let deletionPage = load("ACCOUNT_DELETION_URL", from: bundle).flatMap({ URL(string: $0) }),
          deletionPage.scheme == "https"
    else { return nil }
    return SignInConfiguration(issuer: issuer, clientID: clientID, deletionPage: deletionPage)
  }

  private static func load(_ key: String, from bundle: BundleProtocol) -> String? {
    loadRaw(key, from: bundle)?.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func loadRaw(_ key: String, from bundle: BundleProtocol) -> String? {
    // First try to load from Info.plist (for build-time configuration)
    if let value = bundle.object(forInfoDictionaryKey: key) as? String {
      return value
    }

    // Then the local development configuration (not committed to git), then the
    // main one.
    for name in ["APIConfiguration-Local", "APIConfiguration"] {
      if let path = bundle.path(forResource: name, ofType: "plist"),
         let plist = NSDictionary(contentsOfFile: path),
         let value = plist[key] as? String
      {
        return value
      }
    }

    return nil
  }
}
