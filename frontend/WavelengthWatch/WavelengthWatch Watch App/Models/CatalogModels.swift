import Foundation

struct CatalogStrategyModel: Codable, Identifiable, Equatable, Hashable {
  let id: Int
  let strategy: String
  let color: String
}

/// A strategy that left the default set. It is never offered, but journal
/// entries that used it still need its name, color and phase.
struct CatalogRetiredStrategyModel: Codable, Identifiable, Equatable, Hashable {
  let id: Int
  let strategy: String
  let color: String
  let phaseID: Int

  enum CodingKeys: String, CodingKey {
    case id
    case strategy
    case color
    case phaseID = "phase_id"
  }
}

enum CatalogDosage: String, Codable, Hashable {
  case medicinal = "Medicinal"
  case toxic = "Toxic"
}

struct CatalogCurriculumEntryModel: Codable, Identifiable, Equatable, Hashable {
  let id: Int
  let dosage: CatalogDosage
  let expression: String
}

struct CatalogPhaseModel: Codable, Identifiable, Equatable, Hashable {
  let id: Int
  let name: String
  let medicinal: [CatalogCurriculumEntryModel]
  let toxic: [CatalogCurriculumEntryModel]
  let strategies: [CatalogStrategyModel]
}

struct CatalogLayerModel: Codable, Identifiable, Equatable, Hashable {
  /// The strategies layer's id. It routes to the strategy list rather than a
  /// curriculum (see `DetailDestination.forPhase`); naming it survives a future
  /// data change that the bare literal `0` would not.
  static let strategiesLayerID = 0

  let id: Int
  let color: String
  let title: String
  let subtitle: String
  let phases: [CatalogPhaseModel]
}

struct CatalogResponseModel: Codable, Equatable {
  let phaseOrder: [String]
  let layers: [CatalogLayerModel]
  var retiredStrategies: [CatalogRetiredStrategyModel] = []

  enum CodingKeys: String, CodingKey {
    case phaseOrder = "phase_order"
    case layers
    case retiredStrategies = "retired_strategies"
  }
}

extension CatalogResponseModel {
  /// Written out because a catalog cached by an earlier version has no
  /// `retired_strategies`, and the synthesized decoder would reject it.
  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      phaseOrder: container.decode([String].self, forKey: .phaseOrder),
      layers: container.decode([CatalogLayerModel].self, forKey: .layers),
      retiredStrategies: container.decodeIfPresent(
        [CatalogRetiredStrategyModel].self,
        forKey: .retiredStrategies
      ) ?? []
    )
  }

  /// The catalog with the user's own strategies folded in, so that lists,
  /// logging and analytics treat them like the built-in ones.
  ///
  /// Active ones join their phase. Archived ones join `retiredStrategies`,
  /// which only serves to name past entries. The user's version of a strategy
  /// always replaces the catalog's.
  func including(_ custom: [CustomStrategy]) -> CatalogResponseModel {
    guard !custom.isEmpty else { return self }
    let ownIDs = Set(custom.map(\.id))
    let active = custom.filter { !$0.isArchived }

    let mergedLayers = layers.map { layer in
      guard layer.id == CatalogLayerModel.strategiesLayerID else { return layer }
      return layer.replacingPhases(layer.phases.map { phase in
        phase.replacingStrategies(
          phase.strategies.filter { !ownIDs.contains($0.id) }
            + active.filter { $0.phaseID == phase.id }.map(\.catalogStrategy)
        )
      })
    }
    let archived = custom.filter(\.isArchived).map {
      CatalogRetiredStrategyModel(id: $0.id, strategy: $0.name, color: $0.color, phaseID: $0.phaseID)
    }
    return CatalogResponseModel(
      phaseOrder: phaseOrder,
      layers: mergedLayers,
      retiredStrategies: retiredStrategies.filter { !ownIDs.contains($0.id) } + archived
    )
  }
}

private extension CatalogLayerModel {
  func replacingPhases(_ phases: [CatalogPhaseModel]) -> CatalogLayerModel {
    CatalogLayerModel(id: id, color: color, title: title, subtitle: subtitle, phases: phases)
  }
}

private extension CatalogPhaseModel {
  func replacingStrategies(_ strategies: [CatalogStrategyModel]) -> CatalogPhaseModel {
    CatalogPhaseModel(id: id, name: name, medicinal: medicinal, toxic: toxic, strategies: strategies)
  }
}

struct CatalogCacheEnvelope: Codable {
  let fetchedAt: Date
  let catalog: CatalogResponseModel
}
