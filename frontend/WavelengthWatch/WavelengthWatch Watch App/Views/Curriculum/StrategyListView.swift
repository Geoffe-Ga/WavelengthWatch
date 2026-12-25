import SwiftUI

struct StrategyListView: View {
  let phase: CatalogPhaseModel
  let color: Color
  @EnvironmentObject private var viewModel: ContentViewModel
  @EnvironmentObject private var presentationCoordinator: PresentationCoordinator
  @Environment(\.isShowingDetailView) private var isShowingDetailView

  /// Read live from the view model: `phase` is a snapshot from when the screen
  /// was pushed, and the user can add a strategy while it is open.
  private var strategies: [CatalogStrategyModel] {
    viewModel.strategyPhases.first { $0.id == phase.id }?.strategies ?? phase.strategies
  }

  var body: some View {
    ScrollView {
      VStack(spacing: 4) {
        Text(phase.name)
          .font(.title2)
          .fontWeight(.thin)
          .foregroundColor(.white)
          .padding(.top, 8)
          .padding(.bottom, 12)

        LazyVStack(spacing: 8) {
          ForEach(strategies) { item in
            strategyRow(item)
          }
        }
        .padding(.horizontal, 8)

        NavigationLink(value: DetailDestination.addStrategy(phaseID: phase.id)) {
          Label("Add your own", systemImage: "plus.circle.fill")
            .foregroundStyle(WLColorTokens.interactiveAccent)
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .accessibilityHint("Adds a strategy of yours to \(phase.name)")
      }
      .padding(.vertical, 16)
    }
    .background(WLColorTokens.pageBackground())
    .onAppear {
      isShowingDetailView.wrappedValue = true
    }
    .onDisappear {
      isShowingDetailView.wrappedValue = false
    }
  }

  private func strategyRow(_ item: CatalogStrategyModel) -> some View {
    let isOwn = viewModel.isOwnStrategy(id: item.id)
    return ZStack(alignment: .topTrailing) {
      HStack {
        Circle()
          .fill(Color(stage: item.color))
          .frame(width: 6, height: 6)
          .shadow(color: Color(stage: item.color), radius: 2)
        VStack(alignment: .leading, spacing: 2) {
          Text(item.strategy)
            .font(.body)
            .foregroundColor(.white)
          if isOwn {
            Text("Yours")
              .font(WLTypographyTokens.tag)
              .foregroundStyle(WLColorTokens.secondaryText)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        Spacer(minLength: 24)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)
      .background(
        RoundedRectangle(cornerRadius: WLSpacingTokens.cardCornerRadiusSmall)
          .fill(color.opacity(0.1))
      )
      .onTapGesture {
        presentationCoordinator.request(logRequest(for: item))
      }

      MysticalJournalIcon(color: color)
        .padding(.top, 8)
        .padding(.trailing, 12)
        .onTapGesture {
          presentationCoordinator.request(logRequest(for: item))
        }
    }
    // Tapped via onTapGesture; expose each row as one labeled VoiceOver
    // element.
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(isOwn ? "Your strategy" : "Strategy"): \(item.strategy)")
    .accessibilityAddTraits(.isButton)
    .accessibilityHint("Logs this strategy")
    .accessibilityAction {
      presentationCoordinator.request(logRequest(for: item))
    }
  }

  /// The confirmation request for a tapped strategy row; the root host
  /// renders it and `LogConfirmationHandler` performs the same branching
  /// the view's former `handleLogAction` did.
  func logRequest(for strategy: CatalogStrategyModel) -> PresentationCoordinator.ActivePresentation {
    .logConfirmation(LogConfirmationRequest(
      alertTitle: "Log Strategy",
      message: "Would you like to log \"\(strategy.strategy)\"?",
      action: .strategy(strategy: strategy)
    ))
  }
}
