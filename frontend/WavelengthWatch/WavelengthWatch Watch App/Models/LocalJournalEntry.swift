import Foundation

/// Sync status for local journal entries.
///
/// Tracks whether an entry has been synced to the backend server.
/// Used only when cloud sync is enabled in settings.
enum SyncStatus: String, Codable {
  /// Entry exists only locally, not yet synced to backend.
  case pending

  /// Entry has been successfully synced to backend.
  case synced

  /// Sync attempted but failed; will retry on next sync cycle.
  case failed
}

/// Local journal entry stored in on-device SQLite database.
///
/// This model mirrors the backend `Journal` schema but includes additional
/// metadata for sync tracking. It serves as the primary data source for
/// analytics and journal history, with optional backend sync when enabled.
///
/// ## Design Decisions
/// - `id`: Uses UUID for offline-first creation (no backend dependency)
/// - `serverId`: Backend-assigned ID after successful sync (nil until synced)
/// - `syncStatus`: Tracks sync state for background sync operations
/// - `lastSyncAttempt`: Enables intelligent retry backoff
struct LocalJournalEntry: Codable, Identifiable, Equatable {
  /// Local unique identifier (UUID for offline-first creation).
  let id: UUID

  /// Backend-assigned ID after successful sync. Nil until synced.
  var serverId: Int?

  /// When the entry was created (user's local time).
  let createdAt: Date

  /// Pseudo-unique user identifier derived from device.
  let userID: Int

  /// Primary emotion curriculum ID (optional for REST entries).
  let curriculumID: Int?

  /// Secondary emotion curriculum ID (optional).
  let secondaryCurriculumID: Int?

  /// Self-care strategy ID (optional).
  let strategyID: Int?

  /// The strategy ID to send when syncing: nil for a strategy the user typed
  /// in, which exists only on this watch (see `CustomStrategy.id`).
  var syncableStrategyID: Int? {
    strategyID.flatMap { $0 > 0 ? $0 : nil }
  }

  /// How the entry was initiated.
  let initiatedBy: InitiatedBy

  /// Type of journal entry (emotion or rest).
  let entryType: EntryType

  /// Minutes the wearer's clock was ahead of UTC when they logged this, so the
  /// entry stays on the day they lived it. Nil for entries made before the app
  /// recorded it.
  let utcOffsetMinutes: Int?

  /// Current sync status with backend.
  var syncStatus: SyncStatus

  /// Last time sync was attempted (for retry backoff).
  var lastSyncAttempt: Date?

  /// Number of sync retry attempts (for exponential backoff and max retry limit).
  var retryCount: Int

  /// Creates a new local journal entry with pending sync status.
  ///
  /// - Parameters:
  ///   - id: Local UUID (defaults to new UUID)
  ///   - createdAt: Entry creation timestamp
  ///   - userID: Pseudo-unique user identifier
  ///   - curriculumID: Primary emotion curriculum ID (nil for REST entries)
  ///   - secondaryCurriculumID: Optional secondary emotion
  ///   - strategyID: Optional self-care strategy
  ///   - initiatedBy: Entry initiation source
  ///   - entryType: Type of entry (emotion or rest)
  ///   - utcOffsetMinutes: Offset from UTC when logged (nil if unknown)
  init(
    id: UUID = UUID(),
    createdAt: Date,
    userID: Int,
    curriculumID: Int?,
    secondaryCurriculumID: Int? = nil,
    strategyID: Int? = nil,
    initiatedBy: InitiatedBy = .self_initiated,
    entryType: EntryType = .emotion,
    utcOffsetMinutes: Int? = nil
  ) {
    self.id = id
    self.serverId = nil
    self.createdAt = createdAt
    self.userID = userID
    self.curriculumID = curriculumID
    self.secondaryCurriculumID = secondaryCurriculumID
    self.strategyID = strategyID
    self.initiatedBy = initiatedBy
    self.entryType = entryType
    self.utcOffsetMinutes = utcOffsetMinutes
    self.syncStatus = .pending
    self.lastSyncAttempt = nil
    self.retryCount = 0
  }

  /// Creates an entry from a backend response after successful sync.
  ///
  /// - Parameters:
  ///   - response: Backend response model
  ///   - localEntry: Original local entry being synced
  /// - Returns: Updated entry with server ID and synced status
  static func synced(
    from response: JournalResponseModel,
    localEntry: LocalJournalEntry
  ) -> LocalJournalEntry {
    var entry = localEntry
    entry.serverId = response.id
    entry.syncStatus = .synced
    entry.lastSyncAttempt = Date()
    return entry
  }
}

// MARK: - Hashable

extension LocalJournalEntry: Hashable {
  func hash(into hasher: inout Hasher) {
    hasher.combine(id)
  }
}

// MARK: - CustomStringConvertible

extension LocalJournalEntry: CustomStringConvertible {
  var description: String {
    "LocalJournalEntry(id: \(id.uuidString.prefix(8))..., curriculum: \(curriculumID), sync: \(syncStatus))"
  }
}
