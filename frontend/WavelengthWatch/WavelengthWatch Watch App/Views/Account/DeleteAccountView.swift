import SwiftUI

/// Says what deleting the whole account does, and where to do it.
struct DeleteAccountView: View {
  @EnvironmentObject private var account: AccountViewModel

  var body: some View {
    ScrollView {
      VStack(spacing: 10) {
        Text("This also ends your sign-in to every other app that uses this account.")
        if case .signedIn = account.state {
          Text("Delete your WavelengthWatch data first. You can't sign in to do it afterwards.")
        }
        Text("The entries on this watch stay.")
        if let page = account.deletionPage {
          Text("To delete your account, open this page on your phone or computer:")
          TypedAddress(url: page)
          if let picture = QRCode(page.absoluteString) {
            Text("or scan")
            // Last, and no taller than what shows under the title, so that
            // scrolling to the end shows all of it.
            QRCodeView(code: picture)
              .containerRelativeFrame(.vertical) { height, _ in height * 0.95 }
              .accessibilityLabel("QR code that opens the page")
          }
        }
      }
      .font(.footnote)
      .multilineTextAlignment(.center)
      .frame(maxWidth: .infinity)
      .padding(.horizontal, 4)
    }
    .navigationTitle("Delete account")
    .navigationBarTitleDisplayMode(.inline)
  }
}
