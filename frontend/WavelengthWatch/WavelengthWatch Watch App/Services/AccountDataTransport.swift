import Foundation

enum AccountDataError: Error, Equatable {
  /// The server doesn't accept the sign-in.
  case notAllowed
  /// The server gives only a few downloads a minute.
  case tooMany
  /// The network or the server can't be reached, or gave no answer.
  case unavailable
}

/// Takes away, or erases, what the account holds.
protocol AccountDataTransport: Sendable {
  /// Saves everything the server holds to `file`, which must not exist yet.
  func download(token: String, to file: URL) async throws

  /// Returns only once the server has said that everything is gone. Asking
  /// again after a lost answer is safe.
  func erase(token: String) async throws
}

struct AccountDataServer: AccountDataTransport {
  private let journal: URL
  private let send: @Sendable (URLRequest) async throws -> (data: Data, response: HTTPURLResponse)
  private let fetch: @Sendable (URLRequest) async throws -> (file: URL, response: HTTPURLResponse)

  init(
    baseURL: URL,
    send: @escaping @Sendable (URLRequest) async throws -> (data: Data, response: HTTPURLResponse) =
      PrivateSession().send,
    // A long journal comes to tens of megabytes.
    fetch: @escaping @Sendable (URLRequest) async throws -> (file: URL, response: HTTPURLResponse) =
      PrivateSession(longestWait: 600).download
  ) {
    self.journal = baseURL.appending(path: "api/v2/journal")
    self.send = send
    self.fetch = fetch
  }

  func download(token: String, to file: URL) async throws {
    let answer = try await fetch(request("GET", journal.appending(path: "export"), token))
    defer { try? FileManager.default.removeItem(at: answer.file) }
    try Self.check(answer.response, expected: 200)
    try FileManager.default.moveItem(at: answer.file, to: file)
  }

  func erase(token: String) async throws {
    let answer = try await send(request("DELETE", journal, token))
    try Self.check(answer.response, expected: 204)
  }

  private func request(_ method: String, _ url: URL, _ token: String) throws -> URLRequest {
    guard url.scheme == "https" else { throw URLError(.appTransportSecurityRequiresSecureConnection) }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    return request
  }

  private static func check(_ response: HTTPURLResponse, expected: Int) throws {
    switch response.statusCode {
    case expected: return
    case 401, 403: throw AccountDataError.notAllowed
    case 429: throw AccountDataError.tooMany
    default: throw AccountDataError.unavailable
    }
  }
}
