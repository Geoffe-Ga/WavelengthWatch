import SwiftUI

/// Everything the user added, grouped by phase, to add to, edit or delete.
/// Reached from the menu.
struct OwnStrategiesView: View {
  @EnvironmentObject private var viewModel: ContentViewModel
  @State private var errorMessage: String?

  var body: some View {
    List {
      if viewModel.ownStrategies.isEmpty {
        Text("Add what helps you, and it shows up next to the built-in strategies.")
          .font(.footnote)
          .foregroundStyle(WLColorTokens.secondaryText)
      }

      if let firstPhase = viewModel.strategyPhases.first {
        NavigationLink {
          OwnStrategyFormView(phaseID: firstPhase.id)
        } label: {
          Label("Add Strategy", systemImage: "plus.circle.fill")
            .foregroundStyle(WLColorTokens.interactiveAccent)
        }
      }

      ForEach(viewModel.strategyPhases) { phase in
        phaseSection(phase)
      }
    }
    .navigationTitle("My Strategies")
    .navigationBarTitleDisplayMode(.inline)
    .ownStrategyErrorAlert($errorMessage)
  }

  @ViewBuilder
  private func phaseSection(_ phase: CatalogPhaseModel) -> some View {
    let strategies = viewModel.ownStrategies.filter { $0.phaseID == phase.id }
    if !strategies.isEmpty {
      Section(phase.name) {
        ForEach(strategies) { strategy in
          NavigationLink {
            OwnStrategyFormView(strategy: strategy)
          } label: {
            HStack {
              Circle()
                .fill(Color(stage: strategy.color))
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
              Text(strategy.name)
            }
          }
        }
        .onDelete { offsets in
          delete(offsets.map { strategies[$0].id })
        }
      }
    }
  }

  private func delete(_ ids: [Int]) {
    do {
      for id in ids {
        try viewModel.deleteOwnStrategy(id: id)
      }
    } catch {
      errorMessage = error.localizedDescription
    }
  }
}

extension View {
  /// Shows why one of the user's own strategies couldn't be saved or deleted.
  func ownStrategyErrorAlert(_ message: Binding<String?>) -> some View {
    alert(
      "Not saved",
      isPresented: Binding(
        get: { message.wrappedValue != nil },
        set: { isPresented in
          if !isPresented {
            message.wrappedValue = nil
          }
        }
      )
    ) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(message.wrappedValue ?? "")
    }
  }
}
