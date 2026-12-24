import SwiftUI

/// Shows the code to approve on another device, and waits.
struct SignInView: View {
  @EnvironmentObject private var account: AccountViewModel
  @Environment(\.dismiss) private var dismiss
  /// Changing it asks for a new code.
  @State private var attempt = 0

  var body: some View {
    ScrollView {
      VStack(spacing: 10) {
        if let problem = account.problem {
          Text(Self.message(for: problem))
            .font(.footnote)
            .multilineTextAlignment(.center)
          Button(problem == .codeExpired ? "Get a new code" : "Try again") { attempt += 1 }
        } else if case let .waiting(code) = account.state {
          instructions(for: code)
        } else {
          ProgressView("Getting a code")
        }
      }
      .frame(maxWidth: .infinity)
      .padding(.horizontal, 4)
    }
    .navigationTitle("Sign in")
    .navigationBarTitleDisplayMode(.inline)
    // Leaving the screen cancels this, which stops the asking.
    .task(id: attempt) {
      await account.start()
      if case .signedIn = await account.latestState(), !Task.isCancelled {
        dismiss()
      }
    }
  }

  @ViewBuilder
  private func instructions(for code: SignInCode) -> some View {
    Text("On your phone or computer, open")
      .font(.footnote)
      .multilineTextAlignment(.center)
    TypedAddress(url: code.address)
    Text("and enter")
      .font(.footnote)
    Text(code.userCode)
      .font(.title3.monospaced().bold())
      .lineLimit(1)
      .minimumScaleFactor(0.5)
      .accessibilityLabel(code.userCode.map(String.init).joined(separator: " "))
    ProgressView("Waiting for you")
      .font(.caption2)
    if let link = code.addressWithCode, let picture = QRCode(link.absoluteString) {
      Text("or scan")
        .font(.footnote)
      // Last, and no taller than what shows under the title, so that
      // scrolling to the end shows all of it.
      QRCodeView(code: picture)
        .containerRelativeFrame(.vertical) { height, _ in height * 0.95 }
        .accessibilityLabel("QR code that opens the page with the code filled in")
    }
  }

  static func message(for problem: SignInError) -> String {
    switch problem {
    case .codeExpired: "That code ran out."
    case .denied: "The sign-in was refused on the other device."
    case .unavailable, .notSignedIn: "Can't reach the sign-in service. Check your connection."
    }
  }
}

/// An address to type on another device.
struct TypedAddress: View {
  let url: URL

  var body: some View {
    // Never wrapped: a hyphen added at a line's end would be typed too.
    VStack(spacing: 0) {
      ForEach(Self.lines(url), id: \.self) { line in
        Text(line)
          .font(.footnote.bold())
          .lineLimit(1)
          .minimumScaleFactor(0.5)
      }
    }
    .accessibilityElement(children: .combine)
  }

  /// The address without `https://`, split where nobody will miss it.
  static func lines(_ url: URL) -> [String] {
    [url.host() ?? "", url.path()].filter { !$0.isEmpty && $0 != "/" }
  }
}

/// Black on white in either appearance, with the quiet edge readers need.
struct QRCodeView: View {
  private static let quietEdge = 4

  let code: QRCode

  var body: some View {
    Canvas { context, size in
      let side = CGFloat(code.size + 2 * Self.quietEdge)
      let module = min(size.width, size.height) / side
      context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
      var path = Path()
      for (y, row) in code.modules.enumerated() {
        for (x, isDark) in row.enumerated() where isDark {
          path.addRect(CGRect(
            x: CGFloat(x + Self.quietEdge) * module,
            y: CGFloat(y + Self.quietEdge) * module,
            width: module,
            height: module
          ))
        }
      }
      // Without this, hairlines show between modules.
      context.fill(path, with: .color(.black), style: FillStyle(antialiased: false))
    }
    .aspectRatio(1, contentMode: .fit)
    .accessibilityElement()
    .accessibilityAddTraits(.isImage)
  }
}
