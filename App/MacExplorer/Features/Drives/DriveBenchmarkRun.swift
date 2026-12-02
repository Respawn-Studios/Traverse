import Foundation
import LocalStorage

enum DriveBenchmarkPreset: Hashable, Sendable {
    case selected, suite(DriveBenchmarkSuitePreset)

    static let quickMix = Self.suite(.quickMix)

    var suitePreset: DriveBenchmarkSuitePreset? {
        if case .suite(let value) = self { return value }
        return nil
    }
}

struct DriveBenchmarkConfiguration: Equatable, Sendable {
    var size = DriveBenchmarkSize.standard
    var workload = DriveBenchmarkWorkload.sequential
    var sequentialBlockSize = DriveSequentialBlockSize.mib1
    var cacheMode = DriveBenchmarkCacheMode.tryNoCache
    var preset = DriveBenchmarkPreset.selected

    var steps: [DriveBenchmarkSuitePreset.Step] {
        preset.suitePreset?.steps ?? [.init(size: size, workload: workload, block: sequentialBlockSize)]
    }

    var minimumAvailableBytes: UInt64 {
        steps.map { $0.size.minimumAvailableBytes }.max() ?? size.minimumAvailableBytes
    }
}

/// A small session-only result history. No paths, serial numbers or file data
/// are persisted or included in diagnostics by the benchmark presentation.
struct DriveBenchmarkRun: Identifiable {
    static let historyLimit = 8
    struct RepeatTarget {
        let selection: UUID
        let configuration: DriveBenchmarkConfiguration
    }

    let id = UUID()
    let date: Date
    let volumeName: String
    let fileSystemID: Int64
    let result: DriveBenchmarkResult
    let healthSamples: [DriveHealthTrendPoint]
    var suiteID: UUID? = nil
    var suitePreset: DriveBenchmarkSuitePreset = .quickMix
    var repeatTarget: RepeatTarget? = nil
    /// Fast runs can start within the same second. Keep human-readable times
    /// distinct without exposing an internal record identifier.
    var displayTimestamp: String {
        date.formatted(.dateTime.month(.abbreviated).day().hour().minute().second().secondFraction(.fractional(3)))
    }
    var comparisonLabel: String { volumeName + " · " + displayTimestamp }
    var historyGroupID: UUID { suiteID ?? id }

    static func retainedHistory(_ records: [Self], keeping reference: UUID?) -> [Self] {
        var kept = records
        while kept.count > historyLimit,
              let oldest = kept.last(where: { $0.historyGroupID != reference }) {
            kept.removeAll { $0.historyGroupID == oldest.historyGroupID }
        }
        return kept
    }
}

/// The history still owns individual runs. A suite groups only runs that
/// survived in this session's bounded history.
struct DriveBenchmarkSuite: Identifiable {
    let id: UUID
    let preset: DriveBenchmarkSuitePreset
    let runs: [DriveBenchmarkRun]

    init?(runs: [DriveBenchmarkRun]) {
        guard let lead = runs.first, let id = lead.suiteID,
              runs.allSatisfy({ $0.suiteID == id && $0.suitePreset == lead.suitePreset && $0.fileSystemID == lead.fileSystemID })
        else { return nil }
        let steps = lead.suitePreset.steps
        let ordered = steps.compactMap { step in runs.first { $0.result.workload == step.workload } }
        guard ordered.count == runs.count, ordered.map(\.result.workload) == steps.prefix(ordered.count).map(\.workload),
              ordered.dropLast().allSatisfy({ $0.result.outcome == .completed && $0.result.scratchURL == nil })
        else { return nil }
        self.id = id; preset = lead.suitePreset; self.runs = ordered
    }

    var sequential: DriveBenchmarkRun { runs[0] }
    var random4K: DriveBenchmarkRun? { runs.first { $0.result.workload == .random4K } }
    var isComplete: Bool {
        runs.count == preset.steps.count && runs.allSatisfy { $0.result.outcome == .completed && $0.result.scratchURL == nil }
    }

    func report() throws -> DriveBenchmarkSuiteReport {
        try DriveBenchmarkSuiteReport(preset: preset, reports: runs.map {
            try DriveBenchmarkReport(result: $0.result, recordedAt: $0.date)
        })
    }
}
