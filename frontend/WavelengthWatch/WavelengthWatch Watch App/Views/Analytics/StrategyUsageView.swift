import SwiftUI

/// Displays strategy usage analytics grouped by phase with diversity scores.
///
/// When a `drilldownContext` is supplied, individual strategy rows become
/// tappable and navigate to `JournalEntryListView` filtered by strategy ID.
struct StrategyUsageView: View {
  let analytics: SelfCareAnalytics
  let phases: [CatalogPhaseModel]
  let drilldownContext: JournalDrilldownContext?

  init(
    analytics: SelfCareAnalytics,
    phases: [CatalogPhaseModel],
    drilldownContext: JournalDrilldownContext? = nil
  ) {
    self.analytics = analytics
    self.phases = phases
    self.drilldownContext = drilldownContext
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Strategy Usage")
        .font(.headline)
        .foregroundColor(.secondary)

      if analytics.topStrategies.isEmpty, phaseGroups.isEmpty {
        AnalyticsEmptyView(systemImage: "chart.bar.xaxis", title: "No strategies used yet")
      } else {
        VStack(alignment: .leading, spacing: 12) {
          // Overall diversity
          OverallDiversityView(
            score: analytics.diversityScore,
            totalEntries: analytics.totalStrategyEntries,
            tagline: diversityTagline
          )

          // Strategies grouped by phase
          ForEach(phaseGroups, id: \.phaseName) { group in
            PhaseStrategyCardView(
              group: group,
              drilldownContext: drilldownContext
            )
          }
        }
      }
    }
  }

  // MARK: - Data Transformation

  /// Resolved phase group with human-readable phase name
  struct ResolvedPhaseGroup: Equatable {
    let phaseId: Int
    let phaseName: String
    let strategies: [TopStrategyItem]
    let diversityScore: Double
    let totalEntries: Int

    /// The entries these figures come from.
    var entries: JournalEntryDrilldownFilter {
      .byStrategies(ids: Set(strategies.map(\.strategyId)), phaseName: phaseName)
    }
  }

  var phaseGroups: [ResolvedPhaseGroup] {
    analytics.strategyGroups.map { group in
      let phaseName = phases.first(where: { $0.id == group.phaseId })?.name
        ?? "Phase \(group.phaseId)"

      return ResolvedPhaseGroup(
        phaseId: group.phaseId,
        phaseName: phaseName,
        strategies: group.strategies,
        diversityScore: group.diversityScore,
        totalEntries: group.totalEntries
      )
    }
  }

  var diversityTagline: String {
    "Ratio of unique strategies to total uses"
  }
}

// MARK: - Subviews

private struct OverallDiversityView: View {
  let score: Double
  let totalEntries: Int
  let tagline: String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) {
        Text("Diversity")
          .font(.caption2)
          .foregroundColor(.secondary)

        Text(String(format: "%.1f%%", score))
          .font(.subheadline)
          .fontWeight(.semibold)

        Text("(\(totalEntries) uses)")
          .font(.caption2)
          .foregroundColor(.secondary)
      }

      Text(tagline)
        .font(.system(size: 9))
        .foregroundColor(.secondary)
    }
  }
}

private struct PhaseStrategyCardView: View {
  let group: StrategyUsageView.ResolvedPhaseGroup
  let drilldownContext: JournalDrilldownContext?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      // Phase header with per-phase diversity (tappable when drill-down is wired)
      if let context = drilldownContext {
        NavigationLink {
          JournalEntryListView(
            filter: group.entries,
            journalRepository: context.journalRepository,
            catalog: context.catalog
          )
        } label: {
          phaseHeader
        }
        .buttonStyle(.plain)
      } else {
        phaseHeader
      }

      // Strategy cards
      ForEach(group.strategies, id: \.strategyId) { strategy in
        if let context = drilldownContext {
          NavigationLink {
            JournalEntryListView(
              filter: .byStrategy(
                strategyId: strategy.strategyId,
                name: strategy.strategy
              ),
              journalRepository: context.journalRepository,
              catalog: context.catalog
            )
          } label: {
            StrategyCardView(strategy: strategy)
          }
          .buttonStyle(.plain)
        } else {
          StrategyCardView(strategy: strategy)
        }
      }
    }
    .padding(8)
    .background(
      RoundedRectangle(cornerRadius: 8)
        .fill(Color.secondary.opacity(0.1))
    )
  }

  private var phaseHeader: some View {
    HStack {
      Text(group.phaseName)
        .font(.caption)
        .fontWeight(.semibold)

      Spacer()

      Text(String(format: "%.0f%%", group.diversityScore))
        .font(.caption2)
        .foregroundColor(.secondary)
    }
  }
}

private struct StrategyCardView: View {
  let strategy: TopStrategyItem

  var body: some View {
    HStack {
      Text(strategy.strategy)
        .font(.caption2)
        .lineLimit(1)

      Spacer()

      Text(String(format: "%.0f%%", strategy.percentage))
        .font(.caption2)
        .fontWeight(.medium)
        .foregroundColor(.secondary)
    }
  }
}
