import SwiftUI

/// The tips, reached from the menu and offered nowhere else.
struct TipView: View {
  @EnvironmentObject private var viewModel: TipViewModel

  var body: some View {
    List {
      if let notice = viewModel.notice {
        Text(Self.message(for: notice))
          .font(.footnote)
      }

      Text("WavelengthWatch is free. If it helps you, you can leave a tip. Tips don't unlock anything.")
        .font(.footnote)
        .foregroundStyle(WLColorTokens.secondaryText)

      if viewModel.isLoading {
        ProgressView("Loading")
          .frame(maxWidth: .infinity)
      }

      ForEach(viewModel.tips) { tip in
        Button {
          // Goes on if the app is put away.
          Task { await viewModel.leave(tip) }
        } label: {
          HStack {
            Text(tip.name)
            Spacer()
            if viewModel.buying == tip {
              ProgressView()
                .fixedSize()
            } else {
              Text(tip.price)
                .foregroundStyle(WLColorTokens.secondaryText)
            }
          }
        }
        .disabled(viewModel.buying != nil)
      }
    }
    // Starts at its top again, or the notice would be out of sight.
    .id(viewModel.notice)
    .navigationTitle("Leave a Tip")
    .navigationBarTitleDisplayMode(.inline)
    .task { await viewModel.load() }
    .onDisappear { viewModel.forgetNotice() }
  }

  static func message(for notice: TipViewModel.Notice) -> String {
    switch notice {
    case .thanks:
      "Thank you. It means a lot."
    case .waitingForApproval:
      "Your tip is waiting for approval."
    case .notCharged:
      "Your tip didn't go through. You can try again."
    case .unconfirmed:
      "Apple couldn't confirm your tip. Check your purchase history before you try again."
    case .unavailable:
      "Tips aren't available right now. Everything else works."
    }
  }
}
