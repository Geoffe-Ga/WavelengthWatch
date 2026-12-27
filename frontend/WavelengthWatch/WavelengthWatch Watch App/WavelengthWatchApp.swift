//
//  WavelengthWatchApp.swift
//  WavelengthWatch Watch App
//
//  Created by Geoff Gallinger on 9/10/25.
//

import SwiftUI
import UserNotifications

@main
struct WavelengthWatch_Watch_AppApp: App {
  // MARK: - Dependency Ownership

  //
  // All app-wide ObservableObject ownership roots here so ContentView
  // can stay a thin composition shell holding only its own @State and
  // forwarding the dependencies into the view hierarchy.

  @StateObject private var notificationDelegate: NotificationDelegate = {
    let delegate = NotificationDelegate()
    // Register delegate immediately upon creation to avoid race condition
    NotificationDelegateShim.shared.delegate = delegate
    UNUserNotificationCenter.current().delegate = NotificationDelegateShim.shared
    return delegate
  }()

  @StateObject private var viewModel: ContentViewModel
  @StateObject private var flowCoordinator: FlowCoordinator
  @StateObject private var syncSettingsViewModel: SyncSettingsViewModel
  @StateObject private var networkMonitor: NetworkMonitor
  @StateObject private var journalQueue: JournalQueue
  @StateObject private var syncService: JournalSyncService
  @StateObject private var navigationViewModel: NavigationViewModel
  /// Single source of truth for root-level transient presentations
  /// (menu / onboarding / storage error today; journal feedback, flow
  /// review, and log-confirmation fold in via #406 / #407). No
  /// dependencies, so it is constructed inline rather than through
  /// `ContentViewDependencies`.
  @StateObject private var accountViewModel: AccountViewModel
  @StateObject private var presentationCoordinator = PresentationCoordinator()
  @StateObject private var tipViewModel = TipViewModel(store: AppStoreTips())

  @Environment(\.scenePhase) private var scenePhase

  private let journalClient: JournalClientProtocol
  private let journalRepository: JournalRepositoryProtocol
  private let catalogRepository: CatalogRepositoryProtocol

  init() {
    let deps = ContentViewDependencies.live()
    _viewModel = StateObject(wrappedValue: deps.viewModel)
    _flowCoordinator = StateObject(wrappedValue: deps.flowCoordinator)
    _syncSettingsViewModel = StateObject(wrappedValue: deps.syncSettingsViewModel)
    _networkMonitor = StateObject(wrappedValue: deps.networkMonitor)
    _journalQueue = StateObject(wrappedValue: deps.journalQueue)
    _syncService = StateObject(wrappedValue: deps.syncService)
    _navigationViewModel = StateObject(wrappedValue: deps.navigationViewModel)
    _accountViewModel = StateObject(wrappedValue: deps.accountViewModel)
    self.journalClient = deps.journalClient
    self.journalRepository = deps.journalRepository
    self.catalogRepository = deps.catalogRepository
    configureNotificationCategories()
    configureTestMode()
  }

  private func configureTestMode() {
    #if DEBUG
    // Reset onboarding for UI tests
    if ProcessInfo.processInfo.arguments.contains("RESET_ONBOARDING") {
      SyncSettings().reset()
    }
    #endif
  }

  private func configureNotificationCategories() {
    let logEmotionsAction = UNNotificationAction(
      identifier: "LOG_EMOTIONS",
      title: "Log Emotions",
      options: [.foreground]
    )

    let category = UNNotificationCategory(
      identifier: "JOURNAL_CHECKIN",
      actions: [logEmotionsAction],
      intentIdentifiers: [],
      options: []
    )

    UNUserNotificationCenter.current().setNotificationCategories([category])
  }

  var body: some Scene {
    WindowGroup {
      ContentView(
        journalClient: journalClient,
        journalRepository: journalRepository,
        catalogRepository: catalogRepository
      )
      .environmentObject(viewModel)
      .environmentObject(flowCoordinator)
      .environmentObject(syncSettingsViewModel)
      .environmentObject(networkMonitor)
      .environmentObject(journalQueue)
      .environmentObject(syncService)
      .environmentObject(navigationViewModel)
      .environmentObject(accountViewModel)
      .environmentObject(notificationDelegate)
      .environmentObject(presentationCoordinator)
      .environmentObject(tipViewModel)
      .task { await tipViewModel.listen() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { accountViewModel.journalSync?.syncSoon() }
    }
  }
}

// MARK: - Notification Handling

struct ScheduledNotification: Equatable {
  let scheduleId: String
  let initiatedBy: InitiatedBy
}

@MainActor
final class NotificationDelegate: ObservableObject {
  @Published var scheduledNotificationReceived: ScheduledNotification?

  func handleNotificationResponse(_ response: UNNotificationResponse) {
    let userInfo = response.notification.request.content.userInfo

    if let scheduleId = userInfo["scheduleId"] as? String,
       let initiatedByString = userInfo["initiatedBy"] as? String,
       initiatedByString == "scheduled"
    {
      scheduledNotificationReceived = ScheduledNotification(
        scheduleId: scheduleId,
        initiatedBy: .scheduled
      )
    }
  }

  func clearNotificationState() {
    scheduledNotificationReceived = nil
  }
}

/// Shim to bridge UNUserNotificationCenterDelegate to our NotificationDelegate
final class NotificationDelegateShim: NSObject, UNUserNotificationCenterDelegate {
  static let shared = NotificationDelegateShim()
  weak var delegate: NotificationDelegate?

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    Task { @MainActor in
      delegate?.handleNotificationResponse(response)
      completionHandler()
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .sound])
  }
}
