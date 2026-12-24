import SwiftUI

/// Erases what the account holds. This screen asks once and its alert again.
/// Then it asks about the copy on this watch, which stays unless the person
/// says otherwise.
struct EraseDataView: View {
  @EnvironmentObject private var account: AccountViewModel
  @Environment(\.dismiss) private var dismiss
  @State private var isConfirming = false
  @State private var isConfirmingHere = false

  var body: some View {
    ScrollView {
      VStack(spacing: 10) {
        switch account.erasure {
        case .idle:
          Text("Delete every entry in your account? This includes entries you added in other apps.")
          Text("The entries on this watch stay.")
          eraseButton("Delete my data")
        case .working:
          ProgressView("Deleting")
        case let .failed(error):
          Text(Self.message(for: error))
          eraseButton("Try again")
        case let .erased(entriesHere):
          Text("Your account's WavelengthWatch data is deleted, and you're signed out.")
          if let entriesHere {
            askAboutThisWatch(entriesHere)
          } else {
            Button("Done") { dismiss() }
          }
          deleteAccountLink
        case let .notErasedHere(entriesHere):
          Text("Couldn't delete the entries on this watch.")
          askAboutThisWatch(entriesHere)
        case .erasedHereToo:
          Text("The entries on this watch are deleted too.")
          Button("Done") { dismiss() }
          deleteAccountLink
        }
      }
      .font(.footnote)
      .multilineTextAlignment(.center)
      .frame(maxWidth: .infinity)
      .padding(.horizontal, 4)
    }
    // Each step starts at its top, or what just happened would be out of sight.
    .id(account.erasure)
    .navigationTitle("Delete data")
    .navigationBarTitleDisplayMode(.inline)
    // What it comes to has to be seen.
    .navigationBarBackButtonHidden(account.erasure == .working)
    .alert("Delete it for good?", isPresented: $isConfirming) {
      Button("Delete", role: .destructive) {
        // Goes on if the app is put away.
        Task { await account.eraseData() }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Nobody can bring it back.")
    }
    .alert("Delete the only copy?", isPresented: $isConfirmingHere) {
      Button("Delete", role: .destructive) {
        Task { await account.eraseEntriesHere() }
      }
      Button("Keep", role: .cancel) {}
    } message: {
      Text("Nobody can bring it back.")
    }
  }

  /// Here too, because the account's own button went with the sign-in.
  @ViewBuilder
  private var deleteAccountLink: some View {
    if account.deletionPage != nil {
      NavigationLink("Delete my whole account") { DeleteAccountView() }
    }
  }

  private func eraseButton(_ title: String) -> some View {
    Button(title, role: .destructive) { isConfirming = true }
  }

  @ViewBuilder
  private func askAboutThisWatch(_ entries: Int) -> some View {
    Text(Self.question(entries: entries))
    Button("Keep them") { dismiss() }
    Button("Delete from this watch", role: .destructive) { isConfirmingHere = true }
  }

  static func question(entries: Int) -> String {
    let copy = entries == 1 ? "1 entry is" : "\(entries) entries are"
    return "\(copy) still on this watch, maybe the only copy. Delete them here too? Strategies you added stay."
  }

  static func message(for error: AccountDataError) -> String {
    switch error {
    case .notAllowed:
      "Your sign-in wasn't accepted, so this try deleted nothing. Sign out, then sign in again."
    case .tooMany, .unavailable:
      "Can't tell whether your data was deleted. Nothing changed on this watch. Check your connection."
    }
  }
}
