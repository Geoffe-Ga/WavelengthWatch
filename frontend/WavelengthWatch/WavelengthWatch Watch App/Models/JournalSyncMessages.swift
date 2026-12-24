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
  /// One that the person added, which has no number that others know.
  var ownStrategyID: UUID?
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
    case ownStrategyID = "own_strategy_id"
    case initiatedBy = "initiated_by"
  }
}

/// A strategy that the person added or kept, as it stands.
struct OwnStrategyRecord: Codable, Equatable {
  let ownStrategyID: UUID
  /// The number of one that used to be built in.
  var strategyID: Int?
  var name: String
  var color: String
  var phaseID: Int
  let createdAt: Date
  /// The latest change is the one that shows.
  var changedAt: Date
  /// Holds for good, on every device.
  var isArchived: Bool

  enum CodingKeys: String, CodingKey {
    case name, color
    case ownStrategyID = "own_strategy_id"
    case strategyID = "strategy_id"
    case phaseID = "phase_id"
    case createdAt = "created_at"
    case changedAt = "changed_at"
    case isArchived = "archived"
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
  /// The person's own that wait. With an empty list the answer has them all,
  /// and with none it says nothing of them.
  var strategies: [OwnStrategyRecord]?

  enum CodingKeys: String, CodingKey {
    case journal, cursor, changes, strategies
    case timeZone = "time_zone"
  }
}

struct JournalSyncResponse: Codable, Equatable {
  struct Rejection: Codable, Equatable {
    /// Its place in the request.
    let index: Int
    let reason: String
  }

  let journal: UUID
  let accepted: [UUID]
  let rejected: [Rejection]
  let changes: [JournalChange]
  let cursor: Int
  let more: Bool
  /// All of the person's own, if the request asked.
  var strategies: [OwnStrategyRecord]?
  var rejectedStrategies: [Rejection]?

  enum CodingKeys: String, CodingKey {
    case journal, accepted, rejected, changes, cursor, more, strategies
    case rejectedStrategies = "rejected_strategies"
  }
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
