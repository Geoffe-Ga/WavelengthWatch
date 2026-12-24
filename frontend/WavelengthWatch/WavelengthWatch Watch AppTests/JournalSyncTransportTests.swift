import Foundation
import Testing
@testable import WavelengthWatch_Watch_App

@Suite("Journal sync messages")
struct JournalSyncTransportTests {
  private static let journal = UUID()
  private static let empty = #"{"journal":"\#(journal)","accepted":[],"rejected":[],"changes":[],"cursor":0,"more":false}"#

  private func exchange(
    _ changes: [JournalChange] = [], strategies: [OwnStrategyRecord]? = nil, with network: PretendNetwork, baseURL: String = "https://example.com"
  ) async throws -> JournalSyncResponse {
    let address = try #require(URL(string: baseURL))
    let transport = JournalSyncServer(baseURL: address) { try await network.send($0) }
    return try await transport.exchange(
      JournalSyncRequest(journal: nil, cursor: 0, timeZone: "Europe/Berlin", changes: changes, strategies: strategies), token: "secret"
    )
  }

  @Test("sends what the server's contract asks for, and no other field")
  func request() async throws {
    let network = PretendNetwork(200, Self.empty)
    let change = JournalChange(
      changeID: UUID(), entryID: UUID(), kind: .put, createdAt: Date(timeIntervalSince1970: 1_780_000_000.25),
      utcOffsetMinutes: -480, curriculumID: 4, strategyID: 17, initiatedBy: .self_initiated
    )
    let gone = JournalChange(changeID: UUID(), entryID: UUID(), kind: .delete)
    _ = try await exchange([change, gone], with: network)

    let requests = await network.requests
    let sent = try #require(requests.first)
    let data = try #require(sent.httpBody)
    #expect(sent.url?.absoluteString == "https://example.com/api/v2/journal/sync")
    #expect(sent.httpMethod == "POST")
    #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(body.keys) == ["cursor", "time_zone", "changes"])
    #expect(body["time_zone"] as? String == "Europe/Berlin")
    let changes = try #require(body["changes"] as? [NSDictionary])
    #expect(changes[0] == [
      "kind": "put", "change_id": change.changeID.uuidString, "entry_id": change.entryID.uuidString,
      "created_at": "2026-05-28T20:26:40.250Z", "utc_offset_minutes": -480, "curriculum_id": 4,
      "strategy_id": 17, "initiated_by": "self",
    ])
    #expect(changes[1] == [
      "kind": "delete", "change_id": gone.changeID.uuidString, "entry_id": gone.entryID.uuidString,
    ])
  }

  @Test("strategies go beside the changes, and are read from there")
  func strategies() async throws {
    let (id, other) = (UUID(), UUID())
    let network = PretendNetwork(200, #"""
    {"journal": "\#(Self.journal)", "accepted": [], "rejected": [], "changes": [], "cursor": 0, "more": false,
     "strategies": [{"own_strategy_id": "\#(other.uuidString.lowercased())", "strategy_id": 41, "name": "Ritual",
       "color": "Purple", "phase_id": 1, "created_at": "2026-12-20T15:30:15Z",
       "changed_at": "2026-12-21T15:30:15.123456Z", "archived": true}],
     "rejected_strategies": [{"index": 0, "reason": "bad_name"}]}
    """#)
    let mine = OwnStrategyRecord(
      ownStrategyID: id, name: "Dog walk", color: "Green", phaseID: 2,
      createdAt: Date(timeIntervalSince1970: 1_780_000_000), changedAt: Date(timeIntervalSince1970: 1_780_000_000.25),
      isArchived: false
    )
    let change = JournalChange(changeID: UUID(), entryID: UUID(), kind: .put, ownStrategyID: id)
    let answer = try await exchange([change], strategies: [mine], with: network)

    let data = try #require(await network.requests.first?.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(body["strategies"] as? [NSDictionary] == [[
      "own_strategy_id": id.uuidString, "name": "Dog walk", "color": "Green", "phase_id": 2,
      "created_at": "2026-05-28T20:26:40.000Z", "changed_at": "2026-05-28T20:26:40.250Z", "archived": false,
    ]])
    #expect((body["changes"] as? [NSDictionary])?.first?["own_strategy_id"] as? String == id.uuidString)
    #expect(answer.strategies?.map(\.ownStrategyID) == [other])
    #expect(answer.strategies?.map(\.strategyID) == [41])
    #expect(answer.strategies?.map(\.isArchived) == [true])
    #expect(answer.rejectedStrategies == [.init(index: 0, reason: "bad_name")])
  }

  @Test("reads what the server writes")
  func response() async throws {
    let network = PretendNetwork(200, """
    {"journal": "5e0a0000-0000-4000-8000-00000000000a", "accepted": ["7d0c0000-0000-4000-8000-00000000000b"],
     "rejected": [{"index": 1, "change_id": null, "reason": "malformed"}],
     "changes": [
      {"seq": 1, "change_id": "7d0c0000-0000-4000-8000-00000000000b", "entry_id": "a31f0000-0000-4000-8000-00000000000c",
       "kind": "put", "source": "goblin", "created_at": "2026-12-24T07:30:00.123456Z", "utc_offset_minutes": null,
       "curriculum_id": 4, "secondary_curriculum_id": null, "strategy_id": null, "own_strategy_id": null,
       "initiated_by": "scheduled"},
      {"seq": 2, "change_id": "7d0c0000-0000-4000-8000-00000000000d", "entry_id": "a31f0000-0000-4000-8000-00000000000e",
       "kind": "put", "source": "watch", "created_at": "2026-12-24T07:30:00Z", "utc_offset_minutes": -480,
       "curriculum_id": 4, "secondary_curriculum_id": 5, "strategy_id": 17, "own_strategy_id": null,
       "initiated_by": "self"},
      {"seq": 3, "change_id": "7d0c0000-0000-4000-8000-00000000000f", "entry_id": "a31f0000-0000-4000-8000-00000000000e",
       "kind": "delete", "source": "watch", "created_at": null, "utc_offset_minutes": null, "curriculum_id": null,
       "secondary_curriculum_id": null, "strategy_id": null, "own_strategy_id": null, "initiated_by": null}],
     "cursor": 3, "more": true}
    """)
    let answer = try await exchange(with: network)
    #expect(answer.journal.uuidString == "5E0A0000-0000-4000-8000-00000000000A")
    #expect(answer.rejected == [.init(index: 1, reason: "malformed")])
    #expect(answer.changes.map(\.kind) == [.put, .put, .delete])
    let first = try #require(answer.changes[0].createdAt)
    #expect(abs(first.timeIntervalSince1970 - 1_798_097_400.123) < 0.002)
    #expect(answer.changes[1].createdAt == Date(timeIntervalSince1970: 1_798_097_400))
    #expect(answer.changes[2].createdAt == nil)
    #expect(answer.more)
  }

  @Test("knows what each other answer means", arguments: [
    (401, nil, JournalSyncError.notAllowed),
    (403, nil, .notAllowed),
    (409, nil, .readAgain),
    (410, nil, .gone),
    (413, nil, .tooMany),
    (429, "12", .unavailable(retryAfter: 12)),
    (503, "30", .unavailable(retryAfter: 30)),
    (503, "0", .unavailable(retryAfter: 1)),
    (503, "-5", .unavailable(retryAfter: 1)),
    (503, "99999999999", .unavailable(retryAfter: 86400)),
    (503, "inf", .unavailable(retryAfter: nil)),
    (500, nil, .unavailable(retryAfter: nil)),
    (422, nil, .unavailable(retryAfter: nil)),
    (404, nil, .unavailable(retryAfter: nil)),
  ])
  func failures(status: Int, retryAfter: String?, expected: JournalSyncError) async {
    let network = PretendNetwork(status, "{}", headers: retryAfter.map { ["Retry-After": $0] } ?? [:])
    await #expect(throws: expected) { try await exchange(with: network) }
  }

  @Test("a token never goes over an open connection or to another address")
  func tokenStaysPut() async throws {
    let network = PretendNetwork(200, Self.empty)
    await #expect(throws: URLError.self) { try await exchange(with: network, baseURL: "http://example.com") }
    #expect(await network.requests.isEmpty)

    let address = try #require(URL(string: "https://example.com"))
    let elsewhere = try #require(URL(string: "https://elsewhere.example.com"))
    let session = PrivateSession()
    let redirect = try #require(HTTPURLResponse(url: address, statusCode: 307, httpVersion: nil, headerFields: nil))
    // Made but never started, so nothing is sent.
    let task = URLSession.shared.dataTask(with: address)
    #expect(await session.urlSession(
      .shared, task: task, willPerformHTTPRedirection: redirect, newRequest: URLRequest(url: elsewhere)
    ) == nil)
  }
}

/// Gives one answer and keeps what was asked.
private actor PretendNetwork {
  private let status: Int
  private let body: String
  private let headers: [String: String]
  private(set) var requests: [URLRequest] = []

  init(_ status: Int, _ body: String, headers: [String: String] = [:]) {
    (self.status, self.body, self.headers) = (status, body, headers)
  }

  func send(_ request: URLRequest) throws -> (data: Data, response: HTTPURLResponse) {
    requests.append(request)
    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)
    return try (Data(body.utf8), #require(response))
  }
}
