import Foundation

/// Protocol for sync settings persistence.
///
/// Abstracts UserDefaults access for testing purposes.
protocol SyncSettingsPersisting {
  func bool(forKey key: String) -> Bool
  func set(_ value: Bool, forKey key: String)
  func double(forKey key: String) -> Double
  func set(_ value: Double, forKey key: String)
  func removeObject(forKey key: String)
}

extension UserDefaults: SyncSettingsPersisting {}

/// Manages user preferences for cloud sync feature.
///
/// This class provides a clean API for accessing the "Sync to Cloud" toggle
/// and related settings. All storage operations go through the persistence
/// protocol for testability.
///
/// ## Default Behavior
/// - `cloudSyncEnabled`: `false` (local-only by default, per spec)
/// - `hasCompletedInitialMigration`: `false` (triggers migration check on first launch)
/// - `hasCompletedOnboarding`: `false` (shows onboarding on first launch)
///
/// ## Privacy Design
/// Cloud sync is opt-in, respecting user privacy. Journal entries are stored
/// locally by default and only synced to the backend when explicitly enabled.
final class SyncSettings {
  /// UserDefaults key for cloud sync toggle.
  static let cloudSyncEnabledKey = "com.wavelengthwatch.cloudSyncEnabled"

  /// UserDefaults key for tracking initial migration completion.
  static let initialMigrationCompletedKey = "com.wavelengthwatch.initialMigrationCompleted"

  /// UserDefaults key for tracking last sync timestamp.
  static let lastSyncTimestampKey = "com.wavelengthwatch.lastSyncTimestamp"

  /// UserDefaults key for tracking onboarding completion.
  static let onboardingCompletedKey = "com.wavelengthwatch.onboardingCompleted"

  /// Whether this app can sign someone in, whose journal then syncs through
  /// `JournalSync` instead.
  private static let appHasAccounts = AppConfiguration().signIn != nil

  private let persistence: SyncSettingsPersisting
  private let isReplaced: Bool

  /// Creates a SyncSettings instance with the specified persistence layer.
  ///
  /// - Parameters:
  ///   - persistence: Storage backend
  ///   - isReplaced: Whether signing in has taken over from this kind of sync
  init(persistence: SyncSettingsPersisting, isReplaced: Bool = false) {
    self.persistence = persistence
    self.isReplaced = isReplaced
  }

  /// The settings this app runs with.
  convenience init() {
    self.init(persistence: UserDefaults.standard, isReplaced: Self.appHasAccounts)
  }

  /// Whether cloud sync is enabled.
  ///
  /// When `true`, journal entries are synced to the backend server.
  /// When `false`, entries remain local-only.
  ///
  /// Default: `false` (privacy-first design), and always `false` once signing
  /// in has taken over. The stored choice stays, for going back a version.
  var cloudSyncEnabled: Bool {
    get { !isReplaced && persistence.bool(forKey: Self.cloudSyncEnabledKey) }
    set { persistence.set(newValue, forKey: Self.cloudSyncEnabledKey) }
  }

  /// Whether the initial data migration has been completed.
  ///
  /// On first launch after enabling sync, existing backend entries
  /// are imported to the local database. This flag prevents duplicate imports.
  var hasCompletedInitialMigration: Bool {
    get { persistence.bool(forKey: Self.initialMigrationCompletedKey) }
    set { persistence.set(newValue, forKey: Self.initialMigrationCompletedKey) }
  }

  /// Last successful sync timestamp (stored as TimeInterval since 1970).
  ///
  /// Used for incremental sync operations to fetch only new entries.
  var lastSyncTimestamp: Date? {
    get {
      let interval = persistence.double(forKey: Self.lastSyncTimestampKey)
      return interval > 0 ? Date(timeIntervalSince1970: interval) : nil
    }
    set {
      if let date = newValue {
        persistence.set(date.timeIntervalSince1970, forKey: Self.lastSyncTimestampKey)
      } else {
        persistence.removeObject(forKey: Self.lastSyncTimestampKey)
      }
    }
  }

  /// Whether the user has completed the onboarding flow.
  ///
  /// On first launch, the app shows an onboarding screen that explains
  /// the privacy implications of local-only vs cloud-synced storage.
  /// This flag tracks whether the user has seen and completed onboarding.
  ///
  /// Default: `false` (shows onboarding on first launch)
  var hasCompletedOnboarding: Bool {
    get { persistence.bool(forKey: Self.onboardingCompletedKey) }
    set { persistence.set(newValue, forKey: Self.onboardingCompletedKey) }
  }

  /// Resets all sync settings to defaults.
  ///
  /// Used for testing and when user wants to start fresh.
  func reset() {
    persistence.removeObject(forKey: Self.cloudSyncEnabledKey)
    persistence.removeObject(forKey: Self.initialMigrationCompletedKey)
    persistence.removeObject(forKey: Self.lastSyncTimestampKey)
    persistence.removeObject(forKey: Self.onboardingCompletedKey)
  }
}
