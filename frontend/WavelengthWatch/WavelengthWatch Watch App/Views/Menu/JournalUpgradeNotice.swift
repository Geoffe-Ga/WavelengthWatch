import SwiftUI

/// Says in the menu that the journal couldn't be prepared for sync, and that
/// nothing is lost.
struct JournalUpgradeNotice: View {
  static let title = "Journal not updated"
  static let message = """
  Your entries are safe and logging works as before. \
  The app will try again the next time it starts.
  """

  /// The failing step, so a screenshot of the watch is enough to diagnose it.
  let reason: String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Label(Self.title, systemImage: "exclamationmark.triangle")
        .font(.headline)
      Text(Self.message)
        .font(.footnote)
      Text(reason)
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
    .padding(.vertical, 4)
    .accessibilityElement(children: .combine)
  }
}
