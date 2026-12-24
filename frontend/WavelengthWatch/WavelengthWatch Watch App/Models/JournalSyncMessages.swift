import Foundation

// What the watch and `/api/v2/journal/sync` say to each other. The rules are in
// `backend/docs/journal-sync.md`.

/// One change to one entry.
struct JournalChange: Codable, Equatable {
  enum Kind: String, Codable { case put, delete }

  let changeID: UUID
  let entryID: UUID
  let kind: Kind
  var createdAt: Date?
  var utcOffsetMinutes: Int?
  var curriculumID: Int?
  var secondaryCurriculumID: Int?
  var strategyID: Int?
  var initiatedBy: InitiatedBy?
  /// Where the change came from. Only the server says so.
  var source: String?

  enum CodingKeys: String, CodingKey {
    case kind, source
    case changeID = "change_id"
    case entryID = "entry_id"
    case createdAt = "created_at"
    case utcOffsetMinutes = "utc_offset_minutes"
    case curriculumID = "curriculum_id"
    case secondaryCurriculumID = "secondary_curriculum_id"
    case strategyID = "strategy_id"
    case initiatedBy = "initiated_by"
  }
}

struct JournalSyncRequest: Codable, Equatable {
  /// The journal this watch has a copy of. Nil until the server names one.
  let journal: UUID?
  /// How far this watch has read; 0 asks for everything.
  let cursor: Int
  /// For entries that don't say how far they were from UTC.
  let timeZone: String
  let changes: [JournalChange]

  enum CodingKeys: String, CodingKey {
    case journal, cursor, changes
    case timeZone = "time_zone"
  }
}

struct JournalSyncResponse: Codable, Equatable {
  struct Rejection: Codable, Equatable {
    /// The change's place in the request.
    let index: Int
    let reason: String
  }

  let journal: UUID
  let accepted: [UUID]
  let rejected: [Rejection]
  let changes: [JournalChange]
  let cursor: Int
  let more: Bool
}

/// Why there was no answer that can be used.
enum JournalSyncError: Error, Equatable {
  /// The sign-in isn't accepted, or may not write.
  case notAllowed
  /// The journal was put back from a backup and must be read again.
  case readAgain
  /// The journal this watch has a copy of was erased.
  case gone
  /// More changes at once than the server takes.
  case tooMany
  /// Anything that may pass. The server can say how long to wait.
  case unavailable(retryAfter: TimeInterval?)
}
