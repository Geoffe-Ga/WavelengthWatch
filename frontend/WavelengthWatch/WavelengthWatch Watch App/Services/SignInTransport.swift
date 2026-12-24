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

/// Keeps nothing on disk, and follows no redirect: a request here can carry a
/// token or a journal, which must only go to the address it was meant for.
final class PrivateSession: NSObject, URLSessionTaskDelegate, Sendable {
  private let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 15
    configuration.timeoutIntervalForResource = 30
    configuration.httpCookieStorage = nil
    return URLSession(configuration: configuration)
  }()

  func send(_ request: URLRequest) async throws -> (data: Data, response: HTTPURLResponse) {
    let (data, response) = try await session.data(for: request, delegate: self)
    guard let response = response as? HTTPURLResponse else {
      throw URLError(.badServerResponse)
    }
    return (data, response)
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
