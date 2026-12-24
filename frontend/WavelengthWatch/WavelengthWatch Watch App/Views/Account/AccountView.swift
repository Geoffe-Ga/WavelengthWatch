import SwiftUI

/// Everything about the account: signing in and out, what is stored, and
/// taking or erasing it. Reached from the menu.
struct AccountView: View {
  static let privacyPolicy = "wavelengthwatch.app/privacy"

  private enum Destination: Hashable {
    case signIn, download, eraseData, deleteAccount
  }

  @EnvironmentObject private var account: AccountViewModel
  @State private var isConfirmingSignOut = false
  @State private var destination: Destination?

  var body: some View {
    List {
      switch account.state {
      case .signedOut, .waiting:
        Text("Everything works without an account. Your entries stay on this watch.")
          .font(.footnote)
          .foregroundStyle(WLColorTokens.secondaryText)
        if account.journalSync != nil {
          Text("Once you sign in, every entry is also kept in your account.")
            .font(.footnote)
            .foregroundStyle(WLColorTokens.secondaryText)
        }
        signInButton("Sign in")
      case let .needsSignIn(person):
        Text("Your sign-in ended. Your entries are still on this watch.")
          .font(.footnote)
          .foregroundStyle(WLColorTokens.secondaryText)
        name(of: person)
        signInButton("Sign in again")
        deleteAccountButton
      case let .signedIn(person):
        name(of: person)
        if let sync = account.journalSync { JournalSyncSection(sync: sync) }
        dataButtons
      }

      Section {
        VStack(alignment: .leading, spacing: 2) {
          Text("Privacy policy")
          Text(Self.privacyPolicy)
            .foregroundStyle(WLColorTokens.secondaryText)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
      }
    }
    .navigationTitle("Account")
    .navigationBarTitleDisplayMode(.inline)
    // On the list and not in a row: signing in or out changes the rows, and a
    // screen opened by a row that goes away can close with it.
    .navigationDestination(item: $destination) { destination in
      switch destination {
      case .signIn: SignInView()
      case .download: DownloadDataView()
      case .eraseData: EraseDataView()
      case .deleteAccount: DeleteAccountView()
      }
    }
    .alert("Sign out?", isPresented: $isConfirmingSignOut) {
      Button("Sign out", role: .destructive) {
        Task { await account.signOut() }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Your entries stay on this watch.")
    }
  }

  private var dataButtons: some View {
    Section {
      Button("Download my data") {
        account.forgetDownload()
        destination = .download
      }
      Button("Sign out") { isConfirmingSignOut = true }
      Button("Delete my WavelengthWatch data", role: .destructive) {
        account.prepareErasure()
        destination = .eraseData
      }
      deleteAccountButton
    }
  }

  @ViewBuilder
  private var deleteAccountButton: some View {
    if account.deletionPage != nil {
      Button("Delete my whole account", role: .destructive) { destination = .deleteAccount }
    }
  }

  private func signInButton(_ title: String) -> some View {
    Button { destination = .signIn } label: {
      Label(title, systemImage: "person.crop.circle.badge.plus")
        .foregroundStyle(WLColorTokens.interactiveAccent)
    }
  }

  @ViewBuilder
  private func name(of person: SignInAccount) -> some View {
    if let email = person.email {
      Text(email)
        .font(.footnote)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .truncationMode(.middle)
    }
  }
}
