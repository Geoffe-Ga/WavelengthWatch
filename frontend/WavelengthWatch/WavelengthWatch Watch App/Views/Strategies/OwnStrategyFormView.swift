import SwiftUI

/// Form for adding one of the user's own strategies, or editing or deleting
/// one they added before.
struct OwnStrategyFormView: View {
  /// The strategy being edited, or nil when adding one.
  private let strategy: CustomStrategy?

  @EnvironmentObject private var viewModel: ContentViewModel
  @EnvironmentObject private var account: AccountViewModel
  @Environment(\.dismiss) private var dismiss

  @State private var name: String
  @State private var phaseID: Int
  @State private var color: String
  @State private var errorMessage: String?
  @State private var isConfirmingDelete = false

  /// Adds a strategy, starting from the phase the user was looking at.
  init(phaseID: Int) {
    self.strategy = nil
    _name = State(initialValue: "")
    _phaseID = State(initialValue: phaseID)
    _color = State(initialValue: "Beige")
  }

  /// Edits a strategy the user added before.
  init(strategy: CustomStrategy) {
    self.strategy = strategy
    _name = State(initialValue: strategy.name)
    _phaseID = State(initialValue: strategy.phaseID)
    _color = State(initialValue: strategy.color)
  }

  static func whereWordsGo(hasAccounts: Bool) -> String {
    hasAccounts
      ? "Your words stay on this watch, and in your account while you're signed in."
      : "Your words stay on this watch."
  }

  var body: some View {
    Form {
      Section {
        TextField("What helps you?", text: $name)
          .accessibilityLabel("Strategy name")
      } footer: {
        Text(Self.whereWordsGo(hasAccounts: account.isAvailable))
      }

      Section {
        Picker("Phase", selection: $phaseID) {
          ForEach(viewModel.strategyPhases) { phase in
            Text(phase.name).tag(phase.id)
          }
        }
        .pickerStyle(.navigationLink)

        Picker("Color", selection: $color) {
          ForEach(viewModel.strategyColors, id: \.self) { color in
            Text(color).tag(color)
          }
        }
        .pickerStyle(.navigationLink)
      } footer: {
        Text("Not sure about the color? Any will do.")
      }

      Section {
        Button("Save", action: save)
          .foregroundStyle(WLColorTokens.interactiveAccent)
          .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      } footer: {
        // Shown in place: an alert raised from a pushed screen can stay hidden
        // until the user leaves it (see `PresentationCoordinator`).
        if let errorMessage {
          Text(errorMessage)
            .foregroundStyle(.red)
        } else if strategy?.isUserCreated == true {
          Text("Past entries show the new name too.")
        }
      }

      if strategy != nil {
        Button("Delete", role: .destructive) {
          isConfirmingDelete = true
        }
      }
    }
    .navigationTitle(strategy == nil ? "Add Strategy" : "Edit Strategy")
    .navigationBarTitleDisplayMode(.inline)
    .confirmationDialog(
      "Delete this strategy?",
      isPresented: $isConfirmingDelete,
      titleVisibility: .visible
    ) {
      Button("Delete", role: .destructive, action: delete)
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Past journal entries keep its name.")
    }
  }

  private func save() {
    attempt {
      try viewModel.saveOwnStrategy(CustomStrategyDraft(
        id: strategy?.id,
        name: name,
        color: color,
        phaseID: phaseID
      ))
    }
  }

  private func delete() {
    guard let strategy else { return }
    attempt {
      try viewModel.deleteOwnStrategy(id: strategy.id)
    }
  }

  /// Leaves the form when the change went through, and says why when not.
  private func attempt(_ change: () throws -> Void) {
    do {
      try change()
      dismiss()
    } catch {
      errorMessage = error.localizedDescription
    }
  }
}
