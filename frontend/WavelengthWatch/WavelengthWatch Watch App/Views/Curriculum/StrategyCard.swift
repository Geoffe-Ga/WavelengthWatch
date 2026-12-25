import SwiftUI

struct StrategyCard: View {
  let strategy: CatalogStrategyModel
  let color: Color
  @EnvironmentObject private var presentationCoordinator: PresentationCoordinator

  var body: some View {
    ZStack(alignment: .topTrailing) {
      HStack {
        Circle()
          .fill(Color(stage: strategy.color))
          .frame(width: 6, height: 6)
          .shadow(color: Color(stage: strategy.color), radius: 2)
        Text(strategy.strategy)
          .font(.footnote)
          .foregroundColor(.white)
          .frame(maxWidth: .infinity, alignment: .leading)
        Spacer(minLength: 20)
      }
      .padding(8)
      .wlCardSurface(
        WLColorTokens.cardFill(tinted: color),
        cornerRadius: WLSpacingTokens.cardCornerRadiusSmall
      )
      .onTapGesture {
        presentationCoordinator.request(logRequest)
      }

      MysticalJournalIcon(color: color)
        .padding(.top, 6)
        .padding(.trailing, 8)
        .onTapGesture {
          presentationCoordinator.request(logRequest)
        }
    }
    // Tapped via onTapGesture; expose as one labeled VoiceOver element.
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Strategy: \(strategy.strategy)")
    .accessibilityAddTraits(.isButton)
    .accessibilityHint("Logs this strategy")
    .accessibilityAction {
      presentationCoordinator.request(logRequest)
    }
  }

  /// The confirmation request this card surfaces; the root host renders it
  /// and `LogConfirmationHandler` performs the same branching the card's
  /// former `handleLogAction` did.
  var logRequest: PresentationCoordinator.ActivePresentation {
    .logConfirmation(LogConfirmationRequest(
      alertTitle: "Log Strategy",
      message: "Would you like to log \"\(strategy.strategy)\"?",
      action: .strategy(strategy: strategy)
    ))
  }
}
