import Foundation

/// Sends one batch to the server and brings back its answer.
protocol JournalSyncTransport: Sendable {
  func exchange(_ request: JournalSyncRequest, token: String) async throws -> JournalSyncResponse
}

struct JournalSyncServer: JournalSyncTransport {
  private let address: URL
  private let send: @Sendable (URLRequest) async throws -> (data: Data, response: HTTPURLResponse)

  init(
    baseURL: URL,
    send: @escaping @Sendable (URLRequest) async throws -> (data: Data, response: HTTPURLResponse) =
      PrivateSession().send
  ) {
    self.address = baseURL.appending(path: "api/v2/journal/sync")
    self.send = send
  }

  func exchange(_ request: JournalSyncRequest, token: String) async throws -> JournalSyncResponse {
    guard address.scheme == "https" else { throw URLError(.appTransportSecurityRequiresSecureConnection) }
    var message = URLRequest(url: address)
    message.httpMethod = "POST"
    message.setValue("application/json", forHTTPHeaderField: "Content-Type")
    message.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    message.httpBody = try Self.encoder.encode(request)

    let (data, response) = try await send(message)
    switch response.statusCode {
    case 200: return try Self.decoder.decode(JournalSyncResponse.self, from: data)
    case 401, 403: throw JournalSyncError.notAllowed
    case 409: throw JournalSyncError.readAgain
    case 410: throw JournalSyncError.gone
    case 413: throw JournalSyncError.tooMany
    default:
      // No pause at all would ask again at once, for as long as this lasts.
      let wait = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
        .map { TimeInterval(min(max($0, 1), 86400)) }
      throw JournalSyncError.unavailable(retryAfter: wait)
    }
  }

  // MARK: - Dates

  private static let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

  static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .custom { date, encoder in
      var container = encoder.singleValueContainer()
      try container.encode(date.formatted(withFraction))
    }
    return encoder
  }()

  /// The server writes six digits after the second, or none at all.
  static let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
      let container = try decoder.singleValueContainer()
      let text = try container.decode(String.self)
      guard let date = (try? Date(text, strategy: withFraction)) ?? (try? Date(text, strategy: .iso8601)) else {
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "not a date and time")
      }
      return date
    }
    return decoder
  }()
}
