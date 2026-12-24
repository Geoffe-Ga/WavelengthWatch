import Foundation

/// Sends one request to the sign-in service.
protocol SignInTransport: Sendable {
  func send(_ request: URLRequest) async throws -> (data: Data, status: Int)
}

struct URLSessionSignInTransport: SignInTransport {
  private let session = PrivateSession()

  func send(_ request: URLRequest) async throws -> (data: Data, status: Int) {
    let (data, response) = try await session.send(request)
    return (data, response.statusCode)
  }
}

/// Keeps nothing on disk but a download, and follows no redirect: a request here can carry a
/// token or a journal, which must only go to the address it was meant for.
final class PrivateSession: NSObject, URLSessionTaskDelegate, Sendable {
  private let session: URLSession

  init(longestWait: TimeInterval = 30) {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 15
    configuration.timeoutIntervalForResource = longestWait
    configuration.httpCookieStorage = nil
    self.session = URLSession(configuration: configuration)
  }

  func send(_ request: URLRequest) async throws -> (data: Data, response: HTTPURLResponse) {
    let (data, response) = try await session.data(for: request, delegate: self)
    guard let response = response as? HTTPURLResponse else {
      throw URLError(.badServerResponse)
    }
    return (data, response)
  }

  /// For an answer too long to hold in memory. The file is the caller's to
  /// move or remove.
  func download(_ request: URLRequest) async throws -> (file: URL, response: HTTPURLResponse) {
    let (file, response) = try await session.download(for: request, delegate: self)
    guard let response = response as? HTTPURLResponse else {
      throw URLError(.badServerResponse)
    }
    return (file, response)
  }

  func urlSession(
    _: URLSession,
    task _: URLSessionTask,
    willPerformHTTPRedirection _: HTTPURLResponse,
    newRequest _: URLRequest
  ) async -> URLRequest? {
    nil
  }
}
