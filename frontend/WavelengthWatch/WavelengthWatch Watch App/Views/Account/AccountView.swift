import SwiftUI

/// Signing in and out. Reached from the menu.
struct AccountView: View {
  @EnvironmentObject private var account: AccountViewModel
  @State private var isConfirmingSignOut = false

  var body: some View {
    List {
      switch account.state {
      case .signedOut, .waiting:
        Text("Everything works without an account. Your entries stay on this watch.")
          .font(.footnote)
          .foregroundStyle(WLColorTokens.secondaryText)
        signInLink("Sign in")
      case let .needsSignIn(person):
        Text("Your sign-in ended. Your entries are still on this watch.")
          .font(.footnote)
          .foregroundStyle(WLColorTokens.secondaryText)
        name(of: person)
        signInLink("Sign in again")
      case let .signedIn(person):
        name(of: person)
        Button("Sign out", role: .destructive) { isConfirmingSignOut = true }
      }
    }
    .navigationTitle("Account")
    .navigationBarTitleDisplayMode(.inline)
    .alert("Sign out?", isPresented: $isConfirmingSignOut) {
      Button("Sign out", role: .destructive) {
        Task { await account.signOut() }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Your entries stay on this watch.")
    }
  }

  private func signInLink(_ title: String) -> some View {
    NavigationLink {
      SignInView()
    } label: {
      Label(title, systemImage: "person.crop.circle.badge.plus")
        .foregroundStyle(WLColorTokens.interactiveAccent)
    }
  }

  @ViewBuilder
  private func name(of person: SignInAccount) -> some View {
    if let email = person.email {
      Text(email)
        .font(.footnote)
        .lineLimit(2)
        .minimumScaleFactor(0.7)
    }
  }
}
