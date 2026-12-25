import Foundation

/// Response model for /api/v1/analytics/overview endpoint
///
/// # API Contract: Ratio and Percentage Value Ranges
///
/// Properties representing ratios and percentages use decimal fractions (0.0-1.0 range),
/// **not** percentages (0-100 range). The display layer is responsible for multiplying
/// by 100 when showing percentage values to users.
///
/// For example:
/// - A medicinal ratio of 0.6667 should display as "66.67%"
/// - A secondary emotions percentage of 0.40 should display as "40%"
/// - A medicinal trend of 0.1667 should display as "16.67% increase"
///
/// This contract applies to both local calculations (`LocalAnalyticsCalculator`) and
/// backend API responses (`/api/v1/analytics/overview`).
struct AnalyticsOverview: Codable, Equatable {
  let totalEntries: Int
  let currentStreak: Int
  let longestStreak: Int
  let avgFrequency: Double
  let lastCheckIn: Date?

  /// Ratio of medicinal entries (0.0-1.0, multiply by 100 for percentage display)
  let medicinalRatio: Double

  /// Change in medicinal ratio from previous period (decimal difference, not percentage)
  let medicinalTrend: Double

  let dominantLayerId: Int?
  let dominantPhaseId: Int?
  let uniqueEmotions: Int
  let strategiesUsed: Int

  /// Percentage of entries with secondary emotions (0.0-1.0, multiply by 100 for display)
  let secondaryEmotionsPct: Double

  /// False when only strategies were logged. A ratio of feelings means
  /// nothing then.
  var hasFeelings: Bool { uniqueEmotions > 0 }

  enum CodingKeys: String, CodingKey {
    case totalEntries = "total_entries"
    case currentStreak = "current_streak"
    case longestStreak = "longest_streak"
    case avgFrequency = "avg_frequency"
    case lastCheckIn = "last_check_in"
    case medicinalRatio = "medicinal_ratio"
    case medicinalTrend = "medicinal_trend"
    case dominantLayerId = "dominant_layer_id"
    case dominantPhaseId = "dominant_phase_id"
    case uniqueEmotions = "unique_emotions"
    case strategiesUsed = "strategies_used"
    case secondaryEmotionsPct = "secondary_emotions_pct"
  }
}

// MARK: - Emotional Landscape Models

/// Layer distribution item for emotional landscape analytics
struct LayerDistributionItem: Codable, Equatable {
  let layerId: Int
  let count: Int
  let percentage: Double

  enum CodingKeys: String, CodingKey {
    case layerId = "layer_id"
    case count
    case percentage
  }
}

/// Phase distribution item for emotional landscape analytics
struct PhaseDistributionItem: Codable, Equatable {
  let phaseId: Int
  let count: Int
  let percentage: Double

  enum CodingKeys: String, CodingKey {
    case phaseId = "phase_id"
    case count
    case percentage
  }
}

/// Top emotion item for emotional landscape analytics
struct TopEmotionItem: Codable, Equatable {
  let curriculumId: Int
  let expression: String
  let layerId: Int
  let phaseId: Int
  let dosage: String
  let count: Int

  enum CodingKeys: String, CodingKey {
    case curriculumId = "curriculum_id"
    case expression
    case layerId = "layer_id"
    case phaseId = "phase_id"
    case dosage
    case count
  }
}

/// Medicinal ratio breakdown for a single phase
struct PhaseMedicinalRatioItem: Codable, Equatable {
  let phaseId: Int
  let medicinalRatio: Double
  let totalEntries: Int

  enum CodingKeys: String, CodingKey {
    case phaseId = "phase_id"
    case medicinalRatio = "medicinal_ratio"
    case totalEntries = "total_entries"
  }
}

/// Response model for /api/v1/analytics/emotional-landscape endpoint
struct EmotionalLandscape: Codable, Equatable {
  let layerDistribution: [LayerDistributionItem]
  let phaseDistribution: [PhaseDistributionItem]
  let topEmotions: [TopEmotionItem]
  let phaseMedicinalRatios: [PhaseMedicinalRatioItem]

  enum CodingKeys: String, CodingKey {
    case layerDistribution = "layer_distribution"
    case phaseDistribution = "phase_distribution"
    case topEmotions = "top_emotions"
    case phaseMedicinalRatios = "phase_medicinal_ratios"
  }

  init(
    layerDistribution: [LayerDistributionItem],
    phaseDistribution: [PhaseDistributionItem],
    topEmotions: [TopEmotionItem],
    phaseMedicinalRatios: [PhaseMedicinalRatioItem] = []
  ) {
    self.layerDistribution = layerDistribution
    self.phaseDistribution = phaseDistribution
    self.topEmotions = topEmotions
    self.phaseMedicinalRatios = phaseMedicinalRatios
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.layerDistribution = try container.decode(
      [LayerDistributionItem].self,
      forKey: .layerDistribution
    )
    self.phaseDistribution = try container.decode(
      [PhaseDistributionItem].self,
      forKey: .phaseDistribution
    )
    self.topEmotions = try container.decode(
      [TopEmotionItem].self,
      forKey: .topEmotions
    )
    self.phaseMedicinalRatios = try container.decodeIfPresent(
      [PhaseMedicinalRatioItem].self,
      forKey: .phaseMedicinalRatios
    ) ?? []
  }
}

// MARK: - Self-Care Analytics Models

/// Top strategy item for self-care analytics
struct TopStrategyItem: Codable, Equatable {
  let strategyId: Int
  let strategy: String
  let count: Int
  let percentage: Double

  enum CodingKeys: String, CodingKey {
    case strategyId = "strategy_id"
    case strategy
    case count
    case percentage
  }
}

/// Strategy usage grouped by phase
struct PhaseStrategyGroup: Codable, Equatable {
  let phaseId: Int
  let strategies: [TopStrategyItem]
  let diversityScore: Double
  let totalEntries: Int

  enum CodingKeys: String, CodingKey {
    case phaseId = "phase_id"
    case strategies
    case diversityScore = "diversity_score"
    case totalEntries = "total_entries"
  }
}

/// Response model for /api/v1/analytics/self-care endpoint
struct SelfCareAnalytics: Codable, Equatable {
  let topStrategies: [TopStrategyItem]
  let diversityScore: Double
  let totalStrategyEntries: Int
  let strategyGroups: [PhaseStrategyGroup]

  enum CodingKeys: String, CodingKey {
    case topStrategies = "top_strategies"
    case diversityScore = "diversity_score"
    case totalStrategyEntries = "total_strategy_entries"
    case strategyGroups = "strategy_groups"
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.topStrategies = try container.decode(
      [TopStrategyItem].self,
      forKey: .topStrategies
    )
    self.diversityScore = try container.decode(
      Double.self,
      forKey: .diversityScore
    )
    self.totalStrategyEntries = try container.decode(
      Int.self,
      forKey: .totalStrategyEntries
    )
    self.strategyGroups = try container.decodeIfPresent(
      [PhaseStrategyGroup].self,
      forKey: .strategyGroups
    ) ?? []
  }

  init(
    topStrategies: [TopStrategyItem],
    diversityScore: Double,
    totalStrategyEntries: Int,
    strategyGroups: [PhaseStrategyGroup] = []
  ) {
    self.topStrategies = topStrategies
    self.diversityScore = diversityScore
    self.totalStrategyEntries = totalStrategyEntries
    self.strategyGroups = strategyGroups
  }
}

// MARK: - Temporal Patterns Models

// Note: Backend endpoints for temporal and growth analytics added in PR #235
// Corresponding views will be added in follow-up PRs (#207, #208)

/// Hourly distribution item for temporal analytics
struct HourlyDistributionItem: Codable, Equatable {
  let hour: Int
  let count: Int
  let dominantPhaseId: Int?
  let dominantDosage: String?

  enum CodingKeys: String, CodingKey {
    case hour
    case count
    case dominantPhaseId = "dominant_phase_id"
    case dominantDosage = "dominant_dosage"
  }

  init(hour: Int, count: Int, dominantPhaseId: Int? = nil, dominantDosage: String? = nil) {
    self.hour = hour
    self.count = count
    self.dominantPhaseId = dominantPhaseId
    self.dominantDosage = dominantDosage
  }
}

/// Response model for /api/v1/analytics/temporal endpoint
struct TemporalPatterns: Codable, Equatable {
  let hourlyDistribution: [HourlyDistributionItem]

  enum CodingKeys: String, CodingKey {
    case hourlyDistribution = "hourly_distribution"
  }
}

// MARK: - Growth Indicators Models

/// Response model for /api/v1/analytics/growth endpoint
struct GrowthIndicators: Codable, Equatable {
  let medicinalTrend: Double
  let layerDiversity: Int
  let phaseCoverage: Int

  enum CodingKeys: String, CodingKey {
    case medicinalTrend = "medicinal_trend"
    case layerDiversity = "layer_diversity"
    case phaseCoverage = "phase_coverage"
  }
}
