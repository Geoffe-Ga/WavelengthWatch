import SwiftUI

/// Where the signed-in person's entries are.
struct JournalSyncSection: View {
  @ObservedObject var sync: JournalSync
  @State private var isConfirmingNewJournal = false

  var body: some View {
    Section {
      HStack(spacing: 8) {
        if sync.status == .sending { ProgressView().frame(width: 16, height: 16) }
        VStack(alignment: .leading, spacing: 2) {
          Text(Self.summary(sync.status, sync.counts))
            .font(.footnote)
          if let date = sync.lastSync, Self.showsLastSync(sync.status) {
            TimelineView(.everyMinute) { _ in
              Text(Self.lastSync(date, now: Date()))
                .font(.caption2)
                .foregroundStyle(WLColorTokens.secondaryText)
            }
          }
        }
      }
      .accessibilityElement(children: .combine)

      switch sync.status {
      case .waiting(_, canAsk: true):
        Button("Try now") { sync.syncSoon(isAsked: true) }
      case .gone, .maybeGone:
        Button("Send as a new journal") { isConfirmingNewJournal = true }
      case .differentAccount:
        Button("Use this account instead") { isConfirmingNewJournal = true }
      default:
        EmptyView()
      }
    }
    .alert("Send every entry?", isPresented: $isConfirmingNewJournal) {
      Button("Send") {
        // What went wrong is in its status.
        Task { try? await sync.startNewJournal() }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        "Every entry and strategy of yours on this watch goes to the account you're signed in to. "
          + "Do this only if they are all yours."
      )
    }

    if !sync.refusals.isEmpty || !sync.refusedStrategies.isEmpty {
      Section("Not stored") {
        ForEach(sync.refusedStrategies) { refusal in
          VStack(alignment: .leading, spacing: 2) {
            Text(refusal.name)
              .font(.caption2)
              .foregroundStyle(WLColorTokens.secondaryText)
            Text(Self.explanation(ofStrategy: refusal.reason))
              .font(.footnote)
          }
          .accessibilityElement(children: .combine)
        }
        ForEach(sync.refusals) { refusal in
          VStack(alignment: .leading, spacing: 2) {
            if let date = refusal.date {
              Text(date, format: .dateTime.year().month().day().hour().minute())
                .font(.caption2)
                .foregroundStyle(WLColorTokens.secondaryText)
            }
            Text(Self.explanation(of: refusal.reason))
              .font(.footnote)
          }
          .accessibilityElement(children: .combine)
        }
      }
    }
  }

  /// Not once the entries here and the account have parted.
  static func showsLastSync(_ status: JournalSync.Status) -> Bool {
    switch status {
    case .idle, .sending, .upToDate, .waiting, .notAllowed: true
    case .differentAccount, .gone, .maybeGone: false
    }
  }

  static func lastSync(_ date: Date, now: Date) -> String {
    guard now.timeIntervalSince(date) >= 60 else { return "Synced just now." }
    let formatter = RelativeDateTimeFormatter()
    formatter.locale = Locale(identifier: "en_US")
    return "Synced \(formatter.localizedString(for: date, relativeTo: now))."
  }

  static func summary(_ status: JournalSync.Status, _ counts: JournalSync.Counts) -> String {
    let safe = if counts.total == 0 {
      "No entries yet."
    } else if counts.stored == counts.total {
      counts.total == 1
        ? "Your entry is safe in your account."
        : "All \(counts.total) entries are safe in your account."
    } else {
      "\(counts.stored) of \(counts.total) entries are safe in your account."
    }
    return switch status {
    case .idle, .upToDate:
      safe
    case .sending:
      counts.stored < counts.total ? "Sending: \(counts.stored) of \(counts.total) entries." : "Checking for changes."
    case .waiting:
      safe + " The last sync didn't finish. It tries again by itself."
    case .notAllowed:
      "Your sign-in wasn't accepted. Sign out, then sign in again. Your entries are still on this watch."
    case .differentAccount:
      "The \(counts.total == 0 ? "strategies" : "entries") on this watch go with another account, so nothing is sent. Sign in to that account to sync."
    case .gone:
      "Your journal was erased from your account. "
        + (counts.total == 0 ? "" : "Your entries are still on this watch. ") + "Nothing is sent."
    case .maybeGone:
      "You asked to delete your data, and no answer came. Nothing is sent. Delete it again to be sure."
    }
  }

  static func explanation(ofStrategy reason: String) -> String {
    switch reason {
    case "bad_name": "The account can't use its name. Try another one."
    case "strategies_full": "Your account has no room for more strategies."
    default: explanation(of: reason)
    }
  }

  /// Everything refused stays on the watch.
  static func explanation(of reason: String) -> String {
    switch reason {
    case "bad_date": "Its date is before 2020 or in the future."
    case "bad_offset": "Its time zone isn't one the account knows."
    case "unknown_feeling": "The account doesn't know its feeling."
    case "unknown_strategy": "The account doesn't know its strategy."
    case "journal_full": "Your account has no room for more entries."
    default: "The account couldn't read it (\(reason))."
    }
  }
}
