import SwiftUI

/// Signing in and out. Reached from the menu.
struct AccountView: View {
  @EnvironmentObject private var account: AccountViewModel
  @State private var isConfirmingSignOut = false
  @State private var isSigningIn = false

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
      case let .signedIn(person):
        name(of: person)
        if let sync = account.journalSync { JournalSyncSection(sync: sync) }
        Button("Sign out", role: .destructive) { isConfirmingSignOut = true }
      }
    }
    .navigationTitle("Account")
    .navigationBarTitleDisplayMode(.inline)
    // On the list and not in a row: signing in changes the rows, and a screen
    // opened by a row that goes away can close with it.
    .navigationDestination(isPresented: $isSigningIn) { SignInView() }
    .alert("Sign out?", isPresented: $isConfirmingSignOut) {
      Button("Sign out", role: .destructive) {
        Task { await account.signOut() }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Your entries stay on this watch.")
    }
  }

  private func signInButton(_ title: String) -> some View {
    Button { isSigningIn = true } label: {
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
