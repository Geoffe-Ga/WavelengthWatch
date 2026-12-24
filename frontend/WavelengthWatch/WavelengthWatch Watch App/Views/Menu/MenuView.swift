import SwiftUI

struct MenuView: View {
  let journalClient: JournalClientProtocol
  @ObservedObject var syncSettingsViewModel: SyncSettingsViewModel
  @ObservedObject var journalQueue: JournalQueue
  @ObservedObject var syncService: JournalSyncService
  @ObservedObject var networkMonitor: NetworkMonitor
  @Binding var isPresented: Bool
  @EnvironmentObject private var viewModel: ContentViewModel
  @EnvironmentObject private var flowCoordinator: FlowCoordinator
  @State private var showingStartPrompt = false

  /// Says that a safe copy of the journal couldn't be made, so its update is
  /// on hold. The cause is included so it can be read off the watch.
  static func syncUpgradeMessage(reason: String) -> String {
    "Your entries are still here and logging works. A safe copy of your journal couldn't be made, "
      + "so its update is on hold. The app tries again each time it starts."
      + "\n\nDetails: \(reason)"
  }

  var body: some View {
    List {
      // Log Emotion uses sheet presentation for modal flow
      // (other menu items use NavigationLink for settings navigation)
      Button {
        // Guard: Ensure catalog hasn't been cleared between button tap and sheet presentation
        if viewModel.layers.count > 0 {
          showingStartPrompt = true
        }
      } label: {
        Label("Log Emotion", systemImage: "heart.text.square")
      }
      .disabled(viewModel.layers.count == 0)
      .accessibilityLabel("Log your current emotion")
      .accessibilityHint("Opens emotion logging flow")

      if let reason = viewModel.journalSyncUpgradeFailure {
        Label {
          Text(Self.syncUpgradeMessage(reason: reason))
            .font(.footnote)
        } icon: {
          Image(systemName: "exclamationmark.triangle")
            .foregroundColor(.yellow)
        }
        .accessibilityElement(children: .combine)
      }

      NavigationLink(destination: OwnStrategiesView()) {
        Label("My Strategies", systemImage: "star")
      }

      NavigationLink(destination: ScheduleSettingsView()) {
        Label("Schedules", systemImage: "clock")
      }

      NavigationLink(destination: AnalyticsView(
        journalRepository: viewModel.journalRepository,
        catalogRepository: viewModel.catalogRepository,
        catalog: viewModel.loadedCatalog,
        usesLocalStrategyData: viewModel.needsLocalStrategyAnalytics
      )) {
        Label("Analytics", systemImage: "chart.bar")
      }

      NavigationLink(destination: SyncSettingsView(viewModel: syncSettingsViewModel)) {
        Label("Sync Settings", systemImage: "arrow.triangle.2.circlepath")
      }

      NavigationLink(destination: SyncStatusView(
        queue: journalQueue,
        syncService: syncService,
        networkMonitor: networkMonitor
      )) {
        HStack {
          Label("Sync Status", systemImage: "icloud.and.arrow.up")
          Spacer()
          if journalQueue.pendingCount > 0 {
            Text("\(journalQueue.pendingCount)")
              .font(.caption2.monospacedDigit())
              .foregroundColor(.yellow)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(
                Capsule().fill(Color.yellow.opacity(0.2))
              )
              .accessibilityLabel("\(journalQueue.pendingCount) entries waiting to sync")
          }
        }
      }

      NavigationLink(destination: ConceptExplainerView()) {
        Label("About Archetypal Wavelength", systemImage: "book")
      }
    }
    .navigationTitle("Menu")
    .navigationBarTitleDisplayMode(.inline)
    .alert("Select your primary emotion", isPresented: $showingStartPrompt) {
      Button("Continue") {
        flowCoordinator.startPrimarySelection()
        // Dismiss menu sheet when flow starts (fixes #156)
        isPresented = false
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Navigate to any emotion and tap to log it.")
    }
  }
}
