import Darwin
import Foundation
@testable import LocalStorage
import Testing

@Suite(.serialized)
struct DriveFileBenchmarkTests {
    @Test func latencyDistributionUsesFixedDoublingBucketsAndRejectsInvalidSamples() throws {
        let latency = DriveBenchmarkLatency([0, 0.000124, 0.000125, 0.00025, 0.0005,
                                             0.001, 0.002, 0.004, 0.008, 0.016])
        let buckets = try #require(latency.distribution?.buckets)
        #expect(latency.operations == 10 && buckets.count == 9)
        #expect(buckets.map(\.count) == [2, 1, 1, 1, 1, 1, 1, 1, 1])
        #expect(buckets.reduce(0) { $0 + $1.count } == latency.operations)
        #expect(buckets.first?.lowerBoundMilliseconds == 0 && buckets.first?.upperBoundMilliseconds == 0.125)
        #expect(buckets.last?.lowerBoundMilliseconds == 16 && buckets.last?.upperBoundMilliseconds == nil)
        #expect(latency.medianMilliseconds == 0.5 && latency.p95Milliseconds == 16)
        let bands = try #require(latency.percentileBands)
        #expect(bands.map(\.percentile) == [50, 95, 99])
        #expect(bands.map(\.bucketIndex) == [3, 8, 8])
        #expect(bands[0].lowerBoundMilliseconds == 0.5 && bands[0].upperBoundMilliseconds == 1)
        #expect(bands[1].lowerBoundMilliseconds == 16 && bands[1].upperBoundMilliseconds == nil)
        let measured = DriveBenchmarkResult(outcome: .completed, bytesWritten: 40_960, bytesRead: 40_960,
            writeSeconds: 1, readSeconds: 1, flushSeconds: 0.1, workload: .random4K,
            blockBytes: 4096, writeLatency: latency, readLatency: latency)
        let copied = try DriveBenchmarkReport(result: measured,
            recordedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let copiedBuckets = try #require(copied.writeAndFlush.ioLatency?.distribution)
        #expect(copiedBuckets.map(\.count) == buckets.map(\.count))
        #expect(copiedBuckets.reduce(0) { $0 + $1.count } == copied.writeAndFlush.completedOperations)
        #expect(copied.summary.contains("I/O latency distribution") && copied.summary.contains("[16.000,∞): 1"))
        #expect(copied.summary.contains("P50 [0.500,1.000) · P95 ≥16.000 · P99 ≥16.000"))
        let copiedJSON = try #require(JSONSerialization.jsonObject(with: Data(copied.json().utf8)) as? [String: Any])
        let write = try #require(copiedJSON["writeAndFlush"] as? [String: Any])
        let ioLatency = try #require(write["ioLatency"] as? [String: Any])
        let encodedBuckets = try #require(ioLatency["distribution"] as? [[String: Any]])
        #expect(copiedJSON["schemaVersion"] as? Int == 3 && encodedBuckets.count == 9)
        #expect(Set(ioLatency.keys) == Set(["medianMilliseconds", "p95Milliseconds", "p99Milliseconds", "distribution"]))
        #expect(encodedBuckets.compactMap { $0["count"] as? Int }.reduce(0, +) == latency.operations)
        #expect(encodedBuckets.first?["lowerBoundMilliseconds"] as? Double == 0)
        #expect(encodedBuckets.first?["upperBoundMilliseconds"] as? Double == 0.125)
        #expect(encodedBuckets.last?["upperBoundMilliseconds"] is NSNull)

        #expect(DriveBenchmarkLatency([]).distribution == nil)
        #expect(DriveBenchmarkLatency([]).percentileBands == nil)
        let belowEdge = try #require(DriveBenchmarkLatency([0.0001249]).percentileBands)
        let atEdge = try #require(DriveBenchmarkLatency([0.000125]).percentileBands)
        #expect(belowEdge.map(\.bucketIndex) == [0, 0, 0])
        #expect(atEdge.map(\.bucketIndex) == [1, 1, 1])
        for invalid in [Double.nan, .infinity, -0.001, .greatestFiniteMagnitude] {
            let invalidLatency = DriveBenchmarkLatency([0.001, invalid])
            #expect(invalidLatency.operations == 2 && invalidLatency.distribution == nil)
            #expect(invalidLatency.percentileBands == nil)
            #expect(invalidLatency.medianMilliseconds.isNaN && invalidLatency.p95Milliseconds.isNaN)
            let result = DriveBenchmarkResult(outcome: .completed, bytesWritten: 8_000_000,
                writeSeconds: 1, flushSeconds: 1, writeLatency: invalidLatency)
            let report = try DriveBenchmarkReport(result: result,
                recordedAt: Date(timeIntervalSince1970: 1_700_000_000))
            #expect(report.writeAndFlush.ioLatency == nil)
            let json = try report.json()
            #expect(!json.contains("NaN") && !json.contains("Infinity"))
        }
    }

    @Test func quickMixReportKeepsMeasuredRunsSeparateAndHidesSelectionIdentity() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let sequential = DriveBenchmarkResult(outcome: .completed, bytesWritten: 64 << 20, bytesRead: 64 << 20,
            writeSeconds: 1, readSeconds: 2, flushSeconds: 0.5, workload: .sequential,
            blockBytes: DriveSequentialBlockSize.mib1.bytes, cacheMode: .normal)
        let random = DriveBenchmarkResult(outcome: .completed, bytesWritten: 16 << 20, bytesRead: 16 << 20,
            writeSeconds: 3, readSeconds: 4, flushSeconds: 0.5, workload: .random4K,
            blockBytes: 4096, cacheMode: .normal, preparationBytesWritten: 16 << 20,
            writeLatency: .init(Array(repeating: 0.001, count: 4096)),
            readLatency: .init(Array(repeating: 0.002, count: 4096)))
        let first = try DriveBenchmarkReport(result: sequential, recordedAt: date)
        let second = try DriveBenchmarkReport(result: random, recordedAt: date.addingTimeInterval(2))
        let suite = try DriveBenchmarkSuiteReport(sequential: first, random4K: second)
        #expect(suite.outcome == .completed && suite.sequential.writeAndFlush.megabytesPerSecond != nil)
        #expect(suite.random4K?.readAndVerify.operationsPerSecond != nil)
        let json = try suite.json()
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(object["schemaVersion"] as? Int == 1 && object["preset"] as? String == "quick-mix-v1")
        #expect((object["sequential"] as? [String: Any])?["schemaVersion"] as? Int == 3)
        #expect((object["random4K"] as? [String: Any])?["workload"] as? String == "random4K")
        let randomPhase = (object["random4K"] as? [String: Any])?["writeAndFlush"] as? [String: Any]
        let randomLatency = randomPhase?["ioLatency"] as? [String: Any]
        let randomBuckets = randomLatency?["distribution"] as? [[String: Any]]
        let randomCounts = randomBuckets?.compactMap { $0["count"] as? Int }
        #expect(randomCounts?.count == 9 && randomCounts?.reduce(0, +) == 4096)
        #expect(suite.summary.contains("Sequential") && suite.summary.contains("Random 4 KiB"))
        let table = suite.metricsTable.split(separator: "\n").map {
            $0.split(separator: "\t", omittingEmptySubsequences: false)
        }
        #expect(table.count == 5 && table.allSatisfy { $0.count == 16 })
        #expect(table.dropFirst().map { $0[1] } == ["sequential", "sequential", "random4K", "random4K"])
        for text in [json, suite.summary, suite.metricsTable] {
            #expect(!text.contains("volumeName") && !text.contains("fileSystemID") && !text.contains("scratchURL"))
        }
        let stopped = try DriveBenchmarkSuiteReport(sequential: first, random4K: nil)
        #expect(stopped.outcome == .partial && stopped.summary.contains("Not started"))
        let failedRandom = DriveBenchmarkResult(outcome: .failed, failure: .cleanup,
            bytesWritten: 4096, workload: .random4K, blockBytes: 4096, cacheMode: .normal,
            scratchURL: URL(fileURLWithPath: "/generated/private-volume/private-scratch"))
        let failedReport = try DriveBenchmarkReport(result: failedRandom, recordedAt: date.addingTimeInterval(2))
        let failedSuite = try DriveBenchmarkSuiteReport(sequential: first, random4K: failedReport)
        let failedJSON = try failedSuite.json()
        #expect(failedSuite.outcome == .failed)
        #expect(!failedSuite.summary.contains("private-volume") && !failedSuite.summary.contains("private-scratch"))
        #expect(!failedJSON.contains("private-volume") && !failedJSON.contains("private-scratch"))
        #expect(throws: DriveBenchmarkSuiteReport.Failure.self) {
            _ = try DriveBenchmarkSuiteReport(sequential: second, random4K: first)
        }
    }

    @Test func allWorkloadsReportChecksEveryStageAndPreservesPartialResults() throws {
        let preset = DriveBenchmarkSuitePreset.allWorkloads
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let reports = try preset.steps.map { step in
            try DriveBenchmarkReport(result: .init(outcome: .completed, bytesWritten: step.size.bytes, bytesRead: step.size.bytes,
                writeSeconds: 1, readSeconds: 1, flushSeconds: 0.5, workload: step.workload,
                blockBytes: step.workload.blockBytes, cacheMode: .normal), recordedAt: date)
        }
        let suite = try DriveBenchmarkSuiteReport(preset: preset, reports: reports)
        let json = try #require(JSONSerialization.jsonObject(with: Data(suite.json().utf8)) as? [String: Any])
        #expect(suite.outcome == .completed && suite.metricsTable.split(separator: "\n").count == 7)
        #expect(json["schemaVersion"] as? Int == 2 && json["preset"] as? String == "all-workloads-v1")
        #expect(json["random16KRequestedBytes"] as? Int64 == 16 << 20)
        #expect((json["random16K"] as? [String: Any])?["workload"] as? String == "random16K")
        let cancelled = try DriveBenchmarkSuiteReport(preset: preset, reports: Array(reports.prefix(2)))
        #expect(cancelled.outcome == .partial && cancelled.random16K == nil)
        #expect(cancelled.summary.contains("Random 16 KiB run:\nNot started"))
        #expect(throws: DriveBenchmarkSuiteReport.Failure.self) {
            _ = try DriveBenchmarkSuiteReport(preset: preset, reports: [reports[0], reports[2]])
        }
        #expect(throws: DriveBenchmarkSuiteReport.Failure.self) {
            _ = try DriveBenchmarkSuiteReport(preset: .quickMix, reports: reports)
        }
    }

    @Test func sequentialThenRandomReuseOneGuardedEngineAndCleanEachStage() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let sentinel = root.appendingPathComponent("sentinel")
        try Data([7]).write(to: sentinel)
        let reader = DriveFileBenchmark()
        let selected = try await DriveFileBenchmark.prepareDirectory(root)
        #expect(selected.availableBytesAtSelection != nil)
        #expect(DriveBenchmarkSize.quick.minimumAvailableBytes == 80 << 20)
        #expect(DriveBenchmarkSize.extended.minimumAvailableBytes == 1040 << 20)
        #expect(try FileManager().contentsOfDirectory(atPath: root.path) == ["sentinel"])
        let sequentialProgress = BenchmarkProgressCapture()
        let sequential = await reader.runForTesting(in: selected, bytes: 8 << 20, cacheMode: .normal,
            progress: sequentialProgress.append)
        #expect(sequential.outcome == .completed && sequential.scratchURL == nil)
        #expect(try FileManager().contentsOfDirectory(atPath: root.path) == ["sentinel"])
        let randomProgress = BenchmarkProgressCapture()
        let random = await reader.runForTesting(in: selected, bytes: 1 << 20, workload: .random4K, cacheMode: .normal,
            progress: randomProgress.append)
        #expect(random.outcome == .completed && random.scratchURL == nil)
        #expect(random.preparationBytesWritten == 1 << 20 && random.writeLatency.operations == 256)
        #expect(try FileManager().contentsOfDirectory(atPath: root.path) == ["sentinel"])
        #expect(try Data(contentsOf: sentinel) == Data([7]))
        for (result, events) in [(sequential, sequentialProgress.events), (random, randomProgress.events)] {
            let bytes = result.bytesWritten, operations = Int(bytes) / result.blockBytes
            #expect(result.bytesRead == bytes && result.writeLatency.operations == operations
                && result.readLatency.operations == operations)
            #expect(result.writeLatency.distribution?.buckets.reduce(0) { $0 + $1.count } == operations)
            #expect(result.readLatency.distribution?.buckets.reduce(0) { $0 + $1.count } == operations)
            var phases: [DriveBenchmarkProgress.Phase] = []
            for event in events where phases.last != event.phase { phases.append(event.phase) }
            #expect(phases == [.preparing, .writing, .flushing, .reading, .cleaningUp])
            for phase in [DriveBenchmarkProgress.Phase.writing, .reading] {
                let completed = events.filter { $0.phase == phase }.map(\.completedBytes)
                #expect(completed.first == 0 && completed.contains(Int64(result.blockBytes)) && completed.last == bytes)
                #expect(completed == completed.sorted() && Set(completed).count == completed.count)
            }
            #expect(events.allSatisfy { $0.totalBytes == bytes })
        }
    }

    @Test func copiedReportHasBoundedFiniteSamplesAndNoRecoveryIdentity() throws {
        let samples = [DriveBenchmarkSample(phase: .writing, elapsedSeconds: .nan, megabytesPerSecond: 1),
            .init(phase: .reading, elapsedSeconds: 1, megabytesPerSecond: .infinity)]
            + (0..<605).map { DriveBenchmarkSample(phase: .writing, elapsedSeconds: Double($0), megabytesPerSecond: 4) }
        let result = DriveBenchmarkResult(outcome: .completed, bytesWritten: 8_000_000, bytesRead: 8_000_000,
            writeSeconds: .infinity, readSeconds: .nan, flushSeconds: 1,
            preparationSeconds: -1, writeLatency: .init([.infinity]), samples: samples,
            scratchURL: URL(fileURLWithPath: "/generated/private-volume/private-scratch"))
        let report = try DriveBenchmarkReport(result: result, recordedAt: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(report.performanceSamples.count == 600)
        #expect(report.preparationSeconds == nil && report.writeAndFlush.elapsedSeconds == nil && report.readAndVerify.elapsedSeconds == nil)
        #expect(report.writeAndFlush.megabytesPerSecond == nil && report.writeAndFlush.ioLatency == nil)
        let json = try report.json()
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(object["schemaVersion"] as? Int == 3 && object["cleanupNeeded"] as? Bool == true)
        #expect(object["cacheMode"] as? String == "tryNoCache")
        #expect((object["performanceSamples"] as? [[String: Any]])?.count == 600)
        for text in [json, report.summary] {
            #expect(!text.contains("private-volume") && !text.contains("private-scratch"))
            #expect(!text.contains("scratchURL") && !text.contains("fileSystemID") && !text.contains("volumeName"))
            #expect(!text.contains("NaN") && !text.contains("Infinity"))
        }
        #expect(throws: DriveBenchmarkReport.Failure.self) {
            try DriveBenchmarkReport(result: result, recordedAt: Date(timeIntervalSinceReferenceDate: .nan))
        }
    }

    @Test func copiedReportSeparatesCompletedMeasurementsFromPartialAndFailedFacts() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let complete = DriveBenchmarkResult(outcome: .completed, bytesWritten: 8_000_000, bytesRead: 8_000_000,
            writeSeconds: 1, readSeconds: 4, flushSeconds: 1,
            writeLatency: .init([0.001, 0.002]), readLatency: .init([0.003, 0.004]))
        let measured = try DriveBenchmarkReport(result: complete, recordedAt: date)
        #expect(measured.outcome == .completed && measured.writeAndFlush.megabytesPerSecond == 4)
        #expect(measured.writeAndFlush.operationsPerSecond == 1 && measured.readAndVerify.operationsPerSecond == 0.5)
        #expect(measured.writeAndFlush.ioLatency?.p95Milliseconds == 2)
        for outcome in [DriveBenchmarkResult.Outcome.cancelled, .failed] {
            let partial = DriveBenchmarkResult(outcome: outcome, failure: outcome == .failed ? .verification : nil,
                bytesWritten: 8_000_000, bytesRead: 1_000_000, writeSeconds: 1, readSeconds: 1, flushSeconds: 1,
                writeLatency: .init([0.001]), samples: [.init(phase: .writing, elapsedSeconds: 1, megabytesPerSecond: 8)])
            let report = try DriveBenchmarkReport(result: partial, recordedAt: date)
            #expect(report.outcome == (outcome == .cancelled ? .partial : .failed))
            #expect(report.writeAndFlush.completedBytes == 8_000_000 && report.readAndVerify.completedBytes == 1_000_000)
            #expect(report.writeAndFlush.elapsedSeconds == 2 && report.performanceSamples.isEmpty)
            #expect(report.writeAndFlush.megabytesPerSecond == nil && report.writeAndFlush.operationsPerSecond == nil && report.writeAndFlush.ioLatency == nil)
            #expect(report.summary.contains("Partial/failed observations") && !report.summary.contains(" MB/s"))
            #expect(report.summary.contains("not proof of hardware persistence"))
            #expect(report.failureCode == (outcome == .failed ? "verification" : nil))
            let writeRow = try #require(report.metricsTable.split(separator: "\n").dropFirst().first)
                .split(separator: "\t", omittingEmptySubsequences: false)
            #expect(writeRow.count == 16 && writeRow[8...12].allSatisfy(\.isEmpty))
            let object = try #require(JSONSerialization.jsonObject(with: Data(report.json().utf8)) as? [String: Any])
            #expect((object["writeAndFlush"] as? [String: Any])?["ioLatency"] == nil)
            #expect((object["readAndVerify"] as? [String: Any])?["ioLatency"] == nil)
        }
    }

    @Test(arguments: DriveBenchmarkWorkload.allCases.filter(\.isRandom))
    func randomAccessMeasuresEveryInitializedBlockAndCleansUp(workload: DriveBenchmarkWorkload) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let result = await DriveFileBenchmark().runForTesting(in: root, bytes: 1 << 20, workload: workload)
        let block = workload == .random4K ? 4 << 10 : 16 << 10
        let operations = (1 << 20) / block
        #expect(result.outcome == .completed && result.failure == nil)
        #expect(result.blockBytes == block && result.workload == workload)
        #expect(result.preparationBytesWritten == 1 << 20 && result.preparationSeconds > 0)
        #expect(result.bytesWritten == 1 << 20 && result.bytesRead == 1 << 20)
        #expect(result.writeLatency.operations == operations && result.readLatency.operations == operations)
        #expect(result.writeLatency.distribution?.buckets.reduce(0) { $0 + $1.count } == operations)
        #expect(result.readLatency.distribution?.buckets.reduce(0) { $0 + $1.count } == operations)
        #expect(result.writeLatency.medianMilliseconds <= result.writeLatency.p95Milliseconds)
        #expect(result.readLatency.p95Milliseconds <= result.readLatency.p99Milliseconds)
        #expect(!result.samples.isEmpty && result.samples.count <= 600)
        #expect(result.samples.allSatisfy { $0.elapsedSeconds >= 0 && $0.megabytesPerSecond.isFinite && $0.megabytesPerSecond >= 0 })
        #expect(result.scratchURL == nil)
        #expect(try FileManager().contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test(arguments: DriveSequentialBlockSize.allCases)
    func sequentialBlockChoicesKeepExactBytesAndOwnedCleanup(block: DriveSequentialBlockSize) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let result = await DriveFileBenchmark().runForTesting(in: root, bytes: 8 << 20,
            sequentialBlockSize: block, cacheMode: .normal)
        #expect(result.outcome == .completed && result.failure == nil)
        #expect(result.blockBytes == block.bytes && result.cacheMode == .normal)
        #expect(result.cacheBypass == .notAttempted)
        #expect(result.bytesWritten == 8 << 20 && result.bytesRead == 8 << 20)
        #expect(result.writeLatency.operations == (8 << 20) / block.bytes)
        #expect(result.readLatency.operations == (8 << 20) / block.bytes)
        #expect(result.scratchURL == nil)
        #expect(try FileManager().contentsOfDirectory(atPath: root.path).isEmpty)
        let report = try DriveBenchmarkReport(result: result, recordedAt: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(report.cacheMode == "normal" && report.blockBytes == block.bytes)
        #expect(report.summary.contains("normal policy; bypass not requested"))
    }

    @Test(arguments: DriveBenchmarkWorkload.allCases.filter(\.isRandom))
    func randomWorkloadDoesNotInheritSequentialBlockChoice(workload: DriveBenchmarkWorkload) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let result = await DriveFileBenchmark().runForTesting(in: root, bytes: 1 << 20, workload: workload,
            sequentialBlockSize: .mib4, cacheMode: .normal)
        let block = workload == .random4K ? 4 << 10 : 16 << 10
        let operations = (1 << 20) / block
        #expect(result.outcome == .completed && result.blockBytes == block)
        #expect(result.writeLatency.operations == operations && result.readLatency.operations == operations)
        #expect(result.preparationBytesWritten == 1 << 20)
        #expect(result.cacheBypass == .notAttempted && result.scratchURL == nil)
        let metric = result.workload.primaryMetric
        let report = try DriveBenchmarkReport(result: result, recordedAt: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(metric == .operationsPerSecond)
        #expect(metric.completedRate(result, writing: true) == Double(operations) / (result.writeSeconds + result.flushSeconds))
        #expect(metric.completedRate(result, writing: false) == report.readAndVerify.operationsPerSecond)
        #expect(report.summary.contains(workload == .random4K ? "Random 4 KiB" : "Random 16 KiB"))
        let sample = DriveBenchmarkSample(phase: .writing, elapsedSeconds: 0.5, megabytesPerSecond: 4.096)
        #expect(sample.rate(for: .random4K) == 1_000)
        #expect(sample.rate(for: .random16K) == 250)
        #expect(sample.rate(for: .sequential) == 4.096)
        #expect(metric.rate(bytes: 1 << 20, operations: 256, seconds: .infinity) == nil)
        #expect(try FileManager().contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func generatedReadbackAndCleanupLeaveChosenDirectoryUntouched() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let sentinel = root.appendingPathComponent("existing-sentinel")
        let contents = Data("preserve this generated fixture".utf8)
        try contents.write(to: sentinel)
        var before = stat()
        #expect(lstat(sentinel.path, &before) == 0)
        var parent = stat()
        #expect(lstat(root.path, &parent) == 0)
        let result = await DriveFileBenchmark().runForTesting(in: root, bytes: 8 << 20,
                                                             expectedFileSystemID: Int64(parent.st_dev))
        #expect(result.outcome == .completed)
        #expect(result.failure == nil)
        #expect(result.bytesWritten == 8 << 20 && result.bytesRead == 8 << 20)
        #expect(result.writeSeconds > 0 && result.readSeconds > 0 && result.flushSeconds > 0)
        #expect(result.flush == .fullSync || result.flush == .fileSyncOnly)
        #expect(result.cacheBypass == .enabled || result.cacheBypass == .unavailable)
        #expect(result.scratchURL == nil)
        #expect(try FileManager().contentsOfDirectory(atPath: root.path) == ["existing-sentinel"])
        #expect(try Data(contentsOf: sentinel) == contents)
        var after = stat()
        #expect(lstat(sentinel.path, &after) == 0)
        #expect(before.st_ino == after.st_ino && before.st_size == after.st_size)
        #expect(before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec &&
                before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec)
    }

    @Test func cancellationDrainsBeforeReturningAndRemovesOnlyOwnedStage() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let sentinel = root.appendingPathComponent("sentinel")
        try Data([7]).write(to: sentinel)
        let holder = BenchmarkTaskCancellation()
        let task = Task.detached {
            await DriveFileBenchmark().runForTesting(in: root, bytes: 8 << 20) { progress in
                if progress.phase == .writing && progress.completedBytes >= 1 << 20 { holder.cancel() }
            }
        }
        holder.install(task)
        let result = await task.value
        #expect(result.outcome == .cancelled)
        #expect(result.failure == nil && result.scratchURL == nil)
        #expect(result.bytesWritten == 1 << 20 && result.bytesRead == 0)
        #expect(try FileManager().contentsOfDirectory(atPath: root.path) == ["sentinel"])
        #expect(try Data(contentsOf: sentinel) == Data([7]))

        // Deliberately stall this owned worker's first completed chunk. The
        // cooperative deadline includes callback time and returns only after
        // cleanup; it does not pretend to interrupt an outstanding syscall.
        let timed = await DriveFileBenchmark().runForTesting(in: root, bytes: 8 << 20, elapsedCeiling: 0.1) { progress in
            if progress.phase == .writing && progress.completedBytes == 1 << 20 {
                Thread.sleep(forTimeInterval: 0.15)
            }
        }
        #expect(timed.outcome == .failed && timed.failure == .timedOut)
        #expect(timed.bytesWritten == 1 << 20 && timed.bytesRead == 0)
        #expect(timed.flush == .notAttempted && timed.scratchURL == nil)
        #expect(try FileManager().contentsOfDirectory(atPath: root.path) == ["sentinel"])
        #expect(try Data(contentsOf: sentinel) == Data([7]))
    }

    @Test(arguments: DriveBenchmarkWorkload.allCases)
    func changedGeneratedFileIsRefusedAndPreserved(workload: DriveBenchmarkWorkload) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let result = await DriveFileBenchmark().runForTesting(in: root, bytes: 8 << 20, workload: workload) { progress in
            guard progress.phase == .reading, progress.completedBytes == 0,
                  let scratch = try? benchmarkScratch(in: root) else { return }
            // This is our generated test file, never an owner file.
            if let handle = try? FileHandle(forWritingTo: scratch.appendingPathComponent("generated.dat")) {
                try? handle.write(contentsOf: Data(repeating: 255, count: 8))
                try? handle.close()
            }
        }
        #expect(result.outcome == .failed && result.failure == .verification)
        let scratch = try #require(result.scratchURL)
        #expect(scratch.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL)
        #expect(FileManager().fileExists(atPath: scratch.appendingPathComponent("generated.dat").path))
    }

    @Test func unexpectedAdditionPreventsRecursiveCleanup() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let result = await DriveFileBenchmark().runForTesting(in: root, bytes: 1 << 20) { progress in
            guard progress.phase == .reading, progress.completedBytes == 0,
                  let scratch = try? benchmarkScratch(in: root) else { return }
            try? Data([9]).write(to: scratch.appendingPathComponent("unexpected"))
        }
        #expect(result.outcome == .failed && result.failure == .cleanup)
        let scratch = try #require(result.scratchURL)
        #expect(try Data(contentsOf: scratch.appendingPathComponent("unexpected")) == Data([9]))
        #expect(FileManager().fileExists(atPath: scratch.appendingPathComponent("generated.dat").path))
    }

    @Test func redirectedOrWrongVolumeInputCreatesNothing() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager().createDirectory(at: target, withIntermediateDirectories: false)
        let link = root.appendingPathComponent("redirect", isDirectory: true)
        try FileManager().createSymbolicLink(at: link, withDestinationURL: target)
        let redirected = await DriveFileBenchmark().runForTesting(in: link, bytes: 1 << 20)
        #expect(redirected.failure == .invalidDirectory && redirected.scratchURL == nil)
        var info = stat()
        #expect(lstat(target.path, &info) == 0)
        let wrongVolume = await DriveFileBenchmark().runForTesting(in: target, bytes: 1 << 20,
                                                                  expectedFileSystemID: Int64(info.st_dev) + 1)
        #expect(wrongVolume.failure == .changed && wrongVolume.scratchURL == nil)
        #expect(try FileManager().contentsOfDirectory(atPath: target.path).isEmpty)

        let sentinel = target.appendingPathComponent("sentinel")
        try Data([4]).write(to: sentinel)
        let selected = try await DriveFileBenchmark.prepareDirectory(target)
        #expect(selected.fileSystemID == Int64(info.st_dev))
        #expect(!String(describing: selected).contains(target.path))
        #expect(!String(reflecting: selected).contains(target.path))
        let retained = root.appendingPathComponent("retained-original", isDirectory: true)
        try FileManager().moveItem(at: target, to: retained)
        try FileManager().createDirectory(at: target, withIntermediateDirectories: false)
        let replaced = await DriveFileBenchmark().runForTesting(in: selected, bytes: 1 << 20)
        #expect(replaced.failure == .changed && replaced.scratchURL == nil)
        #expect(replaced.bytesWritten == 0 && replaced.bytesRead == 0)
        #expect(try FileManager().contentsOfDirectory(atPath: target.path).isEmpty)
        #expect(try FileManager().contentsOfDirectory(atPath: retained.path) == ["sentinel"])
        #expect(try Data(contentsOf: retained.appendingPathComponent("sentinel")) == Data([4]))
        #expect(DriveBenchmarkSize.allCases.map(\.bytes) == [16 << 20, 64 << 20, 256 << 20, 1024 << 20])
    }
}

private func benchmarkScratch(in root: URL) throws -> URL {
    let entries = try FileManager().contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    return try #require(entries.first { $0.lastPathComponent.hasPrefix(".traverse-benchmark-") })
}

private final class BenchmarkProgressCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [DriveBenchmarkProgress] = []
    var events: [DriveBenchmarkProgress] { lock.withLock { values } }
    func append(_ progress: DriveBenchmarkProgress) { lock.withLock { values.append(progress) } }
}

/// Installation can race the first callback; retain an early cancellation and
/// apply it as soon as the test's task exists. This owns no filesystem state.
private final class BenchmarkTaskCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<DriveBenchmarkResult, Never>?
    private var requested = false
    func install(_ task: Task<DriveBenchmarkResult, Never>) {
        lock.withLock { self.task = task; if requested { task.cancel() } }
    }
    func cancel() { lock.withLock { requested = true; task?.cancel() } }
}
