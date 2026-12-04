import CryptoKit
import Darwin
import Foundation
@testable import FileOperations
import Synchronization
import Testing

private struct ProfileUsage: Codable {
    let userSeconds: Double
    let systemSeconds: Double
    let processLifetimePeakRSSBytes: Int64
    let residentBytes: UInt64
    init() throws {
        var value = rusage()
        guard getrusage(RUSAGE_SELF, &value) == 0 else { throw posixFailure() }
        userSeconds = Double(value.ru_utime.tv_sec) + Double(value.ru_utime.tv_usec) / 1_000_000
        systemSeconds = Double(value.ru_stime.tv_sec) + Double(value.ru_stime.tv_usec) / 1_000_000
        processLifetimePeakRSSBytes = Int64(value.ru_maxrss)
        residentBytes = try profileResidentBytes()
    }
}

private func profileResidentBytes() throws -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { throw FileOperationFailure.ioFailure }
    return UInt64(info.resident_size)
}

private func profileOpenDescriptorCount() -> Int {
    // Public F_GETFD probes, bounded independently of the process descriptor limit.
    (0..<min(getdtablesize(), 4096)).reduce(0) { $0 + (fcntl($1, F_GETFD) == -1 ? 0 : 1) }
}

private final class ProfileProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var phase: OperationProgressPhase?
    private var stamp: TimeInterval?
    private var durations: [String: Double] = [:]
    private var callbacks = 0
    private var peakDescriptors = 0
    private var peakResidentBytes: UInt64 = 0
    private var lastProbe = -Double.infinity
    private var maxCopyBytes: Int64 = 0
    private var terminal = false
    private var heldProbes = 0
    private var heldPeakDescriptors = 0
    private var heldPeakResidentBytes: UInt64 = 0
    func observeHeldDescriptors() throws {
        let descriptors = profileOpenDescriptorCount(), resident = try profileResidentBytes()
        lock.withLock {
            heldProbes += 1; heldPeakDescriptors = max(heldPeakDescriptors, descriptors)
            heldPeakResidentBytes = max(heldPeakResidentBytes, resident)
        }
    }
    func observe(_ value: OperationProgress) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock {
            if let phase, let stamp { durations[phase.rawValue, default: 0] += now - stamp }
            phase = value.phase; stamp = now; callbacks += 1
            if value.phase == .copying { maxCopyBytes = max(maxCopyBytes, value.bytesCompleted ?? 0) }
            if now - lastProbe >= 0.1 {
                peakDescriptors = max(peakDescriptors, profileOpenDescriptorCount())
                peakResidentBytes = max(peakResidentBytes, (try? profileResidentBytes()) ?? 0)
                lastProbe = now
            }
            terminal = value.isTerminal
        }
    }
    var summary: Summary { lock.withLock { Summary(observedPhaseSeconds: durations, callbacks: callbacks,
        sampledPeakOpenDescriptors: peakDescriptors, sampledPeakResidentBytes: peakResidentBytes,
        maximumObservedCopyPhaseBytes: maxCopyBytes, terminalObserved: terminal,
        heldNodeProbeCount: heldProbes, heldNodePeakOpenDescriptors: heldPeakDescriptors,
        heldNodePeakResidentBytes: heldPeakResidentBytes) } }
    struct Summary: Codable {
        let observedPhaseSeconds: [String: Double]
        let callbacks: Int
        let sampledPeakOpenDescriptors: Int
        let sampledPeakResidentBytes: UInt64
        let maximumObservedCopyPhaseBytes: Int64
        let terminalObserved: Bool
        let heldNodeProbeCount: Int
        let heldNodePeakOpenDescriptors: Int
        let heldNodePeakResidentBytes: UInt64
    }
}

private final class ProfileSparseRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [Bool] = []
    func record(_ requested: Bool) { lock.withLock { requests.append(requested) } }
    var observed: [Bool] { lock.withLock { requests } }
}

private final class ProfileCloneCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var files = 0
    func record() { lock.withLock { files += 1 } }
    var count: Int { lock.withLock { files } }
}

private struct ProfileSparseFile: Encodable {
    let logicalBytes: Int64
    let allocatedBlocks512: Int64
    let hasHole: Bool
}

private struct ProfileSparsePair: Encodable {
    let source: ProfileSparseFile
    let destination: ProfileSparseFile
}

private func createProfileSparseFile(_ url: URL, length: Int, byte: UInt8) throws {
    let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw posixFailure() }
    defer { close(fd) }
    let edge = Data(repeating: byte, count: 4_096)
    guard ftruncate(fd, off_t(length)) == 0,
          edge.withUnsafeBytes({ pwrite(fd, $0.baseAddress, $0.count, 0) }) == edge.count,
          edge.withUnsafeBytes({ pwrite(fd, $0.baseAddress, $0.count, off_t(length - edge.count)) }) == edge.count,
          fsync(fd) == 0 else { throw posixFailure() }
}

private func observeProfileSparseFile(_ url: URL) throws -> (allocation: ProfileSparseFile, digest: Data) {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw posixFailure() }
    defer { close(fd) }
    var facts = stat()
    guard fstat(fd, &facts) == 0, facts.st_mode & S_IFMT == S_IFREG else { throw FileOperationFailure.invalidRequest }
    let before = EntrySnapshot(facts)
    let firstHole = lseek(fd, 0, SEEK_HOLE)
    guard firstHole >= 0 || (firstHole == -1 && errno == ENXIO) else { throw posixFailure() }
    var hash = SHA256(), buffer = Data(count: 256 << 10), offset: off_t = 0
    while offset < facts.st_size {
        let received = buffer.withUnsafeMutableBytes {
            pread(fd, $0.baseAddress, min($0.count, Int(facts.st_size - offset)), offset)
        }
        if received < 0, errno == EINTR { continue }
        guard received > 0 else { throw FileOperationFailure.sourceChanged }
        hash.update(data: buffer.prefix(received))
        offset += off_t(received)
    }
    guard try EntrySnapshot(fd: fd) == before else { throw FileOperationFailure.sourceChanged }
    return (.init(logicalBytes: Int64(facts.st_size), allocatedBlocks512: Int64(facts.st_blocks),
        hasHole: firstHole >= 0 && firstHole < facts.st_size), Data(hash.finalize()))
}

private struct ProfileReceipt: Encodable {
    let schema = 1
    let workload: String
    let profiling: Bool
    let regularFileCount: Int
    let topLevelInputCount: Int
    let logicalSourceBytes: Int64
    let maximumFixtureDepth: Int
    let operationSeconds: Double
    let before: ProfileUsage
    let after: ProfileUsage
    let openDescriptorsBefore: Int
    let openDescriptorsAfter: Int
    let descriptorProbeLimit = 4096
    let descriptorLimit: Int32
    let completedCopyUndoCycles: Int
    let openDescriptorsAfterEachCycle: [Int]
    let residentBytesAfterEachCycle: [UInt64]
    let progress: ProfileProgress.Summary?
    let journalMetrics: JournalMetrics.Snapshot?
    let sparseFiles: [ProfileSparsePair]?
    let sparseRequests: [Bool]?
    let keepBothOccupants: Int?
    let privatelyClonedFiles: Int?
    let groupedInventoryLanes: Int?
    let moveUndoVerificationLanes: Int?
    let moveSourceVerificationLanes: Int?
    let disposition: String
    let limitations = "Fresh worker; uncontrolled filesystem cache. getrusage RSS is process-lifetime peak; Mach resident bytes are current/sampled working memory. FD and working-memory maxima are sampled, not exact. FD probes cap at4096. Coalesced callback phase durations and bytes are observations, not syscall timers, complete byte accounting, or physical I/O. No paths or content are exported."
}

@Suite(.serialized) struct IntegrityProfileTests {
    /// The ordinary regression crosses read-buffer boundaries and alternates long,
    /// short and empty files. The opt-in profile expands only the tiny-file fanout.
    @Test func verifiedTreeMixedFileReads() throws {
        let profiling = ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_VERIFIED_TREE_PROFILE"] == "1"
        let root = try FileOperationTestFixtures.base().appendingPathComponent("verified-tree-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let sizes = [0, 1, 262_143, 262_144, 262_145, 524_305, 3]
            + (profiling ? Array(repeating: 113, count: 2_048) + [4_194_321] : [])
        var expected: [String: Data] = [:]
        for (index, size) in sizes.enumerated() {
            let name = String(format: "generated-%04d.bin", index)
            let bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ index) })
            try bytes.write(to: root.appendingPathComponent(name), options: .withoutOverwriting)
            expected[name] = Data(SHA256.hash(data: bytes))
        }
        var seconds: [Double] = []
        var first: VerifiedTree?
        for _ in 0..<(profiling ? 5 : 1) {
            let meter = NativeTrashWalkMeter()
            let start = ProcessInfo.processInfo.systemUptime
            let value = try verifiedTree(root, cancellation: OperationCancellation(),
                                         expectedFileContents: expected, nativeTrashWalkMeter: meter)
            seconds.append(ProcessInfo.processInfo.systemUptime - start)
            if let first { #expect(value == first) } else { first = value }
            let counts = meter.snapshot
            #expect(counts.valid && counts.entries == sizes.count + 1)
            #expect(counts.bodyBytes == Int64(sizes.reduce(0, +)))
        }
        if profiling {
            let report: [String: Any] = ["schema": 1, "regularFiles": sizes.count,
                "logicalBytesPerWalk": sizes.reduce(0, +), "seconds": seconds,
                "medianSeconds": seconds.sorted()[seconds.count / 2],
                "limitations": "Warm repeated generated walk; uncontrolled OS cache. Not physical reads or end-to-end Trash latency."]
            let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            print("VERIFIED_TREE_PROFILE_JSON " + String(decoding: data, as: UTF8.self))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_INTEGRITY_PROFILE"] == "1"))
    func generatedFixtureWorker() async throws {
        let environment = ProcessInfo.processInfo.environment
        let workload = environment["MAC_EXPLORER_INTEGRITY_PROFILE_CASE"] ?? "large"
        let enabled = environment["MAC_EXPLORER_INTEGRITY_PROFILE_OBSERVER"] != "0"
        let groupedUndo = workload == "application-grouped-undo"
        guard let inventoryLanes = Int(environment["MAC_EXPLORER_INTEGRITY_PROFILE_GROUPED_LANES"] ?? "0"),
              (0...GroupedCopyFilesystemEvidence.maximumInventoryLanes).contains(inventoryLanes),
              inventoryLanes == 0 || groupedUndo else { throw FileOperationFailure.invalidRequest }
        let largeOrdinaryCopy = workload == "application-copy-bodies"
        let mixedKeepBoth = workload == "application-copy-keep-both-mixed"
        let keepBothBatch = workload == "application-copy-keep-both-batch" || mixedKeepBoth
        let keepBoth = keepBothBatch || workload == "application-copy-keep-both"
        let largeGroupedCopy = workload == "application-grouped-bodies"
        let largeOrdinaryMoveUndo = workload == "move-bodies-undo"
        let largeOrdinaryMove = workload == "move-bodies" || largeOrdinaryMoveUndo
        let sparseOrdinaryCopy = workload == "application-copy-sparse"
        let largeDirectoryCopy = workload == "application-copy-large-directory"
        let directoryCopy = largeDirectoryCopy || workload == "application-copy-directory"
        let sparseExperiment = environment["MAC_EXPLORER_INTEGRITY_PROFILE_SPARSE_COPY"] == "1"
        guard !sparseExperiment || sparseOrdinaryCopy else { throw FileOperationFailure.invalidRequest }
        let applicationState = groupedUndo || largeOrdinaryCopy || keepBoth || largeGroupedCopy || sparseOrdinaryCopy || directoryCopy
            || ["application-copy-batch", "application-grouped-batch"].contains(workload)
        let grouped = groupedUndo || largeGroupedCopy || ["grouped-batch", "grouped-private-batch", "application-grouped-batch"].contains(workload)
        let privateStage = applicationState || ["private-batch", "grouped-private-batch"].contains(workload)
        let regularMove = workload == "move-batch" || largeOrdinaryMove
        let directoryMove = workload == "move-directory"
        let move = regularMove || directoryMove
        let batch = grouped || (privateStage && !directoryCopy && !keepBoth) || regularMove || workload == "batch"
        guard let batchInputs = Int(environment["MAC_EXPLORER_INTEGRITY_PROFILE_BATCH_INPUTS"] ?? "1024"),
              [4, 8, 16, 32, 64, 128, 256, 512, 1024].contains(batchInputs) else { throw FileOperationFailure.invalidRequest }
        guard ["large", "fanout", "deep", "batch", "private-batch", "grouped-batch", "grouped-private-batch",
               "application-copy-batch", "application-copy-bodies", "application-copy-sparse", "application-copy-directory",
               "application-copy-large-directory", "application-copy-keep-both", "application-copy-keep-both-batch", "application-copy-keep-both-mixed",
               "application-grouped-batch", "application-grouped-bodies",
               "application-grouped-undo", "move-batch", "move-bodies", "move-bodies-undo", "move-directory", "cycles"].contains(workload)
        else { throw FileOperationFailure.invalidRequest }
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let base = package.appendingPathComponent(".build/test-fixtures")
        guard base.resolvingSymlinksInPath().path == base.path else { throw FileOperationFailure.invalidRequest }
        try FileManager().createDirectory(at: base, withIntermediateDirectories: true)
        let root = base.appendingPathComponent("integrity-profile-" + UUID().uuidString)
        try FileManager().createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager().removeItem(at: root) }
        let source = root.appendingPathComponent("source"), destination = root.appendingPathComponent("destination")
        try FileManager().createDirectory(at: source, withIntermediateDirectories: false)
        try FileManager().createDirectory(at: destination, withIntermediateDirectories: false)
        var sources = [source]
        var bytes: Int64 = 0
        var count = 0
        var depth = 1
        var occupiedNames: Set<String> = []
        let smallFile = Data(repeating: 0x4d, count: 256)
        let largeFileBytes = (largeDirectoryCopy ? 16 : largeGroupedCopy || keepBothBatch ? 32 : 64) << 20
        func createLargeFile(_ url: URL, byte: UInt8) throws {
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw posixFailure() }
            defer { close(fd) }
            let block = Data(repeating: byte, count: 1 << 20)
            for _ in 0..<(largeFileBytes / block.count) { try writeAllFileBytes(block, to: fd, check: {}) }
            guard fsync(fd) == 0 else { throw posixFailure() }
        }
        switch workload {
        case "large":
            try createLargeFile(source.appendingPathComponent("generated.bin"), byte: 0x69)
            bytes = Int64(largeFileBytes); count = 1
        case "application-copy-keep-both", "application-copy-keep-both-batch", "application-copy-keep-both-mixed":
            count = keepBothBatch ? 4 : 1
            sources = try (0..<count).map { index in
                let name = "item-\(index).bin"
                let input = source.appendingPathComponent(name)
                try createLargeFile(input, byte: UInt8(0x69 + index))
                if !mixedKeepBoth || index.isMultiple(of: 2) {
                    try smallFile.write(to: destination.appendingPathComponent(name), options: .withoutOverwriting)
                    occupiedNames.insert(name)
                }
                return input
            }
            bytes = Int64(count * largeFileBytes)
        case "application-copy-bodies", "application-grouped-bodies", "move-bodies", "move-bodies-undo":
            count = 4
            sources = try (0..<count).map { index in
                let input = source.appendingPathComponent("item-\(index)")
                try createLargeFile(input, byte: UInt8(0x69 + index))
                return input
            }
            bytes = Int64(count * largeFileBytes)
        case "application-copy-sparse":
            count = 2
            let length = 256 << 20
            sources = try (0..<count).map { index in
                let url = source.appendingPathComponent("item-\(index)")
                try createProfileSparseFile(url, length: length, byte: UInt8(0x51 + index))
                return url
            }
            bytes = Int64(count * length)
        case "move-directory", "application-copy-directory":
            let branches = 8, filesPerBranch = 16, fileBytes = 1 << 20
            count = branches * filesPerBranch
            bytes = Int64(count * fileBytes)
            depth = 2
            for branch in 0..<branches {
                let folder = source.appendingPathComponent("branch-\(branch)", isDirectory: true)
                try FileManager().createDirectory(at: folder, withIntermediateDirectories: false)
                let body = Data(repeating: UInt8(0x40 + branch), count: fileBytes)
                for index in 0..<filesPerBranch {
                    try body.write(to: folder.appendingPathComponent("item-\(index)"), options: .withoutOverwriting)
                }
            }
        case "application-copy-large-directory":
            count = 8
            bytes = Int64(count * largeFileBytes)
            depth = 2
            for branch in 0..<2 {
                let folder = source.appendingPathComponent("branch-\(branch)", isDirectory: true)
                try FileManager().createDirectory(at: folder, withIntermediateDirectories: false)
                for index in 0..<4 {
                    try createLargeFile(folder.appendingPathComponent("item-\(index)"), byte: UInt8(0x40 + 4 * branch + index))
                }
            }
        case "fanout", "batch", "private-batch", "grouped-batch", "grouped-private-batch",
             "application-copy-batch", "application-grouped-batch", "application-grouped-undo", "move-batch", "cycles":
            count = workload == "fanout" ? 10_001 : workload == "cycles" ? 32 : batchInputs
            for index in 0..<count { try smallFile.write(to: source.appendingPathComponent("item-\(index)"), options: .withoutOverwriting) }
            bytes = Int64(count * smallFile.count)
            if batch { sources = (0..<batchInputs).map { source.appendingPathComponent("item-\($0)") } }
        default:
            var leaf = source
            for _ in 0..<32 { leaf.appendPathComponent("child"); try FileManager().createDirectory(at: leaf, withIntermediateDirectories: false) }
            try Data(repeating: 0x17, count: 1024).write(to: leaf.appendingPathComponent("item"), options: .withoutOverwriting)
            bytes = 1024; count = 1; depth = 33
        }
        let receipt = ProfileProgress()
        let heldProbes = workload == "deep" && enabled && environment["MAC_EXPLORER_INTEGRITY_PROFILE_HELD_PROBES"] == "1"
        let journalMetrics = environment["MAC_EXPLORER_INTEGRITY_PROFILE_JOURNAL"] == "1" ? JournalMetrics() : nil
        var hooks = RecoveryHooks(journalHooks: JournalStorageHooks(metrics: journalMetrics),
            copyFaults: heldProbes ? CopyFaultHooks(beforeNativeCopy: { _, _ in try receipt.observeHeldDescriptors() }) : CopyFaultHooks())
        let observedInventoryLanes = Mutex(Set<Int>())
        let observedMoveUndoLanes = Mutex(Set<Int>())
        let observedMoveSourceLanes = Mutex(Set<Int>())
        if groupedUndo {
            hooks.groupedRecovery.beforeInventoryLaneRead = { lane in _ = observedInventoryLanes.withLock { $0.insert(lane) } }
        }
        if inventoryLanes > 0 { hooks.groupedRecovery.inventoryLanes = inventoryLanes }
        if largeOrdinaryMoveUndo {
            hooks.beforeMoveUndoVerificationLane = { lane, _ in _ = observedMoveUndoLanes.withLock { $0.insert(lane) } }
        }
        if largeOrdinaryMove {
            hooks.beforeMoveSourceVerificationLane = { lane, _ in _ = observedMoveSourceLanes.withLock { $0.insert(lane) } }
        }
        let sparseRequests = ProfileSparseRequests()
        if sparseExperiment { hooks.sparseDataExperiment = { requested, _ in sparseRequests.record(requested) } }
        let clones = ProfileCloneCounter()
        if directoryCopy { hooks.didClonePrivateDirectoryFile = clones.record }
        if grouped && !applicationState {
            try OperationJournal.writeExclusive(GroupedCopyQualification.marker, name: GroupedCopyQualification.markerName,
                anchor: DirectoryAnchor(root, resolve: false))
            hooks.groupedCopy.qualification = try GroupedCopyQualification(root: root)
        }
        let state = root.appendingPathComponent("state", isDirectory: true)
        if privateStage {
            try FileManager().createDirectory(at: state, withIntermediateDirectories: false,
                                              attributes: [.posixPermissions: 0o700])
        }
        let journalDirectory = (privateStage ? state : root).appendingPathComponent("journal")
        var undoID: UUID?
        var copiedIdentities: [String: EntrySnapshot] = [:]
        if applicationState {
            let seed = (directoryCopy ? root : source).appendingPathComponent("seed.txt")
            let seedDestination = root.appendingPathComponent("seed-destination", isDirectory: true)
            try smallFile.write(to: seed, options: .withoutOverwriting)
            try FileManager().createDirectory(at: seedDestination, withIntermediateDirectories: false)
            let first = RecoverableFileOperations(journalDirectory: journalDirectory, protecting: [state],
                prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
            let seeded = await first.perform(.copy(sources: [seed], destinationDirectory: seedDestination))
            try #require(seeded.result.disposition == .succeeded, "Starter copy outcomes: \(seeded.result.items.map(\.status))")
            try #require(try Data(contentsOf: seedDestination.appendingPathComponent("seed.txt")) == smallFile)
            if groupedUndo {
                let plan = try await first.prepareTransfer(sources: sources, destinationDirectory: destination, move: false)
                try #require(plan.groupedCopy != nil)
                let copied = await first.perform(plan)
                try #require(copied.result.disposition == .succeeded)
                undoID = copied.recordID
                if inventoryLanes > 0 {
                    let recordID = try #require(undoID)
                    let journal = try OperationJournal(journalDirectory)
                    guard case .groupedCopyV1(let record)? = try journal.inspectCatalogRecord(recordID),
                          record.head.privateStage?.location == .application,
                          record.groups.count >= inventoryLanes else { throw FileOperationFailure.invalidRequest }
                }
                let parent = try DirectoryAnchor(destination, resolve: false)
                for item in sources {
                    let name = item.lastPathComponent
                    try #require(Data(contentsOf: destination.appendingPathComponent(name)) == smallFile)
                    copiedIdentities[name] = try EntrySnapshot(parent: parent.fd, name: name)
                }
            }
        }
        let service = RecoverableFileOperations(journalDirectory: journalDirectory, hooks: hooks,
            protecting: privateStage ? [state] : [], prefersPrivateTransferStorage: privateStage,
            automaticallyGroupsPrivateCopies: applicationState && grouped, prefersSparsePrivateCopies: sparseExperiment)
        var movedIdentities: [EntrySnapshot] = []
        if regularMove {
            let parent = try DirectoryAnchor(source, resolve: false)
            movedIdentities = try sources.map { try EntrySnapshot(parent: parent.fd, name: $0.lastPathComponent) }
        }
        if largeOrdinaryMove {
            let target = try DirectoryAnchor(destination, resolve: false)
            try #require(try PersistentVolumeBinding.qualified(in: target) != nil)
            try #require(movedIdentities.allSatisfy { $0.device == target.device && $0.type == S_IFREG })
        }
        let originalLargeMoves = largeOrdinaryMove ? try sources.map { try verifiedTree($0, cancellation: .init()) } : []
        if largeOrdinaryMoveUndo {
            let starter = RecoverableFileOperations(journalDirectory: journalDirectory)
            let plan = try await starter.prepareTransfer(sources: sources, destinationDirectory: destination, move: true)
            let moved = await starter.perform(plan)
            try #require(moved.result.disposition == .succeeded)
            let undoRecordID = try #require(moved.recordID)
            undoID = undoRecordID
            let stored = try OperationJournal(journalDirectory).inspectRecord(undoRecordID)
            let committed = try #require(stored)
            try #require(committed.version == 3 && committed.state == "committed" && committed.areas.isEmpty && committed.steps.count == sources.count)
            for (index, file) in sources.enumerated() {
                let output = destination.appendingPathComponent(file.lastPathComponent)
                let installed = try verifiedTree(output, cancellation: .init())
                try #require(!FileManager().fileExists(atPath: file.path) && originalLargeMoves[index].matches(installed)
                    && committed.steps[index].after?.matches(installed) == true)
            }
        }
        let originalDirectory = directoryMove
            ? try ContinuationGuard.observe(source, cancellation: .init(), budget: .init()) : nil
        let directoryCopySource = directoryCopy ? try verifiedTree(source, cancellation: .init()) : nil
        let sparseInputs = sparseOrdinaryCopy ? try sources.map(observeProfileSparseFile) : []
        try #require(sparseInputs.allSatisfy { $0.allocation.hasHole && $0.allocation.logicalBytes == 256 << 20 })
        let occupants = sources.filter { occupiedNames.contains($0.lastPathComponent) }
            .map { destination.appendingPathComponent($0.lastPathComponent) }
        let occupantsBefore = try occupants.map { try verifiedTree($0, cancellation: .init()) }
        let callback: (@Sendable (OperationProgress) -> Void)? = enabled ? receipt.observe : nil
        let before = try ProfileUsage(), descriptorsBefore = profileOpenDescriptorCount()
        let start = ProcessInfo.processInfo.systemUptime
        let result = try await {
            if let undoID { return await service.undo(recordID: undoID, progress: callback) }
            let plan = try await service.prepareTransfer(sources: sources, destinationDirectory: destination, move: move, progress: callback)
            try #require((plan.groupedCopy != nil) == grouped)
            let choices: [UUID: TransferConflictResolution]
            if keepBoth {
                try #require(plan.conflicts.count == occupants.count)
                choices = Dictionary(uniqueKeysWithValues: plan.conflicts.map { ($0.id, .keepBoth) })
            } else { choices = [:] }
            return await service.perform(plan, resolutions: choices, progress: callback)
        }()
        var cycleFDs: [Int] = [], cycleRSS: [UInt64] = []
        if workload == "cycles" {
            var current = result
            for cycle in 0..<8 {
                try #require(current.result.disposition == .succeeded)
                let id = try #require(current.recordID)
                let undone = await service.undo(recordID: id, progress: callback)
                try #require(undone.result.disposition == .succeeded)
                cycleFDs.append(profileOpenDescriptorCount()); cycleRSS.append(try profileResidentBytes())
                if cycle < 7 {
                    let next = try await service.prepareTransfer(sources: sources, destinationDirectory: destination, move: false, progress: callback)
                    current = await service.perform(next, progress: callback)
                }
            }
            // The worker/progress queues may initialize on the first cycle; subsequent
            // cycles must return descriptors instead of accumulating one per operation.
            #expect((cycleFDs.dropFirst().max() ?? 0) - (cycleFDs.dropFirst().min() ?? 0) <= 1)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let after = try ProfileUsage(), descriptorsAfter = profileOpenDescriptorCount()
        try #require(result.result.disposition == .succeeded)
        let recordID = try #require(undoID ?? result.recordID)
        if grouped {
            let journal = try OperationJournal(journalDirectory)
            guard case .groupedCopyV1(let record)? = try journal.inspectCatalogRecord(recordID),
                  record.head.state == (groupedUndo ? .undone : .completed), record.members.count == count
            else { throw FileOperationFailure.recoveryUncertain }
            if privateStage {
                let custody = PrivateTransferStorage.url(for: journalDirectory)
                try #require(record.head.privateStage?.location == .application && record.head.privateStage?.url == custody)
                try #require(record.groups.allSatisfy { $0.areaURL.deletingLastPathComponent() == custody })
                try #require(try FileManager().contentsOfDirectory(atPath: destination.path).count == (groupedUndo ? 0 : count))
            }
            if groupedUndo {
                for member in record.members {
                    guard case .undone(let declaration, _, _, _, _) = member.progress,
                          let copied = copiedIdentities[member.manifest.destination.name],
                          let name = String(data: declaration.payloadName, encoding: .utf8) else {
                        throw FileOperationFailure.recoveryUncertain
                    }
                    let area = try DirectoryAnchor(declaration.areaURL, resolve: false)
                    try #require(EntrySnapshot(parent: area.fd, name: name).sameObject(as: copied))
                    try #require(Data(contentsOf: area.url.appendingPathComponent(name)) == smallFile)
                }
            }
        } else if privateStage && !directoryCopy {
            let journal = try OperationJournal(journalDirectory)
            let observed = try journal.inspectRecord(recordID)
            let record = try #require(observed)
            let custody = PrivateTransferStorage.url(for: journalDirectory)
            try #require(record.state == "committed" && record.areas.count == count)
            try #require(record.areas.allSatisfy { $0.url.deletingLastPathComponent() == custody })
            if largeOrdinaryCopy || sparseOrdinaryCopy || keepBoth {
                try #require(record.version == 3 && record.steps.count == count && record.steps.allSatisfy { $0.after != nil })
                try #require(record.areas.allSatisfy { $0.stagingProof?.version == 2 && $0.stagingProof?.nodeCount == 1 })
            }
            let outputCount = try FileManager().contentsOfDirectory(atPath: destination.path).count
            try #require(outputCount == count + occupants.count)
        }
        var sparseFiles: [ProfileSparsePair] = []
        if batch && !largeOrdinaryMoveUndo {
            let parent = try DirectoryAnchor(destination, resolve: false)
            for (index, original) in sources.enumerated() {
                let output = destination.appendingPathComponent(original.lastPathComponent)
                if move {
                    try #require(!FileManager().fileExists(atPath: original.path))
                    try #require(EntrySnapshot(parent: parent.fd, name: output.lastPathComponent).sameObject(as: movedIdentities[index]))
                } else if largeOrdinaryCopy || largeGroupedCopy {
                    let expected = Data(repeating: UInt8(0x69 + index), count: largeFileBytes)
                    try #require(Data(contentsOf: original, options: .mappedIfSafe) == expected)
                    try #require(Data(contentsOf: output, options: .mappedIfSafe) == expected)
                } else if sparseOrdinaryCopy {
                    let sourceBefore = sparseInputs[index]
                    let sourceAfter = try observeProfileSparseFile(original)
                    let copied = try observeProfileSparseFile(output)
                    try #require(copied.digest == sourceBefore.digest && sourceAfter.digest == sourceBefore.digest)
                    try #require(copied.allocation.logicalBytes == sourceBefore.allocation.logicalBytes
                        && sourceAfter.allocation.hasHole)
                    sparseFiles.append(.init(source: sourceBefore.allocation, destination: copied.allocation))
                } else {
                    try #require(Data(contentsOf: original) == smallFile)
                }
                if !groupedUndo && !largeOrdinaryCopy && !largeGroupedCopy && !largeOrdinaryMove && !sparseOrdinaryCopy {
                    try #require(Data(contentsOf: output) == smallFile)
                }
            }
        }
        if let directoryCopySource {
            let output = destination.appendingPathComponent(source.lastPathComponent, isDirectory: true)
            let originalComparison = CopyComparison(), copiedComparison = CopyComparison()
            let original = try verifiedTree(source, cancellation: .init(), copyComparison: originalComparison)
            let copied = try verifiedTree(output, cancellation: .init(), copyComparison: copiedComparison)
            let record = try #require(try OperationJournal(journalDirectory).inspectRecord(recordID))
            let stage = try #require(record.areas.first)
            let custody = PrivateTransferStorage.url(for: journalDirectory)
            try #require(directoryCopySource.matches(original) && !original.identity.sameObject(as: copied.identity))
            try #require(originalComparison.contentDigest == copiedComparison.contentDigest
                && originalComparison.metadataDigest == copiedComparison.metadataDigest
                && originalComparison.ownershipDigest == copiedComparison.ownershipDigest)
            if largeDirectoryCopy {
                let inputFiles = originalComparison.nodes.filter { $0.value.identity.type == S_IFREG }
                try #require(inputFiles.count == count && inputFiles.allSatisfy { name, original in
                    guard let output = copiedComparison.nodes[name] else { return false }
                    return !output.identity.sameObject(as: original.identity)
                })
            }
            try #require(record.version == 3 && record.state == "committed" && record.areas.count == 1
                && stage.url.deletingLastPathComponent() == custody && stage.stagingProof?.version == 2
                && stage.stagingProof?.nodeCount == (largeDirectoryCopy ? 11 : 137)
                && record.steps.count == 1 && record.steps.first?.after?.matches(copied) == true)
            try #require(clones.count == (largeDirectoryCopy ? count : 0))
            let cold = RecoverableFileOperations(journalDirectory: journalDirectory, protecting: [state], prefersPrivateTransferStorage: true)
            try #require(await cold.undo(recordID: recordID).result.disposition == .succeeded)
            try #require(!FileManager().fileExists(atPath: output.path)
                && directoryCopySource.matches(try verifiedTree(source, cancellation: .init())))
            let retained = try verifiedTree(stage.url.appendingPathComponent("payload", isDirectory: true), cancellation: .init())
            try #require(copied.matches(retained))
        }
        if keepBoth {
            let outputs = sources.enumerated().map { index, input in
                let name = occupiedNames.contains(input.lastPathComponent) ? "item-\(index) (1).bin" : input.lastPathComponent
                return destination.appendingPathComponent(name)
            }
            try #require(result.result.items.map(\.destination) == outputs)
            for (index, output) in outputs.enumerated() {
                let expected = Data(repeating: UInt8(0x69 + index), count: largeFileBytes)
                try #require(Data(contentsOf: output, options: .mappedIfSafe) == expected)
            }
            for (before, occupant) in zip(occupantsBefore, occupants) {
                try #require(before.matches(try verifiedTree(occupant, cancellation: .init())))
            }
            let cold = RecoverableFileOperations(journalDirectory: journalDirectory, protecting: [state], prefersPrivateTransferStorage: true)
            try #require(await cold.undo(recordID: recordID).result.disposition == .succeeded)
            let after = try #require(try OperationJournal(journalDirectory).inspectRecord(recordID))
            try #require(after.state == "undone" && after.steps.count == sources.count)
            for (index, output) in outputs.enumerated() {
                let expected = Data(repeating: UInt8(0x69 + index), count: largeFileBytes)
                try #require(!FileManager().fileExists(atPath: output.path))
                try #require(Data(contentsOf: sources[index], options: .mappedIfSafe) == expected)
                try #require(after.steps[index].undone && after.steps[index].after?.matches(try verifiedTree(after.steps[index].source,
                    cancellation: .init())) == true)
            }
            for (before, occupant) in zip(occupantsBefore, occupants) {
                try #require(before.matches(try verifiedTree(occupant, cancellation: .init())))
            }
        }
        if largeOrdinaryMoveUndo {
            let record = try #require(try OperationJournal(journalDirectory).inspectRecord(recordID))
            try #require(record.version == 3 && record.state == "undone" && record.steps.count == sources.count
                && record.steps.allSatisfy(\.undone))
            for (index, input) in sources.enumerated() {
                let output = destination.appendingPathComponent(input.lastPathComponent)
                let restored = try verifiedTree(input, cancellation: .init())
                try #require(originalLargeMoves[index].matches(restored) && !FileManager().fileExists(atPath: output.path))
            }
        } else if largeOrdinaryMove {
            let record = try #require(try OperationJournal(journalDirectory).inspectRecord(recordID))
            try #require(record.version == 3 && record.state == "committed" && record.areas.isEmpty && record.steps.count == sources.count)
            for (index, input) in sources.enumerated() {
                let output = destination.appendingPathComponent(input.lastPathComponent)
                let installed = try verifiedTree(output, cancellation: .init())
                try #require(originalLargeMoves[index].matches(installed)
                    && record.steps[index].before.matches(originalLargeMoves[index])
                    && record.steps[index].after?.matches(installed) == true)
            }
            let cold = RecoverableFileOperations(journalDirectory: journalDirectory)
            try #require(await cold.undo(recordID: recordID).result.disposition == .succeeded)
            for (index, input) in sources.enumerated() {
                let output = destination.appendingPathComponent(input.lastPathComponent)
                let restored = try verifiedTree(input, cancellation: .init())
                try #require(originalLargeMoves[index].matches(restored) && !FileManager().fileExists(atPath: output.path))
            }
        }
        if let originalDirectory {
            let output = destination.appendingPathComponent(source.lastPathComponent, isDirectory: true)
            let current = try ContinuationGuard.observe(output, cancellation: .init(), budget: .init())
            let record = try #require(try OperationJournal(journalDirectory).inspectRecord(recordID))
            try #require(originalDirectory.matchesRelocated(current) && !FileManager().fileExists(atPath: source.path))
            try #require(record.state == "committed" && record.areas.isEmpty && record.steps.count == 1
                && record.steps.first?.after?.matches(current.tree) == true)
            let cold = RecoverableFileOperations(journalDirectory: journalDirectory)
            try #require(await cold.undo(recordID: recordID).result.disposition == .succeeded)
            let restored = try ContinuationGuard.observe(source, cancellation: .init(), budget: .init())
            try #require(originalDirectory.matchesRelocated(restored) && !FileManager().fileExists(atPath: output.path))
        }
        if enabled { #expect(receipt.summary.terminalObserved) }
        let completedLanes = observedInventoryLanes.withLock { $0 }
        if inventoryLanes > 0 { try #require(completedLanes == Set(0..<inventoryLanes)) }
        let moveUndoLanes = observedMoveUndoLanes.withLock { $0 }
        if largeOrdinaryMoveUndo, ProcessInfo.processInfo.activeProcessorCount >= 4 { try #require(moveUndoLanes == [0, 1]) }
        let moveSourceLanes = observedMoveSourceLanes.withLock { $0 }
        if largeOrdinaryMove, ProcessInfo.processInfo.activeProcessorCount >= 4 { try #require(moveSourceLanes == [0, 1]) }
        let report = ProfileReceipt(workload: workload, profiling: enabled, regularFileCount: count, topLevelInputCount: sources.count,
            logicalSourceBytes: bytes, maximumFixtureDepth: depth, operationSeconds: elapsed, before: before, after: after,
            openDescriptorsBefore: descriptorsBefore, openDescriptorsAfter: descriptorsAfter, descriptorLimit: getdtablesize(),
            completedCopyUndoCycles: cycleFDs.count, openDescriptorsAfterEachCycle: cycleFDs, residentBytesAfterEachCycle: cycleRSS,
            progress: enabled ? receipt.summary : nil, journalMetrics: journalMetrics?.snapshot,
            sparseFiles: sparseOrdinaryCopy ? sparseFiles : nil, sparseRequests: sparseExperiment ? sparseRequests.observed : nil,
            keepBothOccupants: keepBoth ? occupants.count : nil,
            privatelyClonedFiles: directoryCopy ? clones.count : nil,
            groupedInventoryLanes: groupedUndo ? completedLanes.count : nil,
            moveUndoVerificationLanes: largeOrdinaryMoveUndo ? moveUndoLanes.count : nil,
            moveSourceVerificationLanes: largeOrdinaryMove ? moveSourceLanes.count : nil, disposition: result.result.disposition.rawValue)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        print("INTEGRITY_PROFILE_JSON " + String(decoding: try encoder.encode(report), as: UTF8.self))
    }
}

private enum SparseCopyControl: String, Sendable {
    case sparse, dense, stopBeforeNativeCopy
}

@Test(arguments: [SparseCopyControl.sparse, .dense, .stopBeforeNativeCopy])
private func ordinaryPrivateSparseCopyExperiment(control: SparseCopyControl) async throws {
    let base = try FileOperationTestFixtures.base()
    let root = base.appendingPathComponent("sparse-copy-" + UUID().uuidString, isDirectory: true)
    try FileManager().createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager().removeItem(at: root) }
    let source = root.appendingPathComponent("item.bin")
    let destination = root.appendingPathComponent("destination", isDirectory: true)
    let state = root.appendingPathComponent("state", isDirectory: true)
    try FileManager().createDirectory(at: destination, withIntermediateDirectories: false)
    try FileManager().createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    guard try PersistentVolumeBinding.qualified(in: DirectoryAnchor(destination, resolve: false)) != nil else { return }
    let journal = state.appendingPathComponent("journal")
    let length = 32 << 20
    let metadata: [UInt8] = [0xff, 0x00, 0x73, 0x11]
    let xattrs = ["com.traverse.profile.generated", "com.apple.ResourceFork"]
    if control == .dense {
        try Data(repeating: 0x18, count: length).write(to: source, options: .withoutOverwriting)
    } else {
        try createProfileSparseFile(source, length: length, byte: 0x56)
    }
    if control == .sparse {
        try #require(chmod(source.path, 0o640) == 0)
        for attribute in xattrs {
            try #require(metadata.withUnsafeBytes { setxattr(source.path, attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) } == 0)
        }
    }
    let baseline = try observeProfileSparseFile(source)
    try #require(baseline.allocation.hasHole == (control != .dense))
    let requests = ProfileSparseRequests()
    var hooks = RecoveryHooks()
    hooks.sparseDataExperiment = { requested, cancellation in
        requests.record(requested)
        if control == .stopBeforeNativeCopy { cancellation.cancel() }
    }
    let engine = RecoverableFileOperations(journalDirectory: journal, hooks: hooks, protecting: [state],
        prefersPrivateTransferStorage: true, prefersSparsePrivateCopies: true)
    let plan = try await engine.prepareTransfer(sources: [source], destinationDirectory: destination, move: false)
    try #require(plan.groupedCopy == nil)
    let copied = await engine.perform(plan)
    try #require(requests.observed == [control != .dense])
    let recordID = try #require(copied.recordID)
    let record = try #require(try OperationJournal(journal).inspectRecord(recordID))
    let output = destination.appendingPathComponent(source.lastPathComponent)
    let sourceAfter = try observeProfileSparseFile(source)
    #expect(sourceAfter.digest == baseline.digest)
    #expect(sourceAfter.allocation.logicalBytes == baseline.allocation.logicalBytes)
    if control == .stopBeforeNativeCopy {
        #expect(copied.result.cancellationRequested && copied.result.disposition != .succeeded)
        #expect(record.steps.isEmpty)
        #expect(try FileManager().contentsOfDirectory(atPath: destination.path).isEmpty)
        return
    }
    try #require(copied.result.disposition == .succeeded)
    #expect(record.version == 3 && record.state == "committed" && record.steps.first?.after != nil)
    #expect(record.areas.first?.stagingProof?.version == 2)
    let after = try observeProfileSparseFile(output)
    #expect(after.digest == baseline.digest && after.allocation.logicalBytes == baseline.allocation.logicalBytes)
    if control == .sparse {
        #expect(after.allocation.hasHole)
        #expect(after.allocation.allocatedBlocks512 < after.allocation.logicalBytes / 512 / 8)
        let parent = try DirectoryAnchor(destination, resolve: false)
        let copied = try EntrySnapshot(parent: parent.fd, name: source.lastPathComponent)
        #expect(copied.mode & 0o777 == 0o640)
        for attribute in xattrs {
            var readback = [UInt8](repeating: 0, count: metadata.count)
            let received = readback.withUnsafeMutableBytes {
                getxattr(output.path, attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            }
            #expect(received == metadata.count && readback == metadata)
        }
    }
    let cold = RecoverableFileOperations(journalDirectory: journal, protecting: [state], prefersPrivateTransferStorage: true)
    #expect(await cold.undo(recordID: record.id).result.disposition == .succeeded)
    #expect(try FileManager().contentsOfDirectory(atPath: destination.path).isEmpty)
    #expect(try observeProfileSparseFile(source).digest == baseline.digest)
}
