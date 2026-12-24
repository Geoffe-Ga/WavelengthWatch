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
}

struct AppConfiguration {
  private static let logger = Logger(subsystem: "com.wavelengthwatch.watch", category: "AppConfiguration")
  private static let placeholderURL = URL(string: "https://api.not-configured.local")!

  let apiBaseURL: URL

  /// Nil unless both `CLERK_ISSUER` and `CLERK_CLIENT_ID` are set, which keeps
  /// signing in out of the app.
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
          issuer.scheme == "https"
    else { return nil }
    return SignInConfiguration(issuer: issuer, clientID: clientID)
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
