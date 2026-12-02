import Foundation

public enum DriveBenchmarkSuitePreset: String, CaseIterable, Sendable {
    case quickMix = "quick-mix-v1"
    case allWorkloads = "all-workloads-v1"

    public struct Step: Sendable, Equatable {
        public let size: DriveBenchmarkSize
        public let workload: DriveBenchmarkWorkload
        public let block: DriveSequentialBlockSize

        public init(size: DriveBenchmarkSize, workload: DriveBenchmarkWorkload, block: DriveSequentialBlockSize = .mib1) {
            self.size = size; self.workload = workload; self.block = block
        }

        public var title: String { "\(workload.title) · \(size.bytes >> 20) MiB" }
        var blockBytes: Int { workload.isRandom ? workload.blockBytes : block.bytes }
    }

    public var title: String { self == .quickMix ? "Quick Mix" : "All Workloads" }

    public var steps: [Step] {
        var steps = [Step(size: .quick, workload: .sequential), Step(size: .compact, workload: .random4K)]
        if self == .allWorkloads { steps.append(.init(size: .compact, workload: .random16K)) }
        return steps
    }
}

/// A clipboard projection of sequentially admitted, individually measured runs.
/// Results can be a prefix when Stop or a failure prevents the following stage.
public struct DriveBenchmarkSuiteReport: Sendable, Encodable {
    public enum Failure: Error { case incompatibleRuns }

    public let schemaVersion: Int
    public let measurement = "generated-file-workload-suite"
    public let preset: String
    public let sequentialRequestedBytes: Int64
    public let random4KRequestedBytes: Int64
    public let random16KRequestedBytes: Int64?
    public let outcome: DriveBenchmarkReport.Outcome
    public let sequential: DriveBenchmarkReport
    public let random4K: DriveBenchmarkReport?
    public let random16K: DriveBenchmarkReport?
    public let semantics = "Each run has its own preparation, measured phases, flush and guarded cleanup. Rates and I/O latency belong to their named run; no combined speed or device-health score is inferred."

    public init(sequential: DriveBenchmarkReport, random4K: DriveBenchmarkReport?) throws {
        try self.init(preset: .quickMix, reports: [sequential] + (random4K.map { [$0] } ?? []))
    }

    public init(preset: DriveBenchmarkSuitePreset, reports: [DriveBenchmarkReport]) throws {
        let steps = preset.steps
        guard let first = reports.first, let last = reports.last, reports.count <= steps.count,
              reports.dropLast().allSatisfy({ $0.outcome == .completed }),
              zip(steps, reports).allSatisfy({ step, report in
                  report.workload == step.workload.rawValue && report.blockBytes == step.blockBytes
                      && report.cacheMode == first.cacheMode && Self.bytesFit(report, requested: step.size.bytes)
              }) else { throw Failure.incompatibleRuns }
        schemaVersion = preset == .quickMix ? 1 : 2
        self.preset = preset.rawValue
        sequentialRequestedBytes = steps[0].size.bytes
        random4KRequestedBytes = steps[1].size.bytes
        sequential = first
        random4K = reports.count > 1 ? reports[1] : nil
        random16K = reports.count > 2 ? reports[2] : nil
        random16KRequestedBytes = steps.count > 2 ? steps[2].size.bytes : nil
        if last.outcome == .failed { outcome = .failed }
        else { outcome = reports.count == steps.count && last.outcome == .completed ? .completed : .partial }
    }

    public func json() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    public var metricsTable: String {
        DriveBenchmarkReport.metricsTable(for: [sequential, random4K, random16K].compactMap { $0 })
    }

    public var summary: String {
        let configuration = DriveBenchmarkSuitePreset(rawValue: preset) ?? .quickMix
        let reports: [DriveBenchmarkReport?] = [sequential, random4K, random16K]
        var lines = ["Traverse \(configuration.title) file benchmark",
            "Outcome: \(outcome == .completed ? "Completed" : outcome == .partial ? "Partial" : "Failed")",
            "Preset: " + configuration.steps.map(\.title).joined(separator: ", ") + ", one outstanding I/O"]
        for (step, report) in zip(configuration.steps, reports) {
            lines.append(step.workload.title + " run:")
            lines.append(report?.summary ?? "Not started. The preceding run did not complete or Stop was requested.")
        }
        lines.append(semantics)
        return lines.joined(separator: "\n")
    }

    private static func bytesFit(_ report: DriveBenchmarkReport, requested: Int64) -> Bool {
        let written = report.writeAndFlush.completedBytes, read = report.readAndVerify.completedBytes
        guard written >= 0, read >= 0, written <= requested, read <= requested,
              report.preparationBytesWritten >= 0, report.preparationBytesWritten <= requested else { return false }
        return report.outcome != .completed || written == requested && read == requested && !report.cleanupNeeded
    }
}
