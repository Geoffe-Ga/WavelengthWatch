import SwiftUI

/// Fetches everything the account holds, and hands it to the share sheet.
struct DownloadDataView: View {
  @EnvironmentObject private var account: AccountViewModel
  /// Changing it tries again.
  @State private var attempt = 0

  var body: some View {
    ScrollView {
      VStack(spacing: 10) {
        switch account.download {
        case .idle, .working:
          ProgressView("Getting your data")
        case let .ready(file):
          Text("This file has every entry in your account. Choose where to send it.")
          ShareLink(item: file) {
            Label("Share the file", systemImage: "square.and.arrow.up")
          }
        case let .failed(error):
          Text(Self.message(for: error))
          Button("Try again") {
            account.forgetDownload()
            attempt += 1
          }
        }
      }
      .font(.footnote)
      .multilineTextAlignment(.center)
      .frame(maxWidth: .infinity)
      .padding(.horizontal, 4)
    }
    .navigationTitle("My data")
    .navigationBarTitleDisplayMode(.inline)
    // Leaving the screen cancels this, which stops the download.
    .task(id: attempt) {
      // It is ready already when the share sheet closes.
      if account.download == .idle { await account.downloadData() }
    }
  }

  static func message(for error: AccountDataError) -> String {
    switch error {
    case .notAllowed: "Your sign-in wasn't accepted. Sign out, then sign in again."
    case .tooMany: "That was a lot of downloads. Try again in a minute."
    case .unavailable: "Can't get your data right now. Check your connection."
    }
  }
}
