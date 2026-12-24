import Foundation

/// Sends one request to the sign-in service.
protocol SignInTransport: Sendable {
  func send(_ request: URLRequest) async throws -> (data: Data, status: Int)
}

/// Keeps nothing on disk, and follows no redirect: a request here can carry a
/// token, which must only go to the address it was meant for.
final class URLSessionSignInTransport: NSObject, SignInTransport, URLSessionTaskDelegate {
  private let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 15
    configuration.timeoutIntervalForResource = 30
    configuration.httpCookieStorage = nil
    return URLSession(configuration: configuration)
  }()

  func send(_ request: URLRequest) async throws -> (data: Data, status: Int) {
    let (data, response) = try await session.data(for: request, delegate: self)
    guard let response = response as? HTTPURLResponse else {
      throw URLError(.badServerResponse)
    }
    return (data, response.statusCode)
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
