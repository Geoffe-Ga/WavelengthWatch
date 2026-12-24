import Foundation
import Testing
@testable import WavelengthWatch_Watch_App

/// The server works out the same numbers, and its tests read the same file.
@Suite("History numbers match the server's")
struct HistoryParityTests {
  struct Parity: Decodable {
    struct Feeling: Decodable { let layer_id: Int, phase_id: Int, dosage: CatalogDosage }
    struct Strategy: Decodable { let phase_id: Int }
    struct Catalog: Decodable { let feelings: [String: Feeling], strategies: [String: Strategy] }
    let catalog: Catalog
    let cases: [Case]
  }

  struct Entry: Decodable {
    let created_at: Date
    let utc_offset_minutes: Int?, curriculum_id: Int?, secondary_curriculum_id: Int?, strategy_id: Int?
  }

  struct Expected: Decodable {
    let total_entries: Int, last_check_in: Date?, current_streak: Int, longest_streak: Int
    let medicinal_ratio: Double, unique_emotions: Int, strategies_used: Int
    let entries_by_layer: [String: Int], entries_by_phase: [String: Int], medicinal_by_phase: [String: Int]
    let times_felt: [String: Int], times_used: [String: Int], entries_by_hour: [String: Int]
  }

  struct Case: Decodable, CustomTestStringConvertible {
    let name: String, now: Date, time_zone: String, entries: [Entry], expected: Expected
    var testDescription: String { name }
  }

  private static let parity: Parity = {
    let root = (1 ... 4).reduce(URL(filePath: #filePath)) { url, _ in url.deletingLastPathComponent() }
    do {
      let data = try Data(contentsOf: root.appending(path: "tests/fixtures/history-parity.json"))
      return try JournalSyncServer.decoder.decode(Parity.self, from: data)
    } catch {
      fatalError("The parity file can't be read: \(error)")
    }
  }()

  private static let catalog: CatalogResponseModel = {
    let feelings = parity.catalog.feelings, strategies = parity.catalog.strategies
    let layers = Set(feelings.values.map(\.layer_id)).sorted().map { layer in
      CatalogLayerModel(id: layer, color: "", title: "", subtitle: "", phases: (1 ... 6).map { phase in
        let here = feelings.filter { $0.value.layer_id == layer && $0.value.phase_id == phase }.map {
          CatalogCurriculumEntryModel(id: Int($0.key)!, dosage: $0.value.dosage, expression: $0.key)
        }
        return CatalogPhaseModel(
          id: phase, name: "", medicinal: here.filter { $0.dosage == .medicinal },
          toxic: here.filter { $0.dosage == .toxic }, strategies: []
        )
      })
    }
    return CatalogResponseModel(phaseOrder: [], layers: layers, retiredStrategies: strategies.map {
      CatalogRetiredStrategyModel(id: Int($0.key)!, strategy: $0.key, color: "", phaseID: $0.value.phase_id)
    })
  }()

  @Test("the file holds the cases both sides agreed on")
  func isThere() {
    #expect(Self.parity.cases.count >= 6)
  }

  @Test("the watch comes to the same numbers", arguments: parity.cases)
  func matches(example: Case) throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: example.time_zone))
    let calculator = LocalAnalyticsCalculator(catalog: Self.catalog, calendar: calendar)
    let entries = example.entries.map {
      LocalJournalEntry(
        createdAt: $0.created_at, userID: 1, curriculumID: $0.curriculum_id,
        secondaryCurriculumID: $0.secondary_curriculum_id, strategyID: $0.strategy_id,
        initiatedBy: .self_initiated, entryType: .emotion, utcOffsetMinutes: $0.utc_offset_minutes
      )
    }
    let start = entries.map(\.createdAt).min() ?? example.now
    let expected = example.expected

    let overview = calculator.calculateOverview(entries: entries, startDate: start, endDate: example.now)
    #expect(overview.totalEntries == expected.total_entries)
    #expect(overview.lastCheckIn == expected.last_check_in)
    #expect(overview.currentStreak == expected.current_streak)
    #expect(overview.longestStreak == expected.longest_streak)
    #expect(abs(overview.medicinalRatio - expected.medicinal_ratio) < 1e-9)
    #expect(overview.uniqueEmotions == expected.unique_emotions)
    #expect(overview.strategiesUsed == expected.strategies_used)

    func keyed(_ pairs: [(Int, Int)]) -> [String: Int] {
      Dictionary(uniqueKeysWithValues: pairs.map { (String($0.0), $0.1) })
    }
    let landscape = calculator.calculateEmotionalLandscape(entries: entries, limit: 1000)
    #expect(keyed(landscape.layerDistribution.map { ($0.layerId, $0.count) }) == expected.entries_by_layer)
    #expect(keyed(landscape.phaseDistribution.map { ($0.phaseId, $0.count) }) == expected.entries_by_phase)
    #expect(keyed(landscape.topEmotions.map { ($0.curriculumId, $0.count) }) == expected.times_felt)
    #expect(keyed(landscape.phaseMedicinalRatios.map {
      ($0.phaseId, Int(($0.medicinalRatio * Double($0.totalEntries)).rounded()))
    }) == expected.medicinal_by_phase)

    let selfCare = calculator.calculateSelfCare(entries: entries, limit: 1000)
    #expect(keyed(selfCare.topStrategies.map { ($0.strategyId, $0.count) }) == expected.times_used)
    let hours = calculator.calculateTemporalPatterns(entries: entries, startDate: start, endDate: example.now)
    #expect(keyed(hours.hourlyDistribution.map { ($0.hour, $0.count) }) == expected.entries_by_hour)
  }
}
