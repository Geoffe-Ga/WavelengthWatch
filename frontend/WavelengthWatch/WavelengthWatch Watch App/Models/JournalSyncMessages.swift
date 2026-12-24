import Foundation

/// One change to one entry, as `/api/v2/journal/sync` takes and lists it.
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
  /// How far this watch has read; 0 asks for everything.
  let cursor: Int
  let changes: [JournalChange]
}

struct JournalSyncResponse: Codable, Equatable {
  struct Rejection: Codable, Equatable {
    let changeID: UUID
    let reason: String

    enum CodingKeys: String, CodingKey {
      case reason
      case changeID = "change_id"
    }
  }

  let accepted: [UUID]
  let rejected: [Rejection]
  let changes: [JournalChange]
  let cursor: Int
  let more: Bool
}
