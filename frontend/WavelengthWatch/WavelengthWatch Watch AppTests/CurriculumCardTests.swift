import SwiftUI
import Testing
@testable import WavelengthWatch_Watch_App

/// Stored-property / display-data tests for the Curriculum card views.
///
/// These views drive their journal-logging behavior through `@EnvironmentObject`
/// (ContentViewModel / FlowCoordinator), which isn't resolved at construction
/// time, so the unit-testable surface is the data each card is initialized with
/// and the values it will render — mirroring `EmotionSummaryCardTests`.
struct CurriculumCardTests {
  private func makeMockMedicinalEntry(id: Int = 1, expression: String = "Grounded") -> CatalogCurriculumEntryModel {
    CatalogCurriculumEntryModel(id: id, dosage: .medicinal, expression: expression)
  }

  private func makeMockToxicEntry(id: Int = 2, expression: String = "Numb") -> CatalogCurriculumEntryModel {
    CatalogCurriculumEntryModel(id: id, dosage: .toxic, expression: expression)
  }

  // MARK: - CurriculumCard

  @Test("CurriculumCard stores its title")
  func curriculumCard_storesTitle() {
    let card = CurriculumCard(
      title: "Medicinal",
      expression: "Commitment",
      accent: .red,
      actionTitle: "Log",
      entry: makeMockMedicinalEntry(id: 10, expression: "Commitment")
    )

    #expect(card.title == "Medicinal")
    #expect(card.actionTitle == "Log")
  }

  @Test("CurriculumCard stores its expression")
  func curriculumCard_storesExpression() {
    let card = CurriculumCard(
      title: "Medicinal",
      expression: "Commitment",
      accent: .red,
      actionTitle: "Log",
      entry: makeMockMedicinalEntry(id: 10, expression: "Commitment")
    )

    #expect(card.expression == "Commitment")
  }

  @Test("CurriculumCard stores its entry")
  func curriculumCard_storesEntry() {
    let card = CurriculumCard(
      title: "Toxic",
      expression: "Overcommitment",
      accent: .red,
      actionTitle: "Log",
      entry: makeMockToxicEntry(id: 11, expression: "Overcommitment")
    )

    #expect(card.entry.id == 11)
    #expect(card.entry.dosage == .toxic)
  }

  // MARK: - StrategyCard

  @Test("StrategyCard stores its strategy")
  func strategyCard_storesStrategy() {
    let strategy = CatalogStrategyModel(id: 5, strategy: "Cold Shower", color: "Beige")
    let card = StrategyCard(strategy: strategy, color: .brown)

    #expect(card.strategy.strategy == "Cold Shower")
    #expect(card.strategy.color == "Beige")
  }

  // MARK: - StrategyListView

  @Test("StrategyListView stores phase and exposes its strategies")
  func strategyListView_storesPhase() {
    let strategies = [
      CatalogStrategyModel(id: 1, strategy: "Deep Breathing", color: "Blue"),
      CatalogStrategyModel(id: 2, strategy: "Jogging", color: "Red"),
    ]
    let phase = CatalogPhaseModel(id: 1, name: "Peaking", medicinal: [], toxic: [], strategies: strategies)
    let view = StrategyListView(phase: phase, color: .blue)

    #expect(view.phase.name == "Peaking")
    #expect(view.phase.strategies.count == 2)
  }

  // MARK: - ClearLightEmotionCard

  @Test("ClearLightEmotionCard stores its emotion")
  func clearLightCard_storesEmotion() {
    let emotion = LayeredEmotion(layerId: 3, entry: makeMockMedicinalEntry(id: 20, expression: "Connected"), layerTitle: "PURPLE", layerColor: "Purple")
    let card = ClearLightEmotionCard(emotion: emotion, dosageType: .medicinal)

    #expect(card.emotion.entry.expression == "Connected")
    #expect(card.emotion.layerTitle == "PURPLE")
  }

  @Test("ClearLightEmotionCard stores its dosage type")
  func clearLightCard_storesDosage() {
    let emotion = LayeredEmotion(layerId: 3, entry: makeMockToxicEntry(id: 21, expression: "Dependent"), layerTitle: "PURPLE", layerColor: "Purple")
    let card = ClearLightEmotionCard(emotion: emotion, dosageType: .toxic)

    #expect(card.dosageType == .toxic)
  }

  // MARK: - LayeredEmotion derived logic

  @Test("LayeredEmotion composes a unique id from layer and entry")
  func layeredEmotion_composesID() {
    let emotion = LayeredEmotion(layerId: 3, entry: makeMockMedicinalEntry(id: 20, expression: "Connected"), layerTitle: "PURPLE", layerColor: "Purple")

    #expect(emotion.id == "3-20")
  }

  @Test("LayeredEmotion resolves source color from its layer color name")
  func layeredEmotion_resolvesSourceColor() {
    let purple = LayeredEmotion(layerId: 3, entry: makeMockMedicinalEntry(), layerTitle: "PURPLE", layerColor: "Purple")
    let beige = LayeredEmotion(layerId: 1, entry: makeMockMedicinalEntry(), layerTitle: "BEIGE", layerColor: "Beige")

    #expect(purple.sourceColor == Color(stage: "Purple"))
    #expect(beige.sourceColor == Color(stage: "Beige"))
  }
}
