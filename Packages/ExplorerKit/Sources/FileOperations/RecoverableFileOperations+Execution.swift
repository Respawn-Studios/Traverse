import Darwin
import Dispatch
import ExplorerCore
import Foundation
import Synchronization


extension RecoverableFileOperations {
    internal func worker<T: Sendable>(progress: OperationProgressReporter? = nil,
                                      activation: UUID? = nil, ignoringCancellation: Bool = false,
                                      archiveAction: ArchiveFixtureAction? = nil,
                                      preventingMaterialization: Bool = false,
                                      _ action: @escaping @Sendable (OperationCancellation) throws -> T) async throws -> T {
        if archiveFixtureRoot != nil || archiveFixturePhase != nil || archiveFixtureOperations != .authored
            || archiveFixtureBaselineBytes != 0 {
            guard let archiveFixtureRoot, let archiveFixturePhase, let archiveAction,
                  archiveFixtureRoot.isFileURL else {
                throw FileOperationFailure.unsupported
            }
            guard archiveFixtureOperations == .publicTARExtraction
                    ? archiveFixtureBaselineBytes > 0 && archiveFixtureBaselineBytes <= 3 << 20
                    : archiveFixtureBaselineBytes == 0 else {
                throw FileOperationFailure.unsupported
            }
            let admitted: Bool
            switch archiveFixtureOperations {
            case .authored:
                admitted = archiveAction == .read
                    || archiveAction == .forward && archiveFixturePhase == .warmForward
                    || archiveAction == .inverse && archiveFixturePhase == .coldInverse
            case .publicTARExtraction:
                admitted = archiveAction == .read
                    || archiveAction == .tarRead && archiveFixturePhase == .warmForward
                    || archiveAction == .tarForward && archiveFixturePhase == .warmForward
                    || archiveAction == .inverse && archiveFixturePhase == .coldInverse
            }
            guard admitted else { throw FileOperationFailure.unsupported }
        }
        let admitted = admissionLock.withLock { () -> Bool in
            guard activation == previewReservation else { return false }
            if activation != nil, submissions != 0 { return false }
            guard submissions < OperationLimits.maximumSubmissions else { return false }
            if archiveFixtureRoot != nil && archiveFixtureOperations == .publicTARExtraction {
                switch archiveAction {
                case .some(.tarForward):
                    guard tarFixtureForwardAttempts < 6 else { return false }
                    tarFixtureForwardAttempts += 1
                case .some(.inverse):
                    guard tarFixtureInverseAttempts < 6 else { return false }
                    tarFixtureInverseAttempts += 1
                default: break
                }
            }
            submissions += 1; return true
        }
        guard admitted else { throw FileOperationFailure.unavailable }
        let cancellation = OperationCancellation(progress: progress)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.addOperation {
                    let result: Result<T, Error>
                    do {
                        try cancellation.check()
                        let activity = try self.activity?()
                        defer { withExtendedLifetime(activity) {} }
                        result = .success(try FileOperationDiagnostics.withScope(progress) {
                            try autoreleasepool(invoking: {
                                let value = try preventingMaterialization
                                    ? withoutMaterialization { try action(cancellation) }
                                    : action(cancellation)
                                if let outcome = value as? RecoverableOperationResult, let recordID = outcome.recordID {
                                    progress?.observeHistoryRecord(recordID)
                                }
                                return value
                            })
                        })
                    }
                    catch { result = .failure(error) }
                    // Admission ends after synchronous work and temporary objects
                    // drain, before an awaiting activation can inspect quiescence.
                    self.admissionLock.withLock { self.submissions -= 1 }
                    continuation.resume(with: result)
                }
            }
        } onCancel: { if !ignoringCancellation { cancellation.cancel() } }
    }

    func prepare(sources: [URL], destination: URL, move: Bool, observing selection: FileOperationSelection?, metadataPolicy: TransferMetadataPolicy,
                         copyExecution: CopyExecutionRequest = .standard, requireVacantDestination: Bool = false,
                         cloudAccess: OrdinaryCloudAccess,
                         cancellation: OperationCancellation) throws -> TransferPlan {
        guard !sources.isEmpty, sources.count <= OperationJournal.maximumInputs else { throw FileOperationFailure.invalidRequest }
        try cloudAccess.requirePath(destination)
        try sources.forEach { try cloudAccess.requirePath($0.deletingLastPathComponent()) }
        #if DEBUG
        try validateGeneratedResponsivenessCapability(sources: sources, destination: destination,
            move: move, metadataPolicy: metadataPolicy, cancellation: cancellation)
        #endif
        try validateCopyExecutionSession(locations: sources + [destination], directories: [destination])
        cancellation.progress?.begin(.planning, destination: destination, count: sources.count, items: sources.count)
        let protection = try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations)
        let target = try DirectoryAnchor(destination)
        try cloudAccess.requireDirectory(target)
        try protection.requireDirectory(target)
        hooks.afterTransferDestinationObservation?()
        if !move { try CopyDestinationFilesystem.requireVerifiedStagingDestination(in: target, forceFATRefusal: hooks.forceFATCopyDestinationRefusal) }
        var conflicts: [TransferConflict] = []
        var count = 0
        func entry(_ source: URL, in destinationParent: DirectoryAnchor, depth: Int) throws -> TransferEntry {
            try cancellation.check(); count += 1
            guard depth < OperationLimits.maximumDepth, count <= OperationLimits.maximumNodes else { throw FileOperationFailure.unsupported }
            try validateName(source.lastPathComponent)
            let parent = try DirectoryAnchor(source.deletingLastPathComponent())
            let source = parent.url.appendingPathComponent(source.lastPathComponent)
            let sourceSnapshot = try EntrySnapshot(parent: parent.fd, name: source.lastPathComponent)
            try cloudAccess.requireItem(in: parent, name: source.lastPathComponent, matching: sourceSnapshot)
            try protection.requireEntry(parent: parent, name: source.lastPathComponent, snapshot: sourceSnapshot)
            guard [S_IFREG, S_IFDIR, S_IFLNK].contains(sourceSnapshot.type), sourceSnapshot.device == parent.identity.device else { throw FileOperationFailure.unsupported }
            let destination = destinationParent.url.appendingPathComponent(source.lastPathComponent)
            if CopyDestinationFilesystem.requiresStaging(move: move, sourceDevice: sourceSnapshot.device,
                destinationDevice: destinationParent.identity.device,
                forceCrossVolumeForTest: hooks.forceCrossVolumeMoveFATRefusal?() == true) {
                try CopyDestinationFilesystem.requireVerifiedStagingDestination(in: destinationParent,
                    forceFATRefusal: hooks.forceFATCopyDestinationRefusal)
            }
            guard (!move || source != destination), !destination.path.hasPrefix(source.path + "/") else { throw FileOperationFailure.invalidRequest }
            let destinationSnapshot: EntrySnapshot?
            do { destinationSnapshot = try EntrySnapshot(parent: destinationParent.fd, name: destination.lastPathComponent) }
            catch FileOperationFailure.notFound { destinationSnapshot = nil }
            // With no occupied name, the ordinary plan retains an absent-name
            // expectation through validation and exclusive publication.
            if requireVacantDestination, destinationSnapshot != nil { throw FileOperationFailure.conflict }
            let id = UUID()
            var children: [TransferEntry]?
            let protectedDestination = try protection.protects(parent: destinationParent,
                name: destination.lastPathComponent, snapshot: destinationSnapshot)
            if let existing = destinationSnapshot {
                try cloudAccess.requireItem(in: destinationParent, name: destination.lastPathComponent, matching: existing)
                let kind = try TransferConflictKind.observe(source: source, destination: destination,
                    sourceIdentity: sourceSnapshot, destinationIdentity: existing)
                let canMerge = !protectedDestination && source != destination && kind == .folders
                var conflict = TransferConflict(id: id, source: source, destination: destination, canMerge: canMerge)
                conflict.kind = kind
                conflict.sourceModifiedAt = Date(timeIntervalSince1970: TimeInterval(sourceSnapshot.modifiedSeconds) + TimeInterval(sourceSnapshot.modifiedNanos) / 1_000_000_000.0)
                conflict.destinationModifiedAt = Date(timeIntervalSince1970: TimeInterval(existing.modifiedSeconds) + TimeInterval(existing.modifiedNanos) / 1_000_000_000.0)
                conflict.sourceSize = Int64(sourceSnapshot.size)
                conflict.destinationSize = Int64(existing.size)
                conflict.destinationHistoryProtected = protectedDestination
                conflicts.append(conflict)
                if canMerge {
                    let mergedDestination = try DirectoryAnchor(destination, resolve: false)
                    guard mergedDestination.identity.sameObject(as: existing) else { throw FileOperationFailure.destinationChanged }
                    let anchor = try DirectoryAnchor(source, resolve: false)
                    let fd = openat(anchor.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard fd >= 0 else { throw posixFailure() }
                    defer { close(fd) }
                    children = try childNames(in: fd, cancellation: cancellation, limit: OperationLimits.maximumNodes - count).map {
                        try entry(source.appendingPathComponent($0), in: mergedDestination, depth: depth + 1)
                    }
                    try mergedDestination.validate()
                }
            } else if protectedDestination { throw FileOperationFailure.operationHistoryProtected }
            return TransferEntry(id: id, source: source, destination: destination, sourceIdentity: sourceSnapshot,
                                 sourceParent: parent.identity, destinationIdentity: destinationSnapshot,
                                 destinationParent: destinationParent.identity, children: children)
        }
        let caseSensitive = fpathconf(target.fd, _PC_CASE_SENSITIVE) == 1
        let caseFoldingLocale = Locale(identifier: "en_US_POSIX")
        var names = Set<String>()
        let entries = try sources.map { source in
            let name = source.lastPathComponent
            let folded = caseSensitive ? name : name.folding(options: .caseInsensitive, locale: caseFoldingLocale)
            guard names.insert(folded).inserted else { throw FileOperationFailure.invalidRequest }
            let value = try entry(source, in: target, depth: 0)
            cancellation.progress?.advance(items: 1)
            return value
        }
        let entriesByPath = Dictionary(entries.map { ($0.source.path, $0) }, uniquingKeysWith: { first, _ in first })
        var identitiesByType: [mode_t: Set<ListedEntryIdentity>] = [:]
        for entry in entries {
            try cancellation.check()
            let identity = entry.sourceIdentity
            guard identitiesByType[identity.type, default: []].insert(identity.listedIdentity).inserted else {
                throw FileOperationFailure.invalidRequest
            }
            var path = entry.source.path[...]
            while let slash = path.lastIndex(of: "/"), slash != path.startIndex {
                path = path[..<slash]
                guard entriesByPath[String(path)] == nil else { throw FileOperationFailure.invalidRequest }
            }
        }
        if let selection {
            let parentsByPath = Dictionary(entries.map { ($0.source.deletingLastPathComponent().path, $0.sourceParent) },
                                           uniquingKeysWith: { first, _ in first })
            let targetPath = target.url.path
            for (url, identity) in zip(selection.urls, selection.identities) {
                try cancellation.check()
                let path = url.path
                if let entry = entriesByPath[path] {
                    guard identity == entry.sourceIdentity else { throw FileOperationFailure.sourceChanged }
                } else if path == targetPath {
                    guard identity.sameObject(as: target.identity) else { throw FileOperationFailure.destinationChanged }
                } else if let parent = parentsByPath[path] {
                    guard identity.sameObject(as: parent) else { throw FileOperationFailure.sourceChanged }
                } else { throw FileOperationFailure.invalidRequest }
            }
        }
        try validateCopyExecutionSession(locations: entries.flatMap { [$0.source, $0.destination] })
        try target.validate()
        let reporter = cancellation.progress ?? OperationProgressReporter(callback: nil)
        var plan = TransferPlan(jobID: reporter.jobID, progressReporter: reporter, conflicts: conflicts, sources: entries.map(\.source),
            destinationDirectory: target.url, isMove: move, metadataPolicy: metadataPolicy, entries: entries, cloudAccess: cloudAccess)
        if move { plan.moveReservation = MoveRecordReservation(owner: continuationSession) }
        let production = productionCopySession
        let canGroupPrivately = automaticallyGroupsPrivateCopies && production == nil
            && hooks.groupedCopy.qualification == nil && metadataPolicy == .strict
        let attemptsGrouped: Bool
        switch copyExecutionAuthorization {
        case .closed: attemptsGrouped = canGroupPrivately || (production != nil && copyExecution == .previewIfAvailable)
        case .legacyQualification: attemptsGrouped = true
        case .generatedFixture: attemptsGrouped = copyExecution == .previewIfAvailable
        }
        plan.executionDecision = .standard(copyExecution == .standard ? .previewOff : .qualificationPending)
        var qualification = hooks.groupedCopy.qualification
        if attemptsGrouped, production != nil || canGroupPrivately {
            if move { plan.executionDecision = .standard(.move); return plan }
            if !conflicts.isEmpty { plan.executionDecision = .standard(.destinationConflict); return plan }
            if entries.contains(where: { $0.sourceIdentity.type != S_IFREG || $0.children != nil }) {
                plan.executionDecision = .standard(.unsupportedInput); return plan
            }
            var total: Int64 = 0
            let minimumCount = canGroupPrivately ? 4 : 16
            let inBounds = (minimumCount...1024).contains(entries.count) && entries.allSatisfy {
                guard $0.sourceIdentity.size >= 0, $0.sourceIdentity.size <= 67_108_864 else { return false }
                let (sum, overflow) = total.addingReportingOverflow($0.sourceIdentity.size)
                total = sum; return !overflow && sum <= 134_217_728
            }
            if !inBounds { plan.executionDecision = .standard(.outsidePreviewLimits); return plan }
            if let production {
                do { _ = try production.checkedHistory(); qualification = GroupedCopyQualification(production: production) }
                catch { plan.executionDecision = .standard(.historyUnavailable); return plan }
            } else {
                guard entries.allSatisfy({ $0.sourceParent.device == target.device && $0.sourceIdentity.device == target.device }) else {
                    plan.executionDecision = .standard(.unqualifiedLocation); return plan
                }
                let custody = try? ApplicationGroupedCopyStorage(journal: directory, destination: target,
                    protecting: protectedLocations, cancellation: cancellation)
                try cancellation.check()
                guard let custody else {
                    plan.executionDecision = .standard(.historyUnavailable); return plan
                }
                qualification = GroupedCopyQualification(application: custody)
            }
        }
        if attemptsGrouped, let qualification {
            plan.groupedCopy = try GroupedCopyAdmission.prepare(entries: entries, move: move, conflicts: conflicts,
                policy: metadataPolicy, qualification: qualification, journal: directory,
                cloudAccess: cloudAccess, cancellation: OperationCancellation(parent: cancellation))
            if plan.groupedCopy != nil { plan.executionDecision = .groupedCopy(maximumMembersPerGroup: qualification.groupSize) }
            else if move { plan.executionDecision = .standard(.move) }
            else if !conflicts.isEmpty { plan.executionDecision = .standard(.destinationConflict) }
            else if entries.contains(where: { $0.sourceIdentity.type != S_IFREG || $0.children != nil }) { plan.executionDecision = .standard(.unsupportedInput) }
            else { plan.executionDecision = .standard(.unqualifiedLocation) }
        }
        return plan
    }

    func execute(_ plan: TransferPlan, resolutions: [UUID: TransferConflictResolution], cancellation: OperationCancellation) -> RecoverableOperationResult {
        if plan.isMove {
            do {
                guard let reservation = plan.moveReservation else { throw FileOperationFailure.invalidRequest }
                try reservation.claim(owner: continuationSession)
            } catch { return failure(error, sources: plan.sources, transferIsSettled: true) }
        }
        let cloud = plan.cloudAccess
        if let admission = plan.groupedCopy {
            return executeGroupedCopy(plan, admission: admission, resolutions: resolutions, cancellation: cancellation)
        }
        // A plain copy or same-volume rename into a vacant name cannot change
        // another selected file outside the receiving directory.
        let independentGroup = plan.continuation == nil && plan.conflicts.isEmpty && resolutions.isEmpty && plan.entries.count > 1
        let independentFiles = independentGroup && plan.entries.allSatisfy {
            $0.sourceIdentity.type == S_IFREG && $0.children == nil && $0.destinationIdentity == nil
                && !$0.sourceParent.sameObject(as: $0.destinationParent)
                && (!plan.isMove || $0.sourceIdentity.device == $0.destinationParent.device)
        }
        // Moving one sibling into a distinct, vacant directory cannot change
        // another sibling's tree. Do not extend this to merges or cross-volume copies.
        let independentSiblingMoves = independentGroup && plan.isMove && plan.metadataPolicy == .strict
            && plan.entries.first.map { first in
                plan.entries.allSatisfy { entry in
                    (entry.sourceIdentity.isDirectory || entry.sourceIdentity.type == S_IFREG)
                        && entry.children == nil && entry.destinationIdentity == nil
                        && entry.sourceParent.sameObject(as: first.sourceParent)
                        && entry.destinationParent.sameObject(as: first.destinationParent)
                        && !entry.sourceParent.sameObject(as: entry.destinationParent)
                        && entry.sourceIdentity.device == entry.destinationParent.device
                }
            } == true
        let smallIndependentFiles = independentFiles && plan.metadataPolicy == .strict
            && plan.entries.count <= 1_024 && plan.entries.allSatisfy { (0...8_388_608).contains($0.sourceIdentity.size) }
        let regularKeepBothInputs = plan.entries.count == 1 && plan.entries[0].sourceIdentity.type == S_IFREG
            || (2...16).contains(plan.entries.count) && plan.entries.allSatisfy {
                $0.sourceIdentity.type == S_IFREG && $0.children == nil
                    && ($0.destinationIdentity == nil || $0.destinationIdentity?.type == S_IFREG)
                    && $0.sourceIdentity.device == $0.destinationParent.device
            }
        let keepsBoth = regularKeepBothInputs && !plan.conflicts.isEmpty
            && resolutions.count == plan.conflicts.count && plan.conflicts.allSatisfy { resolutions[$0.id] == .keepBoth }
        // Each conflict stays in place. Flatten reserves a separate vacant
        // name for every member before using the private staging checks.
        let vacantStrictCopy = !plan.isMove && plan.continuation == nil && plan.metadataPolicy == .strict
            && ((plan.conflicts.isEmpty && resolutions.isEmpty) || keepsBoth)
        let coalescesMoveOutcomes = smallIndependentFiles && plan.isMove
        let coalescesCopyOutcomes = smallIndependentFiles && !plan.isMove && prefersPrivateTransferStorage
            && plan.entries.allSatisfy { $0.sourceIdentity.device == $0.destinationParent.device }
        var current: JournalRecord?
        var journal: OperationJournal?
        var failedCatalogCheck = false
        var attemptedRecordSave = false
        var outcomes: [FileOperationOutcome] = []
        var referenceReceipts: [MoveReferenceReceipt] = []
        var referenceReceiptBytes = 0
        let referenceMembers = Dictionary(grouping: plan.referenceMembers, by: \.unitID)
        var entries: [TransferEntry] = []
        var mergedContainers: [TransferEntry] = []
        var skippedEntries: [TransferEntry] = []
        var continuationUnits: [UUID: ContinuationUnit] = [:]
        var roots: [UUID: (id: UUID, source: URL)] = [:]
        var resolved = false
        var activeContainer: TransferEntry?
        var refusedRoots = Set<UUID>()
        var refusedDuringPreflight = false
        var pendingCopyOutcome: (record: JournalEditSession, step: Int, result: Int, entry: TransferEntry)?
        let inheritedContainers = plan.continuation?.containers ?? []
        let inheritedUnits = Dictionary(uniqueKeysWithValues: (plan.continuation?.units ?? []).map { ($0.entry.source.path, $0) })
        func inheritedUnit(for source: URL) -> ContinuationUnit? {
            guard !inheritedUnits.isEmpty else { return nil }
            var path = source
            for _ in 0...OperationLimits.maximumDepth {
                if let unit = inheritedUnits[path.path] { return unit }
                let parent = path.deletingLastPathComponent()
                if parent == path { break }
                path = parent
            }
            return nil
        }
        if let inherited = plan.continuation {
            roots = inherited.roots.mapValues { (id: $0.id, source: $0.source) }
        }
        func outcome(_ entry: TransferEntry, _ status: FileOperationStatus,
                     role: FileOperationOutcomeRole = .transfer, recovery: [URL] = []) -> FileOperationOutcome {
            let root = roots[entry.id] ?? (id: entry.id, source: entry.source)
            return FileOperationOutcome(source: entry.source, destination: entry.destination, status: status,
                recoveryURLs: recovery, role: role, itemID: entry.id, rootID: root.id, rootSource: root.source)
        }
        func reportUnconfirmedCopyOutcome() {
            guard let pendingCopyOutcome, pendingCopyOutcome.record.changed[0].contains(pendingCopyOutcome.step) else { return }
            let step = pendingCopyOutcome.record.steps[pendingCopyOutcome.step]
            outcomes[pendingCopyOutcome.result] = outcome(pendingCopyOutcome.entry, .failed(.recoveryUncertain),
                recovery: [step.source, step.destination])
        }
        func appendRemaining() {
            let reported = Set(outcomes.compactMap(\.itemID))
            outcomes += entries.filter { !reported.contains($0.id) }.map { outcome($0, .notStarted) }
            outcomes += (mergedContainers + inheritedContainers).filter { !reported.contains($0.id) }.map {
                outcome($0, .notStarted, role: .mergeContainer)
            }
        }
        func reportedOutcomes() -> [FileOperationOutcome] {
            guard refusedDuringPreflight else { return outcomes }
            let positions = Dictionary(uniqueKeysWithValues: plan.entries.enumerated().map { ($0.element.id, $0.offset) })
            return outcomes.sorted { first, second in
                let firstIndex = first.itemID.flatMap { positions[$0] } ?? Int.max
                let secondIndex = second.itemID.flatMap { positions[$0] } ?? Int.max
                return firstIndex < secondIndex
            }
        }
        func checkingCatalog<T>(_ action: () throws -> T) rethrows -> T {
            do { return try action() }
            catch {
                failedCatalogCheck = true
                throw error
            }
        }
        func commit(_ record: JournalEditSession, in store: OperationJournal, stoppedBeforePublication: Bool = false) throws {
            record.setState("committed")
            let stage = if stoppedBeforePublication { JournalRecord.transferStoppedStage }
                else { refusedRoots.isEmpty ? nil : JournalRecord.transferRefusedStage }
            record.setFailureStage(stage)
            try store.save(record)
            current = record.snapshot
        }
        func completed(_ record: JournalRecord?, stoppedAt: UUID? = nil) -> RecoverableOperationResult {
            let eligible = Set(outcomes.filter { item in
                item.role == .transfer && (item.status == .skipped || item.status == .notStarted
                    || stoppedAt != nil && item.itemID == stoppedAt && item.status == .cancelled)
            }.compactMap(\.itemID))
            let units = (entries + skippedEntries).filter { eligible.contains($0.id) }.compactMap { continuationUnits[$0.id] }
            var dependencies = plan.continuation?.records ?? []
            if let record { dependencies.append(ContinuationRecord(id: record.id, revision: record.revision)) }
            let pendingContainers = Set(outcomes.filter { $0.role == .mergeContainer && $0.status != .succeeded }.compactMap(\.itemID))
            let retained = (mergedContainers + inheritedContainers).filter {
                pendingContainers.contains($0.id) && !refusedRoots.contains(roots[$0.id]?.id ?? $0.id)
            }
            let token = units.isEmpty || dependencies.count > OperationJournal.maximumInputs ? nil : TransferContinuation(id: UUID(), previousJobID: plan.jobID,
                previousRecordID: record?.id, remainingSources: units.map { $0.entry.source },
                destinationDirectory: plan.destinationDirectory, isMove: plan.isMove, metadataPolicy: plan.metadataPolicy,
                session: continuationSession, units: units, records: dependencies, containers: retained,
                roots: roots.mapValues { ContinuationRoot(id: $0.id, source: $0.source) }, use: ContinuationUse(),
                groupedRecords: plan.continuation?.groupedRecords ?? [], cloudAccess: cloud)
            return RecoverableOperationResult(result: FileOperationResult(items: reportedOutcomes(),
                cancellationRequested: cancellation.isCancelled || stoppedAt != nil), recordID: record?.id, continuation: token,
                referenceReceipts: referenceReceipts, transferIsSettled: true)
        }
        do {
            let protection: HistoryProtection
            do {
                protection = try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations)
            } catch {
                // A Stop during the initial read of protected paths precedes writable history.
                if !(error is CancellationError) { failedCatalogCheck = true }
                throw error
            }
            func requireUnprotected(_ url: URL) throws {
                do { try protection.requireEntry(url) }
                catch {
                    switch error as? FileOperationFailure {
                    case .operationHistoryProtected, .protectedLocation: break
                    default: failedCatalogCheck = true
                    }
                    throw error
                }
            }
            for entry in plan.entries { try requireUnprotected(entry.source) }
            let known = Set(plan.conflicts.map(\.id))
            guard resolutions.keys.allSatisfy(known.contains) else { throw FileOperationFailure.invalidRequest }
            let destinationAnchor = try DirectoryAnchor(plan.destinationDirectory, resolve: false)
            if plan.continuation == nil, let expected = plan.entries.first?.destinationParent,
               !destinationAnchor.identity.sameObject(as: expected) {
                throw FileOperationFailure.destinationChanged
            }
            if !plan.isMove { try CopyDestinationFilesystem.requireVerifiedStagingDestination(in: destinationAnchor, forceFATRefusal: hooks.forceFATCopyDestinationRefusal) }
            let caseSensitive = fpathconf(destinationAnchor.fd, _PC_CASE_SENSITIVE) == 1
            var reservedDestinations = Set<String>()
            var keptBoth = Set<UUID>()
            func reserve(_ entry: TransferEntry) {
                reservedDestinations.insert(DuplicateDestination.key(entry.destination, caseSensitive: caseSensitive))
                entry.children?.forEach(reserve)
            }
            plan.entries.forEach(reserve)
            var resolvedOutcomes: [FileOperationOutcome] = []
            func flatten(_ entry: TransferEntry, root: TransferEntry) throws -> [TransferEntry] {
                roots[entry.id] = plan.continuation?.roots[root.id].map { (id: $0.id, source: $0.source) } ?? (id: root.id, source: root.source)
                guard entry.destinationIdentity != nil else { try requireUnprotected(entry.destination); return [entry] }
                guard let resolution = resolutions[entry.id] else { throw FileOperationFailure.conflict }
                switch resolution {
                case .skip:
                    skippedEntries.append(entry)
                    resolvedOutcomes.append(outcome(entry, .skipped))
                    return []
                case .replace:
                    try requireUnprotected(entry.destination)
                    guard entry.source != entry.destination else { throw FileOperationFailure.invalidRequest }
                    return [entry]
                case .keepBoth:
                    try validate(entry, cloudAccess: cloud)
                    let redirected = try DuplicateDestination.choose(entry, reserved: &reservedDestinations,
                        caseSensitive: caseSensitive, cancellation: cancellation)
                    try requireUnprotected(redirected.destination)
                    keptBoth.insert(entry.id)
                    return [redirected]
                case .merge:
                    try requireUnprotected(entry.destination)
                    guard let children = entry.children else { throw FileOperationFailure.unsupported }
                    try validate(entry, cloudAccess: cloud)
                    let flattened = try children.flatMap { try flatten($0, root: root) }
                    if plan.isMove { mergedContainers.append(entry) }
                    else if children.isEmpty {
                        resolvedOutcomes.append(outcome(entry, .succeeded))
                    }
                    return flattened
                }
            }
            entries = try plan.entries.flatMap { try flatten($0, root: $0) }
            outcomes = resolvedOutcomes
            resolved = true
            // Reopen every resolved destination parent before journal creation.
            // A cross-volume Move uses the same staged descriptor copy as Copy;
            // an ordinary same-volume rename does not need this FAT gate.
            for entry in entries {
                let parent = try openTransferDestinationParent(entry)
                try cloud.requireDirectory(parent)
                if CopyDestinationFilesystem.requiresStaging(move: plan.isMove,
                    sourceDevice: entry.sourceIdentity.device, destinationDevice: parent.identity.device,
                    forceCrossVolumeForTest: hooks.forceCrossVolumeMoveFATRefusal?() == true) {
                    try CopyDestinationFilesystem.requireVerifiedStagingDestination(in: parent,
                        forceFATRefusal: hooks.forceFATCopyDestinationRefusal)
                }
            }
            func openTransferJournal() throws {
                guard journal == nil, !entries.isEmpty || !mergedContainers.isEmpty
                    || !(plan.continuation?.records.isEmpty ?? true) else { return }
                try checkingCatalog {
                    let store = try OperationJournal(directory, hooks: hooks.journalHooks, cancellation: cancellation,
                        groupedCatalogOnCreation: automaticallyGroupsPrivateCopies && plan.continuation == nil)
                    try store.validateWritableCatalog()
                    try protection.historyOpened(store.anchor)
                    journal = store
                }
            }
            if let token = plan.continuation {
                try openTransferJournal()
                try validateContinuation(token, journal: journal, cancellation: cancellation, cloudAccess: cloud)
            }
            let originalPrivateStage = plan.continuation?.groupedRecords.compactMap(\.privateStage).first
            let originalApplicationStage = originalPrivateStage.flatMap { $0.location == .application ? $0 : nil }
            let originalExternalStage = originalPrivateStage.flatMap { $0.location == nil ? $0 : nil }
            let externalStorage: PrivateTransferStorage?
            if prefersPrivateTransferStorage, !plan.isMove, plan.continuation == nil || originalExternalStage != nil, plan.conflicts.isEmpty,
               !entries.isEmpty, entries.allSatisfy({ entry in
                   (entry.sourceIdentity.type == S_IFREG || entries.count == 1 && entry.sourceIdentity.isDirectory)
                       && entry.destinationIdentity == nil && entry.destinationParent.sameObject(as: destinationAnchor.identity)
               }),
               let state = try? DirectoryAnchor(directory.deletingLastPathComponent(), resolve: false),
               state.device != destinationAnchor.device {
                try openTransferJournal()
                guard let journal else { throw FileOperationFailure.invalidRequest }
                externalStorage = try ExternalCopyStorage.prepare(for: destinationAnchor, journal: journal, cloud: cloud)
            } else { externalStorage = nil }
            // Continuing a privately staged group needs the original mount's
            // registered root. It cannot fall back to a recovery area beside the files.
            if let originalExternalStage {
                guard let externalStorage,
                      OperationJournal.sameURLRepresentation(externalStorage.root.url, originalExternalStage.url),
                      externalStorage.root.identity.sameObject(as: originalExternalStage.identity)
                else { throw FileOperationFailure.copyStorageUnavailable }
            }
            cancellation.progress?.begin(.planning, count: entries.count)
            let budget = TraversalBudget()
            var originals: [UUID: VerifiedTree] = [:]
            var preflightComparisons: [UUID: CopyComparison] = [:]
            var sizes: [UUID: (Int64, Int)] = [:]
            var steps = mergedContainers.count
            var areas = mergedContainers.count
            let transferIDs = Set(entries.map(\.id))
            // Independent sibling renames share no files. Join their checked
            // reads before opening writable history or entering the serial writer.
            let parallelMoveSources: [UUID: Result<ContinuationGuard, any Error>]
            if independentSiblingMoves, independentFiles, (4...16).contains(entries.count),
               entries.allSatisfy({ Self.parallelMoveProofSizes.contains($0.sourceIdentity.size) }),
               ProcessInfo.processInfo.activeProcessorCount >= 4,
               (try? PersistentVolumeBinding.qualified(in: destinationAnchor)) != nil {
                parallelMoveSources = try verifyIndependentMoveSources(entries, cloudAccess: cloud, cancellation: cancellation)
            } else { parallelMoveSources = [:] }
            for entry in entries + skippedEntries {
                try cancellation.check()
                let oldBytes = budget.bytes, oldNodes = budget.nodes
                let sourceGuard: ContinuationGuard
                let comparison: CopyComparison? = vacantStrictCopy && prefersPrivateTransferStorage && externalStorage == nil
                    && entry.destinationIdentity == nil && entry.sourceIdentity.type == S_IFREG
                    && entry.sourceIdentity.device == entry.destinationParent.device ? .init() : nil
                do {
                    if let checked = parallelMoveSources[entry.id] {
                        sourceGuard = try checked.get()
                        try budget.consume(sourceGuard.tree.identity, depth: 0)
                    } else {
                        try validate(entry, cloudAccess: cloud)
                        sourceGuard = try ContinuationGuard.observe(entry.source, cancellation: cancellation, budget: budget,
                            cloudAccess: cloud, copyComparison: comparison)
                    }
                    guard sourceGuard.tree.identity == entry.sourceIdentity else { throw FileOperationFailure.sourceChanged }
                } catch let failure as FileOperationFailure where (independentFiles || independentSiblingMoves)
                    && [.sourceChanged, .notFound, .conflict].contains(failure) {
                    // No staging or operation record exists for this input.
                    outcomes.append(outcome(entry, .failed(failure)))
                    refusedRoots.insert(entry.id)
                    refusedDuringPreflight = true
                    continue
                }
                if let comparison { preflightComparisons[entry.id] = comparison }
                let tree = sourceGuard.tree
                originals[entry.id] = tree; sizes[entry.id] = (budget.bytes - oldBytes, budget.nodes - oldNodes)
                let destinationTree = try entry.destinationIdentity.map { _ in
                    try ContinuationGuard.observe(entry.destination, cancellation: cancellation, budget: budget, cloudAccess: cloud)
                }
                if let destinationTree, destinationTree.tree.identity != entry.destinationIdentity {
                    throw FileOperationFailure.destinationChanged
                }
                if let inherited = inheritedUnit(for: entry.source) {
                    let suffix = String(entry.source.path.dropFirst(inherited.entry.source.path.count))
                    let relative = suffix.hasPrefix("/") ? String(suffix.dropFirst()) : suffix
                    let source = try inherited.source.projecting(relative, onto: sourceGuard, failure: .sourceChanged)
                    let destination: ContinuationGuard?
                    if keptBoth.contains(entry.id) {
                        // validateContinuation checks the original conflict on
                        // both sides of admission. This unit uses the separately
                        // observed absent name for this attempt and later Stop.
                        guard destinationTree == nil else { throw FileOperationFailure.destinationChanged }
                        destination = nil
                    } else if let observed = destinationTree {
                        guard let original = inherited.destination else { throw FileOperationFailure.destinationChanged }
                        destination = try original.projecting(relative, onto: observed, failure: .destinationChanged)
                    } else {
                        guard inherited.destination?.identities[relative] == nil else { throw FileOperationFailure.destinationChanged }
                        destination = nil
                    }
                    continuationUnits[entry.id] = ContinuationUnit(entry: entry, source: source, destination: destination)
                } else {
                    guard plan.continuation == nil else { throw FileOperationFailure.invalidRequest }
                    continuationUnits[entry.id] = ContinuationUnit(entry: entry, source: sourceGuard, destination: destinationTree)
                }
                guard transferIDs.contains(entry.id) else { continue }
                let cross = plan.isMove && entry.sourceIdentity.device != entry.destinationParent.device
                steps += 1 + (entry.destinationIdentity == nil ? 0 : 1) + (cross ? 1 : 0)
                let needsDestinationArea = !plan.isMove || cross || entry.destinationIdentity != nil
                areas += (needsDestinationArea ? 1 : 0) + (cross ? 1 : 0)
            }
            if refusedDuringPreflight { entries.removeAll { refusedRoots.contains($0.id) } }
            guard budget.nodes + 2 * areas + mergedContainers.count <= OperationLimits.maximumNodes else { throw FileOperationFailure.unsupported }
            try openTransferJournal()
            let pathBytes = (entries + mergedContainers).map { $0.source.path.utf8.count + $0.destination.path.utf8.count }.reduce(0, +)
            try checkingCatalog {
                try journal?.reserveCapacity(steps: steps, areas: areas, locations: areas + 2 * steps, trashIntents: 0,
                    estimatedBytes: 16_384 + steps * 4096 + areas * 1024 + pathBytes * 16)
            }
            hooks.afterAdmission?()
            try cancellation.check()
            for entry in entries + mergedContainers {
                try requireUnprotected(entry.source); try requireUnprotected(entry.destination)
            }
            if let token = plan.continuation { try validateContinuation(token, journal: journal, cancellation: cancellation, cloudAccess: cloud) }
            try plan.continuation?.use.claim()
            guard !entries.isEmpty || !mergedContainers.isEmpty else {
                appendRemaining()
                return completed(nil)
            }
            guard let store = journal else { throw FileOperationFailure.invalidRequest }
            var localStorage: PrivateTransferStorage?
            func localStaging(for parent: DirectoryAnchor) throws -> PrivateTransferStorage? {
                guard prefersPrivateTransferStorage, parent.device == store.anchor.device else { return nil }
                if let localStorage {
                    do { try localStorage.requireReusable(for: parent, journal: store, cloud: cloud) }
                    catch { throw FileOperationFailure.copyStorageUnavailable }
                    return localStorage
                }
                localStorage = PrivateTransferStorage.prepare(for: parent, journal: store, cloud: cloud,
                    expectedRoot: originalApplicationStage?.identity)
                if let originalApplicationStage {
                    guard let localStorage, OperationJournal.sameURLRepresentation(localStorage.root.url, originalApplicationStage.url) else {
                        throw FileOperationFailure.copyStorageUnavailable
                    }
                }
                return localStorage
            }
            let record = try checkingCatalog {
                try store.beginEdit(operation: plan.isMove ? "Move" : "Copy", reservedID: plan.moveReservation?.recordID)
            }
            attemptedRecordSave = true
            try store.save(record); current = record.snapshot
            let initialRevision = record.revision
            for (entryIndex, entry) in entries.enumerated() {
                if cancellation.isCancelled {
                    appendRemaining()
                    try commit(record, in: store)
                    return completed(record.snapshot)
                }
                let previousSteps = record.steps.count
                let previousAreas = record.areas.count
                let previousLocations = record.locations.count
                let previousRevision = record.revision
                var privateStorage: PrivateTransferStorage?
                var preparedArea: DirectoryAnchor?
                var uncreatedPrivateArea: URL?
                var incompleteDiscardFailed = false
                var renameRefused = false
                var publicationSubmitted = false
                do {
                    try cancellation.check(); try validate(entry, cloudAccess: cloud)
                    guard let original = originals[entry.id], let size = sizes[entry.id],
                          let unit = continuationUnits[entry.id] else { throw FileOperationFailure.invalidRequest }
                    cancellation.progress?.begin(.verifying, source: entry.source, destination: entry.destination,
                        index: entryIndex + 1, count: entries.count, bytes: size.0, items: size.1)
                    let regularMoveOnJournalVolume = original.identity.type == S_IFREG && record.snapshot.version == 3
                        && entry.destinationParent.device == store.anchor.device
                        && (plan.entries.count == 1 || independentFiles)
                    let vacantAPFSMoveParent: DirectoryAnchor?
                    if plan.isMove, original.identity.isDirectory || regularMoveOnJournalVolume,
                       entry.destinationIdentity == nil, original.identity.device == entry.destinationParent.device,
                       plan.continuation == nil, plan.conflicts.isEmpty, resolutions.isEmpty, plan.metadataPolicy == .strict,
                       let parent = try? openTransferDestinationParent(entry),
                       (try? PersistentVolumeBinding.qualified(in: parent)) != nil {
                        vacantAPFSMoveParent = parent
                    } else { vacantAPFSMoveParent = nil }
                    let canPreparePrivateCopy = record.snapshot.version == 3 && vacantStrictCopy
                        && entry.destinationIdentity == nil && original.identity.device == entry.destinationParent.device
                    let canVerifyPrivateRegularCopy = canPreparePrivateCopy && prefersPrivateTransferStorage
                        && entry.destinationParent.device == store.anchor.device && original.identity.type == S_IFREG
                    let canReuseDirectoryCopyComparison = canPreparePrivateCopy && prefersPrivateTransferStorage
                        && entry.destinationParent.device == store.anchor.device && original.identity.isDirectory
                        && entries.count == 1 && (Int64(8 << 20)...Int64(256 << 20)).contains(size.0) && size.1 <= 256
                        && unit.source.identities.values.allSatisfy { $0.type == S_IFDIR || $0.type == S_IFREG }
                    let captured = preflightComparisons.removeValue(forKey: entry.id)
                    let plannedComparison = canVerifyPrivateRegularCopy ? captured : nil
                    let destinationParent = try vacantAPFSMoveParent ?? openTransferDestinationParent(entry)
                    if CopyDestinationFilesystem.requiresStaging(move: plan.isMove,
                        sourceDevice: original.identity.device, destinationDevice: destinationParent.identity.device,
                        forceCrossVolumeForTest: hooks.forceCrossVolumeMoveFATRefusal?() == true) {
                        try CopyDestinationFilesystem.requireVerifiedStagingDestination(in: destinationParent,
                            forceFATRefusal: hooks.forceFATCopyDestinationRefusal)
                    }
                    let sameVolumeMove = plan.isMove && original.identity.device == destinationParent.identity.device
                    let needsArea = !sameVolumeMove || entry.destinationIdentity != nil
                    let preflightComparison: CopyComparison?
                    if let plannedComparison {
                        privateStorage = try localStaging(for: destinationParent)
                        preflightComparison = privateStorage.map { _ in plannedComparison }
                    } else { preflightComparison = nil }
                    let preStageComparison: CopyComparison? = canVerifyPrivateRegularCopy || canReuseDirectoryCopyComparison
                        ? (preflightComparison ?? .init()) : nil
                    // A private regular Copy can match the checked comparison at
                    // preflight. Its fd must bind that exact source before reading.
                    // On other Copy paths, repeat the source check before staging.
                    if vacantAPFSMoveParent == nil && preflightComparison == nil {
                        guard unit.source.matches(try ContinuationGuard.observe(entry.source, cancellation: cancellation,
                            budget: TraversalBudget(), cloudAccess: cloud, copyComparison: preStageComparison)) else {
                            throw FileOperationFailure.sourceChanged
                        }
                    }
                    if needsArea && plannedComparison == nil {
                        privateStorage = try externalStorage ?? localStaging(for: destinationParent)
                    }
                    if let externalStorage {
                        do { try externalStorage.externalRegistration?.requireRoot(externalStorage.root, cloud: cloud) }
                        catch { throw FileOperationFailure.copyStorageUnavailable }
                    }
                    // A plain same-volume rename needs no staging or retained original.
                    let observeUncreatedArea: ((URL) -> Void)? = privateStorage != nil && externalStorage == nil
                        ? { uncreatedPrivateArea = $0 } : nil
                    let systemStage = (privateStorage == nil && prefersPrivateTransferStorage)
                        ? systemReplacementStageAnchor(near: destinationParent) : nil
                    let area = try needsArea
                        ? recoveryArea(in: privateStorage?.root ?? systemStage ?? destinationParent, record: record,
                                       journal: store, ordinaryCloudAccess: cloud,
                                       onUncreatedPrivateArea: observeUncreatedArea) : nil
                    preparedArea = area
                    var payload: URL = entry.source
                    var payloadTree = original
                    var memberReceipts: [MoveReferenceReceipt] = []
                    var coalescesCopyOutcome = false
                    var verifiesDirectoryCopyAfterSync = false
                    var sealedDirectorySnapshots: [String: EntrySnapshot]?
                    if !sameVolumeMove {
                        guard let area else { throw FileOperationFailure.invalidRequest }
                        payload = area.url.appendingPathComponent("payload")
                        try hooks.beforeTransferStaging?(payload)
                        let sourceParent = try DirectoryAnchor(entry.source.deletingLastPathComponent(), resolve: false)
                        if preflightComparison != nil {
                            guard sourceParent.identity.sameObject(as: entry.sourceParent) else { throw FileOperationFailure.sourceChanged }
                            try sourceParent.validate()
                        }
                        cancellation.progress?.begin(.copying, source: entry.source, destination: entry.destination,
                            index: entryIndex + 1, count: entries.count, bytes: size.0, items: size.1)
                        let receipts = StagingCopyReceipts()
                        let securityReceipts = NativeCopyReceipts()
                        let vacantPrivateCopy = canPreparePrivateCopy && privateStorage != nil && privateStorage?.externalRegistration == nil
                        let privateRegularStage = vacantPrivateCopy && original.identity.type == S_IFREG
                        let discardIncomplete: ((Int32, EntrySnapshot) throws -> Void)? =
                            if privateRegularStage, let storage = privateStorage {
                                { descriptor, created in
                                    do {
                                        try sourceParent.validate()
                                        try cloud.requireItem(in: sourceParent, name: entry.source.lastPathComponent,
                                            matching: entry.sourceIdentity)
                                        try storage.discardIncompleteCopy(in: area, descriptor: descriptor, created: created,
                                            record: record, cloud: cloud)
                                    } catch {
                                        incompleteDiscardFailed = true
                                        throw error
                                    }
                                }
                            } else { nil }
                        if privateRegularStage, preflightComparison != nil, !hooks.copyFaults.hasNativeCopyHooks,
                           hooks.sparseDataExperiment == nil,
                           let clone = try clonePrivateRegularCopy(from: sourceParent, name: entry.source.lastPathComponent,
                               expecting: original.identity, into: area, cloud: cloud, cancellation: cancellation) {
                            try securityReceipts.append(clone)
                            try receipts.completed("", clone.destination)
                        } else {
                            let ordinarySource = OrdinaryCloudSource(root: entry.source, access: cloud)
                            let cloneDirectoryFiles = vacantPrivateCopy && original.identity.isDirectory
                                && !hooks.copyFaults.hasNativeCopyHooks
                            let directoryClones = cloneDirectoryFiles
                                ? PrivateDirectoryCopyClones(source: ordinarySource, stage: payload,
                                    didCloneFile: hooks.didClonePrivateDirectoryFile) : nil
                            try copyVerifiedNode(sourceParent: sourceParent.fd, sourceName: entry.source.lastPathComponent,
                                destinationParent: area.fd, destinationName: "payload", originalDevice: original.identity.device,
                                cancellation: cancellation, faults: hooks.copyFaults, completed: { try receipts.completed($0, $1) },
                                securityReceipt: { try securityReceipts.append($0) }, ordinarySource: ordinarySource,
                                preferringSparseData: privateRegularStage && !keepsBoth && prefersSparsePrivateCopies,
                                sparseDataExperiment: privateRegularStage && !keepsBoth ? hooks.sparseDataExperiment : nil,
                                discardIncompleteRoot: discardIncomplete,
                                matchingRoot: preflightComparison != nil || cloneDirectoryFiles ? original.identity : nil,
                                matchingSourceTree: vacantPrivateCopy && canReuseDirectoryCopyComparison ? unit.source.identities : nil,
                                privateDirectoryClones: directoryClones)
                        }
                        let completedDirectory = vacantPrivateCopy && original.identity.isDirectory
                            ? try receipts.completedDirectory() : nil
                        // Compare the synced stage against the matched source
                        // read. Publication still takes a fresh source tree.
                        let earlyComparison = privateRegularStage || completedDirectory != nil ? preStageComparison : nil
                        let sourceComparison = earlyComparison ?? CopyComparison(), destinationComparison = CopyComparison()
                        if earlyComparison == nil {
                            let beforeSyncWalks = privateRegularStage || completedDirectory != nil ? 1 : 2
                            cancellation.progress?.begin(.verifying, source: entry.source, destination: entry.destination,
                                index: entryIndex + 1, count: entries.count,
                                bytes: size.0 * Int64(beforeSyncWalks), items: size.1 * beforeSyncWalks)
                            guard original.matches(try verifiedTree(entry.source, cancellation: cancellation,
                                copyComparison: sourceComparison, ordinaryCloudAccess: cloud)) else { throw FileOperationFailure.sourceChanged }
                        }
                        // A held copy receipt pins the private stage through
                        // sync. Verify all bytes and metadata once afterward.
                        let completedRoot = privateRegularStage ? try receipts.completedRegularRoot() : nil
                        func compareStage(expecting identities: [String: EntrySnapshot]? = nil) throws -> VerifiedTree {
                            let copy = try verifiedTree(parent: area.fd, name: "payload", cancellation: cancellation,
                                copyComparison: destinationComparison, expectedIdentities: identities)
                            try securityReceipts.validate(source: sourceComparison, destination: destinationComparison, policy: plan.metadataPolicy)
                            return copy
                        }
                        if completedRoot == nil && completedDirectory == nil {
                            payloadTree = try compareStage()
                            if plan.isMove {
                                memberReceipts = Self.memberReceipts(referenceMembers[entry.id] ?? [], entry: entry,
                                    source: sourceComparison, destination: destinationComparison)
                            }
                        }
                        cancellation.progress?.begin(.syncing, source: entry.source, destination: entry.destination,
                            index: entryIndex + 1, count: entries.count, items: size.1)
                        try hooks.beforeSync?(payload)
                        try syncTree(parent: area.fd, name: "payload", expectedRoot: completedRoot ?? completedDirectory?[""] ?? payloadTree.identity,
                            expectedEntries: completedDirectory, cancellation: cancellation)
                        try syncDirectory(area)
                        try hooks.beforeStagingProof?(record.id)
                        let persistentVolume = try PersistentVolumeBinding.qualified(in: area)
                        try record.bindPersistentVolume(persistentVolume)
                        cancellation.progress?.begin(.verifying, source: entry.source, destination: entry.destination,
                            index: entryIndex + 1, count: entries.count, bytes: size.0, items: size.1)
                        let proof: JournalStagingProof
                        if let completedRoot {
                            payloadTree = try compareStage(expecting: ["": completedRoot])
                            proof = try receipts.proof(forSyncedRegularFile: payloadTree, stepCount: record.steps.count,
                                persistentVolume: persistentVolume)
                        } else if let completedDirectory {
                            guard let persistentVolume else { throw FileOperationFailure.copyStorageUnavailable }
                            payloadTree = try compareStage(expecting: completedDirectory)
                            proof = try receipts.proof(forSyncedDirectory: payloadTree, comparison: destinationComparison,
                                stepCount: record.steps.count, persistentVolume: persistentVolume)
                        } else {
                            proof = try receipts.verifiedProof(parent: area.fd, payload: payloadTree, comparison: destinationComparison,
                                stepCount: record.steps.count, persistentVolume: persistentVolume, cancellation: cancellation)
                        }
                        guard let areaIndex = record.areaIndex(for: area.url) else {
                            throw FileOperationFailure.sourceChanged
                        }
                        try record.setStagingProof(proof, at: areaIndex)
                        coalescesCopyOutcome = coalescesCopyOutcomes && privateRegularStage && proof.version == 2 && proof.nodeCount == 1
                        verifiesDirectoryCopyAfterSync = vacantPrivateCopy && original.identity.isDirectory && proof.version == 2
                        if verifiesDirectoryCopyAfterSync { sealedDirectorySnapshots = completedDirectory }
                        let canVerifyThisCopy = record.snapshot.version == 3 && !plan.isMove && plan.continuation == nil && privateStorage != nil
                            && plan.entries.count == 1 && plan.entries.first?.source == entry.source
                            && entries.count == 1 && skippedEntries.isEmpty && mergedContainers.isEmpty
                            && entry.destinationIdentity == nil && original.identity.type == S_IFREG
                            && proof.version == 2 && proof.nodeCount == 1
                        record.setFailureStage(canVerifyThisCopy ? JournalRecord.singlePrivateCopyStage : "staging-proof")
                        try store.save(record)
                        if !canVerifyThisCopy { record.setFailureStage(nil) }
                        try hooks.afterStagingProof?()
                    }
                    hooks.beforeCommit?(); try cancellation.check(); try validate(entry, cloudAccess: cloud)
                    if sameVolumeMove { memberReceipts = Self.memberReceipts(referenceMembers[entry.id] ?? [], entry: entry) }
                    // A vacant same-volume move runs the full source guard in
                    // renameStep before writing its first mutation intent.
                    // Staged transfers and replacements need this earlier check.
                    let checksSourceBeforePublication = !sameVolumeMove || entry.destinationIdentity != nil
                    if checksSourceBeforePublication || unit.destination != nil {
                        // A fresh original or conflict can have changed during staging.
                        // Its checks have no reliable totals until they finish.
                        cancellation.progress?.transition(.verifying)
                    }
                    if checksSourceBeforePublication {
                        guard unit.source.matches(try ContinuationGuard.observe(entry.source, cancellation: cancellation,
                            budget: TraversalBudget(), cloudAccess: cloud)) else {
                            throw FileOperationFailure.sourceChanged
                        }
                    }
                    if let destination = unit.destination,
                       !destination.matches(try ContinuationGuard.observe(entry.destination, cancellation: cancellation,
                           budget: TraversalBudget(), cloudAccess: cloud)) {
                        throw FileOperationFailure.destinationChanged
                    }
                    // Once the first publication rename starts, finish this item as one safe
                    // segment. Stop cannot strand Replace between displacement and publish.
                    let segment = cancellation.segment()
                    cancellation.progress?.begin(.publishing, source: entry.source, destination: entry.destination,
                        index: entryIndex + 1, count: entries.count)
                    if entry.destinationIdentity != nil {
                        guard let area else { throw FileOperationFailure.invalidRequest }
                        try renameStep(entry.destination, area.url.appendingPathComponent("displaced"), expectedIdentity: entry.destinationIdentity,
                            expectedGuard: unit.destination, guardFailure: .destinationChanged,
                            expectedSourceParent: entry.destinationParent, expectedDestinationParent: area.identity,
                            record: record, journal: store, cancellation: segment, protection: protection,
                            ordinaryCloudAccess: cloud, privateTransferRename: privateStorage.map { .init(storage: $0, entry: .displaced) })
                    }
                    let canReuseDirectoryMoveImage = vacantAPFSMoveParent != nil && original.identity.isDirectory
                        && record.snapshot.version == 3
                        && destinationParent.device == store.anchor.device
                        && unit.source.identities.values.allSatisfy { $0.isDirectory || $0.type == S_IFREG }
                    try renameStep(payload, entry.destination, expectedTree: payloadTree,
                        expectedGuard: sameVolumeMove ? unit.source : nil,
                        expectedSourceParent: sameVolumeMove ? entry.sourceParent : area?.identity,
                        expectedDestinationParent: entry.destinationParent,
                        record: record, journal: store, cancellation: segment, protection: protection,
                        ordinaryCloudAccess: cloud,
                        privateTransferRename: sameVolumeMove ? nil : privateStorage.map { .init(storage: $0, entry: .payload) },
                        stagedTransferSource: sameVolumeMove ? nil : entry,
                        checksSyncedDestination: original.identity.device == destinationParent.device
                            && entry.destinationIdentity == nil && original.identity.type == S_IFREG,
                        usesPreflightMoveImage: (vacantAPFSMoveParent != nil && original.identity.type == S_IFREG)
                            || canReuseDirectoryMoveImage,
                        sealedDirectorySnapshots: sealedDirectorySnapshots,
                        verifiesDirectoryAfterSync: verifiesDirectoryCopyAfterSync
                            || (vacantAPFSMoveParent != nil && original.identity.isDirectory),
                        coalescesTransferOutcome: coalescesMoveOutcomes || coalescesCopyOutcome,
                        observeRenameSubmission: {
                            publicationSubmitted = $0
                            renameRefused = !$0
                        })
                    if plan.isMove && !sameVolumeMove {
                        // Native publication may add a root security mark. Its saved
                        // after-image, rather than the staged image, guards retention.
                        guard let publication = record.steps.last, publication.source == payload,
                              publication.destination == entry.destination, let published = publication.after else {
                            throw FileOperationFailure.recoveryUncertain
                        }
                        cancellation.progress?.begin(.retaining, source: entry.source, destination: entry.destination)
                        guard original.matches(try verifiedTree(entry.source, cancellation: segment, ordinaryCloudAccess: cloud))
                        else { throw FileOperationFailure.sourceChanged }
                        let sourceParent = try DirectoryAnchor(entry.source.deletingLastPathComponent(), resolve: false)
                        guard sourceParent.identity.sameObject(as: entry.sourceParent) else { throw FileOperationFailure.sourceChanged }
                        let sourceStorage = try localStaging(for: sourceParent)
                        let backupParent = sourceStorage?.root ?? systemReplacementStageAnchor(near: sourceParent) ?? sourceParent
                        let backup = try recoveryArea(in: backupParent, record: record,
                                                      journal: store, ordinaryCloudAccess: cloud)
                        let validatePublishedMove: (() throws -> Void)?
                        if original.identity.type == S_IFREG, entry.destinationIdentity == nil,
                           plan.continuation == nil, plan.conflicts.isEmpty, resolutions.isEmpty, plan.metadataPolicy == .strict {
                            validatePublishedMove = {
                                try self.requirePublishedRegularMoveFile(published, at: entry.destination, in: destinationParent,
                                    cancellation: segment, cloudAccess: cloud)
                            }
                        } else {
                            guard published.matches(try verifiedTree(entry.destination, cancellation: segment, ordinaryCloudAccess: cloud))
                            else { throw FileOperationFailure.recoveryUncertain }
                            validatePublishedMove = nil
                        }
                        try renameStep(entry.source, backup.url.appendingPathComponent("source"), expectedTree: original,
                            expectedGuard: unit.source, expectedSourceParent: entry.sourceParent, expectedDestinationParent: backup.identity,
                            record: record, journal: store, cancellation: segment, protection: protection,
                            ordinaryCloudAccess: cloud, privateTransferRename: sourceStorage.map { .init(storage: $0, entry: .retainedSource) },
                            validatePublishedMove: validatePublishedMove)
                        guard published.matches(try verifiedTree(entry.destination, cancellation: segment, ordinaryCloudAccess: cloud))
                        else { throw FileOperationFailure.recoveryUncertain }
                    }
                    let publicationStep = record.steps.count - 1
                    if coalescesCopyOutcome, record.changed[0].contains(publicationStep) {
                        pendingCopyOutcome = (record, publicationStep, outcomes.count, entry)
                    }
                    outcomes.append(outcome(entry, .succeeded))
                    for receipt in memberReceipts {
                        if let size = try? receipt.encoded().count, referenceReceiptBytes + size <= 8_388_608 {
                            referenceReceipts.append(receipt); referenceReceiptBytes += size
                        }
                    }
                } catch {
                    // A pre-stage refusal can leave the previous exact outcome
                    // waiting for a save. Settle it before classifying this input.
                    if (coalescesMoveOutcomes || pendingCopyOutcome?.step == previousSteps - 1),
                       record.steps.count == previousSteps, record.areas.count == previousAreas,
                       record.locations.count == previousLocations, record.steps.last?.after != nil,
                       record.changed[0].contains(previousSteps - 1) {
                        try store.save(record)
                    }
                    let status = operationStatus(error)
                    // A single regular transfer or directory Move can refuse
                    // before its first intent. Require the untouched initial edit.
                    let singleOrdinaryInput = entry.sourceIdentity.type == S_IFREG || (plan.isMove && entry.sourceIdentity.isDirectory)
                    let untouchedSingleTransfer = singleOrdinaryInput && plan.entries.count == 1 && entries.count == 1
                        && entry.destinationIdentity == nil && entry.sourceIdentity.device == entry.destinationParent.device
                        && externalStorage == nil && plan.continuation == nil && plan.conflicts.isEmpty && resolutions.isEmpty
                        && plan.metadataPolicy == .strict
                        && record.snapshot.version == 3 && record.revision == initialRevision && record.state == "preparing"
                        && record.snapshot.failureStage == nil && record.persistentVolumes?.entries.isEmpty == true
                        && record.steps.isEmpty && record.areas.isEmpty && record.locations.isEmpty && record.trashIntents.isEmpty
                        && record.changed.allSatisfy(\.isEmpty) && !publicationSubmitted && !failedCatalogCheck
                    let sourceRefused = status == .failed(.sourceChanged)
                        && (independentFiles || !plan.isMove && record.areas.count > previousAreas || untouchedSingleTransfer)
                    let refusedPublication = [.failed(.destinationChanged), .failed(.conflict)].contains(status)
                        || sourceRefused
                    let stopped = status == .cancelled
                    let preparationRefused = [.failed(.accessDenied), .failed(.notFound), .failed(.outOfSpace),
                                              .failed(.quotaExceeded), .failed(.copyStorageUnavailable)].contains(status)
                    // A changed regular input can refuse at the first staged
                    // open. The empty-area proof still has to establish that
                    // only this job's private marker was left behind.
                    let emptyPrivateCopyRefusal = sourceRefused && vacantStrictCopy && entry.sourceIdentity.type == S_IFREG
                        && entry.destinationIdentity == nil && entry.sourceIdentity.device == entry.destinationParent.device
                        && privateStorage != nil && externalStorage == nil && preparedArea != nil
                        && !publicationSubmitted && !failedCatalogCheck
                    let refusedPrivateArea = status == .failed(.copyStorageUnavailable) && uncreatedPrivateArea != nil
                        && record.snapshot.version == 3 && record.changed.allSatisfy(\.isEmpty)
                        && record.areas.count == previousAreas && record.locations.count == previousLocations + 1
                        && record.locations.last == uncreatedPrivateArea
                    // An unchanged journal frontier proves this sibling move
                    // did not enter its rename, even after another sibling committed.
                    let untouchedSiblingRefusal = independentSiblingMoves && !publicationSubmitted && !failedCatalogCheck
                        && [.failed(.sourceChanged), .failed(.notFound)].contains(status)
                        && record.revision == previousRevision && record.areas.count == previousAreas && record.locations.count == previousLocations
                    let knownBeforeIntent = !incompleteDiscardFailed && record.steps.count == previousSteps && (
                        refusedPrivateArea
                        || untouchedSiblingRefusal
                        || ((refusedPublication || stopped) && canSettleTransferWithoutIntent(record, previousAreas: previousAreas,
                            previousLocations: previousLocations, cloud: cloud, cancellation: cancellation))
                        || ((preparationRefused || stopped || emptyPrivateCopyRefusal)
                            && canSettleEmptyTransferPreparation(record, previousAreas: previousAreas,
                            previousLocations: previousLocations, area: privateStorage == nil ? nil : preparedArea, cloud: cloud)))
                    let lateRefusal = status == .failed(.conflict) && renameRefused
                        && settleUnappliedPublication(entry, record: record, storage: privateStorage, previousSteps: previousSteps,
                            previousAreas: previousAreas, occupied: true, cloud: cloud, cancellation: cancellation)
                    let unappliedStop = stopped && !publicationSubmitted && !knownBeforeIntent
                        && settleUnappliedPublication(entry, record: record, storage: privateStorage, previousSteps: previousSteps,
                            previousAreas: previousAreas, occupied: false, cloud: cloud, cancellation: cancellation)
                    let settled = knownBeforeIntent || lateRefusal || unappliedStop
                    outcomes.append(outcome(entry, status, recovery: settled ? [] : record.locations))
                    if settled {
                        if stopped {
                            appendRemaining()
                            try commit(record, in: store, stoppedBeforePublication: true)
                            return completed(record.snapshot, stoppedAt: entry.id)
                        }
                        refusedRoots.insert(roots[entry.id]?.id ?? entry.id)
                        continue
                    }
                    // Intent or unverified staging could still need attention.
                    record.setState("needsReview")
                    try? store.save(record)
                    reportUnconfirmedCopyOutcome()
                    current = record.snapshot
                    appendRemaining()
                    return RecoverableOperationResult(result: FileOperationResult(items: reportedOutcomes(), cancellationRequested: cancellation.isCancelled),
                        recordID: record.id, referenceReceipts: referenceReceipts)
                }
            }
            for container in mergedContainers {
                if cancellation.isCancelled {
                    appendRemaining()
                    try commit(record, in: store)
                    return completed(record.snapshot)
                }
                if refusedRoots.contains(roots[container.id]?.id ?? container.id) {
                    outcomes.append(outcome(container, .notStarted, role: .mergeContainer))
                    continue
                }
                activeContainer = container
                try cancellation.check()
                let parent = try DirectoryAnchor(container.source.deletingLastPathComponent(), resolve: false)
                guard parent.identity.sameObject(as: container.sourceParent) else { throw FileOperationFailure.sourceChanged }
                let anchor = try DirectoryAnchor(container.source, resolve: false)
                guard anchor.identity.sameObject(as: container.sourceIdentity) else { throw FileOperationFailure.sourceChanged }
                let fd = openat(anchor.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw posixFailure() }
                defer { close(fd) }
                let start = try EntrySnapshot(fd: fd)
                let names = try childNames(in: fd, cancellation: cancellation, limit: OperationLimits.maximumNodes)
                let knownAreas = record.areas.filter { $0.url.deletingLastPathComponent().path == container.source.path }
                let onlyRecoveryAreas = try names.allSatisfy { name in
                    guard let area = knownAreas.first(where: { $0.url.lastPathComponent == name }) else { return false }
                    return try EntrySnapshot(parent: fd, name: name).sameObject(as: area.identity)
                }
                guard try EntrySnapshot(fd: fd) == start else { throw FileOperationFailure.sourceChanged }
                if !onlyRecoveryAreas {
                    outcomes.append(outcome(container, .failed(.conflict), role: .mergeContainer))
                    activeContainer = nil
                    continue
                }
                let expected = try verifiedTree(container.source, cancellation: cancellation, ordinaryCloudAccess: cloud)
                guard expected.identity == start else { throw FileOperationFailure.sourceChanged }
                let sourceStorage = try localStaging(for: parent)
                let mergeParent = sourceStorage?.root ?? systemReplacementStageAnchor(near: parent) ?? parent
                let area = try recoveryArea(in: mergeParent, record: record, journal: store, ordinaryCloudAccess: cloud)
                try renameStep(container.source, area.url.appendingPathComponent("merged-source"), expectedTree: expected,
                               record: record, journal: store, cancellation: cancellation, protection: protection,
                               ordinaryCloudAccess: cloud, privateTransferRename: sourceStorage.map { .init(storage: $0, entry: .mergedSource) })
                outcomes.append(outcome(container, .succeeded, role: .mergeContainer))
                activeContainer = nil
            }
            try commit(record, in: store)
            appendRemaining()
            return completed(record.snapshot)
        } catch {
            // If the read-only continuation check failed, the explicit Skip
            // still stands. There is no destination or history effect to review.
            let status = operationStatus(error)
            if status != .cancelled, !cancellation.isCancelled, !attemptedRecordSave, current == nil, journal == nil,
               plan.skipsAllInputs(resolutions: resolutions) {
                let skipped = plan.entries.map { outcome($0, .skipped) }
                return .init(result: .init(items: skipped, cancellationRequested: false), recordID: nil, transferIsSettled: true)
            }
            if let id = current?.id, let journal, let latest = try? journal.openEdit(id) {
                latest.setState("needsReview"); try? journal.save(latest); current = latest.snapshot
            }
            if !resolved {
                // Resolution failed before any input mutation. Do not mix partially
                // resolved child choices with invented top-level transfer outcomes.
                entries = plan.entries; mergedContainers = []; outcomes = []
                for entry in plan.entries where roots[entry.id] == nil {
                    roots[entry.id] = (id: entry.id, source: entry.source)
                }
            }
            reportUnconfirmedCopyOutcome()
            if let activeContainer {
                outcomes.append(outcome(activeContainer, status, role: .mergeContainer,
                    recovery: current?.locations ?? []))
            } else {
                outcomes.append(FileOperationOutcome(source: nil, destination: nil, status: status,
                    recoveryURLs: current?.locations ?? [], role: .job))
            }
            // These are the exact resolved units/retirements, not original roots
            // whose contents may already have moved in a partially completed merge.
            appendRemaining()
            // A rechecked selection can fail after a conflict sheet. Independent
            // jobs may continue if this attempt never started a record or mutation.
            let refusedBeforeSubmission = switch status {
            case .failed(let failure): failure.isTransferInputRefusal
            case .cancelled: true
            default: false
            }
            let canRetryUnclaimedConflict = status == .failed(.conflict) && plan.continuation?.use.isUnclaimed == true
            let retiredSelection = (status == .failed(.sourceChanged) || status == .failed(.destinationChanged))
                && plan.continuation?.use.wasRetiredForSelectionChange == true
            let settled = refusedBeforeSubmission && !attemptedRecordSave && !failedCatalogCheck
                && (plan.continuation == nil || canRetryUnclaimedConflict || retiredSelection)
            return RecoverableOperationResult(result: FileOperationResult(items: reportedOutcomes(), cancellationRequested: cancellation.isCancelled),
                recordID: current?.id, transferIsSettled: settled)
        }
    }

    func canSettleTransferWithoutIntent(_ record: JournalEditSession, previousAreas: Int, previousLocations: Int,
                                                cloud: OrdinaryCloudAccess, cancellation: OperationCancellation) -> Bool {
        if record.areas.count == previousAreas { return record.locations.count == previousLocations }
        guard record.areas.count == previousAreas + 1, record.locations.count == previousLocations + 1,
              let area = record.areas.last else { return false }
        return (try? verifiedTransferStage(area, record: record, frontier: record.steps.count, cloud: cloud,
            cancellation: cancellation)) != nil
    }

    func canSettleEmptyTransferPreparation(_ record: JournalEditSession, previousAreas: Int, previousLocations: Int,
        area: DirectoryAnchor?, cloud: OrdinaryCloudAccess) -> Bool {
        // A failed catalogue write, an adjacent holding folder, or any staged
        // payload remains reviewable. A private folder containing only its
        // exact, durably recorded owner marker holds no copies to recover.
        guard record.snapshot.version == 3, record.changed.allSatisfy(\.isEmpty) else { return false }
        if record.areas.count == previousAreas { return record.locations.count == previousLocations }
        guard let area, record.areas.count == previousAreas + 1, record.locations.count == previousLocations + 1,
              let saved = record.areas.last, saved.url == area.url, record.locations.last == saved.url,
              saved.stagingProof == nil, saved.identity.sameObject(as: area.identity) else { return false }
        do {
            let before = try EntrySnapshot(fd: area.fd)
            let marker = recoveryMarker(for: record.id)
            try cloud.requireDirectory(area)
            guard try OperationJournal.privateDirectoryEntries(in: area, limit: 1) == [recoveryMarkerName],
                  try OperationJournal.readPrivateRecord(name: recoveryMarkerName, anchor: area, maximumBytes: marker.count) == marker,
                  try EntrySnapshot(fd: area.fd) == before else { return false }
            try area.validate()
            return true
        } catch { return false }
    }

    func settleUnappliedPublication(_ entry: TransferEntry, record: JournalEditSession,
        storage: PrivateTransferStorage?, previousSteps: Int, previousAreas: Int, occupied: Bool, cloud: OrdinaryCloudAccess,
        cancellation: OperationCancellation) -> Bool {
        // A replacement may already have displaced a destination. Accept only
        // the one unacknowledged publication intent for a formerly vacant name.
        guard record.snapshot.version == 3, entry.destinationIdentity == nil,
              record.steps.count == previousSteps + 1, let step = record.steps.last,
              !step.undone, step.after == nil, step.destination == entry.destination else { return false }
        do {
            let destination = try openTransferDestinationParent(entry)
            guard destination.identity.sameObject(as: step.destinationParent) else { return false }
            let destinationName = entry.destination.lastPathComponent
            try cloud.requireDirectory(destination)
            func checkDestination() throws {
                if occupied {
                    let occupant = try EntrySnapshot(parent: destination.fd, name: destinationName)
                    guard !occupant.sameObject(as: step.before.identity) else { throw FileOperationFailure.sourceChanged }
                } else { try requireAbsent(destinationName, in: destination.fd) }
                try destination.validate()
            }
            try checkDestination()
            if record.areas.count == previousAreas {
                // A same-volume Move has no staged copy. The old name still
                // binds the exact item that the exclusive rename refused.
                guard record.snapshot.operation == "Move", step.source == entry.source,
                      step.sourceParent.device == step.destinationParent.device else { return false }
                let source = try DirectoryAnchor(entry.source.deletingLastPathComponent(), resolve: false)
                guard source.identity.sameObject(as: step.sourceParent), source.identity.sameObject(as: entry.sourceParent)
                else { return false }
                let name = entry.source.lastPathComponent
                try cloud.requireItem(in: source, name: name, matching: step.before.identity)
                guard try EntrySnapshot(parent: source.fd, name: name) == step.before.identity else { return false }
                try source.validate()
            } else {
                guard record.areas.count == previousAreas + 1, let area = record.areas.last,
                      step.source == area.url.appendingPathComponent("payload"),
                      area.stagingProof?.payload.matches(step.before) == true else { return false }
                let staged = try verifiedTransferStage(area, record: record, frontier: previousSteps, cloud: cloud,
                    cancellation: cancellation)
                guard staged.identity.sameObject(as: step.sourceParent) else { return false }
                if let storage {
                    try PrivateTransferStorage.Rename(storage: storage, entry: .payload).requireEntry(from: staged, sourceName: "payload",
                        to: destination, destinationName: entry.destination.lastPathComponent, record: record)
                } else if !OperationJournal.sameURLRepresentation(area.url.deletingLastPathComponent(), destination.url) {
                    return false
                }
            }
            try checkDestination()
            // The unset after-image and inverse bit record a proved no-op.
            try record.markStepUndone(at: previousSteps)
            return true
        } catch { return false }
    }

    func verifiedTransferStage(_ area: JournalArea, record: JournalEditSession, frontier: Int,
        cloud: OrdinaryCloudAccess, cancellation: OperationCancellation) throws -> DirectoryAnchor {
        let anchor = try DirectoryAnchor(area.url, resolve: false)
        let expected = recoveryMarker(for: record.id)
        try textRequirePrivateDirectory(anchor)
        try cloud.requireDirectory(anchor)
        let check = cancellation.draining()
        guard let proof = area.stagingProof, proof.stepCount == frontier, anchor.identity.sameObject(as: area.identity),
              try OperationJournal.readPrivateRecord(name: recoveryMarkerName, anchor: anchor, maximumBytes: expected.count) == expected,
              try Set(OperationJournal.privateDirectoryEntries(in: anchor, limit: 2)) == [recoveryMarkerName, "payload"],
              try proof.payload.matches(verifiedTree(parent: anchor.fd, name: "payload", cancellation: check, requiresMaterialized: true,
                  ordinarySource: .init(root: area.url.appendingPathComponent("payload"), access: cloud)))
        else { throw FileOperationFailure.recoveryUncertain }
        try proof.requireIdentities(in: anchor, name: "payload", cancellation: check)
        try anchor.validate()
        return anchor
    }

    func validate(_ entry: TransferEntry, cloudAccess: OrdinaryCloudAccess) throws {
        try validateTransferSource(entry, cloudAccess: cloudAccess)
        let destination = try openTransferDestinationParent(entry)
        try cloudAccess.requireDirectory(destination)
        if let expected = entry.destinationIdentity {
            guard try EntrySnapshot(parent: destination.fd, name: entry.destination.lastPathComponent) == expected else { throw FileOperationFailure.destinationChanged }
            try cloudAccess.requireItem(in: destination, name: entry.destination.lastPathComponent, matching: expected)
        } else { try requireAbsent(entry.destination.lastPathComponent, in: destination.fd) }
    }

    func validateTransferSource(_ entry: TransferEntry, cloudAccess: OrdinaryCloudAccess) throws {
        let source = try DirectoryAnchor(entry.source.deletingLastPathComponent(), resolve: false)
        guard source.identity.sameObject(as: entry.sourceParent) else { throw FileOperationFailure.sourceChanged }
        try cloudAccess.requireItem(in: source, name: entry.source.lastPathComponent, matching: entry.sourceIdentity)
    }

    func openTransferDestinationParent(_ entry: TransferEntry) throws -> DirectoryAnchor {
        let parent = try DirectoryAnchor(entry.destination.deletingLastPathComponent(), resolve: false)
        guard parent.identity.sameObject(as: entry.destinationParent) else { throw FileOperationFailure.destinationChanged }
        return parent
    }

    internal func systemReplacementStageAnchor(near target: DirectoryAnchor) -> DirectoryAnchor? {
        guard prefersPrivateTransferStorage else { return nil }
        guard let stageURL = try? FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: target.url,
            create: true
        ) else { return nil }
        guard let anchor = try? DirectoryAnchor(stageURL, resolve: false) else {
            try? FileManager.default.removeItem(at: stageURL)
            return nil
        }
        guard anchor.identity.device == target.identity.device else {
            try? FileManager.default.removeItem(at: stageURL)
            return nil
        }
        return anchor
    }

    internal func recoveryArea(in parent: DirectoryAnchor, record: JournalEditSession, journal: OperationJournal,
                               ordinaryCloudAccess: OrdinaryCloudAccess? = nil, privateProduction: Bool = false,
                               onUncreatedPrivateArea: ((URL) -> Void)? = nil) throws -> DirectoryAnchor {
        let name = ".mac-explorer-recovery-" + UUID().uuidString
        let url = parent.url.appendingPathComponent(name, isDirectory: true)
        try record.appendLocation(url); try journal.save(record)
        do {
            try parent.validate()
            try ordinaryCloudAccess?.requireDirectory(parent)
        } catch {
            // The store acknowledged the reservation, and no mkdir was submitted.
            guard let onUncreatedPrivateArea else { throw error }
            onUncreatedPrivateArea(url)
            throw FileOperationFailure.copyStorageUnavailable
        }
        guard mkdirat(parent.fd, name, 0o700) == 0 else { throw posixFailure() }
        let anchor = try DirectoryAnchor(url, resolve: false)
        guard try EntrySnapshot(parent: parent.fd, name: name).sameObject(as: anchor.identity) else {
            throw FileOperationFailure.destinationChanged
        }
        try record.bindPersistentVolume(in: anchor)
        let fd = openat(anchor.fd, recoveryMarkerName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        let marker = recoveryMarker(for: record.id)
        guard marker.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == marker.count, fsync(fd) == 0 else { throw posixFailure() }
        try syncDirectory(anchor); try syncDirectory(parent)
        try record.appendArea(JournalArea(url: url, identity: anchor.identity,
            privateProductionRoot: privateProduction ? parent.identity : nil))
        try journal.save(record)
        return anchor
    }

    internal func requirePublishedRegularMoveFile(_ published: VerifiedTree, at destination: URL, in parent: DirectoryAnchor,
        cancellation: OperationCancellation, cloudAccess: OrdinaryCloudAccess) throws {
        do {
            guard published.identity.type == S_IFREG,
                  OperationJournal.sameURLRepresentation(parent.url, destination.deletingLastPathComponent()) else {
                throw FileOperationFailure.recoveryUncertain
            }
            try cloudAccess.requireDirectory(parent)
            let observed = try verifiedTree(parent: parent.fd, name: destination.lastPathComponent, cancellation: cancellation,
                ordinarySource: .init(root: destination, access: cloudAccess))
            try parent.validate()
            guard published.matches(observed) else { throw FileOperationFailure.recoveryUncertain }
        } catch { throw FileOperationFailure.recoveryUncertain }
    }

    internal func renameStep(_ source: URL, _ destination: URL, expectedIdentity: EntrySnapshot? = nil, expectedTree: VerifiedTree? = nil,
                            expectedQuarantines: [String: Data]? = nil,
                            expectedGuard: ContinuationGuard? = nil, guardFailure: FileOperationFailure = .sourceChanged,
                            expectedSourceParent: EntrySnapshot? = nil,
                            expectedDestinationParent: EntrySnapshot? = nil,
                            record: JournalEditSession, journal: OperationJournal,
                            cancellation: OperationCancellation, protection: HistoryProtection? = nil,
                            ordinaryRename: Bool = false,
                            ordinaryCloudAccess: OrdinaryCloudAccess? = nil,
                            privateTransferRename: PrivateTransferStorage.Rename? = nil,
                            stagedTransferSource: TransferEntry? = nil,
                            osManagedSecurityV1: Bool = false,
                            publicZIPExtractionMarkRequired: Bool? = nil,
                            publicTARExtractionMarkRequired: Bool? = nil,
                            publicProducedTreeV16: PublicProducedTreePurposeV16? = nil,
                            revalidatePublication: (() throws -> Void)? = nil,
                            validatePublishedMove: (() throws -> Void)? = nil,
                            checksSyncedDestination: Bool = false,
                            usesPreflightMoveImage: Bool = false,
                            sealedDirectorySnapshots: [String: EntrySnapshot]? = nil,
                            verifiesDirectoryAfterSync: Bool = false,
                            coalescesTransferOutcome: Bool = false,
                            observeRenameSubmission: ((Bool) -> Void)? = nil) throws {
        try cancellation.check()
        guard (!osManagedSecurityV1 && publicZIPExtractionMarkRequired == nil
                && publicTARExtractionMarkRequired == nil && publicProducedTreeV16 == nil)
            || (osManagedSecurityV1 && [14, 15, 17].contains(record.snapshot.version)
                && (record.snapshot.version == 15) == (publicZIPExtractionMarkRequired != nil)
                && (record.snapshot.version == 17) == (publicTARExtractionMarkRequired != nil)
                && publicProducedTreeV16 == nil && expectedQuarantines == nil && expectedGuard == nil)
            || (osManagedSecurityV1 && record.snapshot.version == 16
                && record.snapshot.producedTreeV16 == publicProducedTreeV16
                && publicProducedTreeV16 != nil && expectedTree?.publicTreeQuarantineV16 != nil
                && publicZIPExtractionMarkRequired == nil && publicTARExtractionMarkRequired == nil
                && expectedQuarantines == nil && expectedGuard == nil) else {
            throw FileOperationFailure.invalidRequest
        }
        let publicMarkRequired = osManagedSecurityV1
            && (record.snapshot.version == 14 || publicZIPExtractionMarkRequired == true
                || publicTARExtractionMarkRequired == true)
        let from = try DirectoryAnchor(source.deletingLastPathComponent(), resolve: false)
        let to = try DirectoryAnchor(destination.deletingLastPathComponent(), resolve: false)
        if let privateTransferRename {
            guard privateTransferRename.entry.permits(record.snapshot, transferring: stagedTransferSource != nil,
                hasTree: expectedTree != nil) else { throw FileOperationFailure.invalidRequest }
            try privateTransferRename.requireEntry(from: from, sourceName: source.lastPathComponent, to: to,
                                                    destinationName: destination.lastPathComponent, record: record)
        }
        if let expectedSourceParent, !from.identity.sameObject(as: expectedSourceParent) { throw guardFailure }
        if let expectedDestinationParent, !to.identity.sameObject(as: expectedDestinationParent) {
            throw FileOperationFailure.destinationChanged
        }
        try ordinaryCloudAccess?.requireDirectory(from)
        try ordinaryCloudAccess?.requireDirectory(to)
        let ordinarySource = ordinaryCloudAccess.map {
            OrdinaryCloudSource(root: source, access: $0,
                allowsPrivateStage: privateTransferRename?.storage.externalRegistration != nil)
        }
        if ordinaryRename {
            guard let expectedIdentity else { throw FileOperationFailure.invalidRequest }
            try OrdinaryRenameAccess.requireLocalItem(in: from, name: source.lastPathComponent, matching: expectedIdentity)
        }
        let beforeSecurity = NativeRenameSecurityProjection()
        let origin = NativeProcessSecurityOrigin.current
        let before: VerifiedTree
        guard expectedQuarantines == nil || expectedGuard == nil else { throw FileOperationFailure.invalidRequest }
        if let sealedDirectorySnapshots {
            guard verifiesDirectoryAfterSync, !usesPreflightMoveImage, !osManagedSecurityV1, expectedGuard == nil,
                  record.snapshot.operation == "Copy", privateTransferRename?.entry == .payload,
                  expectedQuarantines == nil, let expectedTree, expectedTree.identity.isDirectory,
                  sealedDirectorySnapshots[""] == expectedTree.identity else { throw FileOperationFailure.invalidRequest }
            let current = try snapshotTree(parent: from.fd, name: source.lastPathComponent,
                cancellation: cancellation, ordinarySource: ordinarySource)
            guard current.count == sealedDirectorySnapshots.count,
                  current.allSatisfy({ sealedDirectorySnapshots[$0.key] == $0.value.snapshot }) else {
                throw FileOperationFailure.sourceChanged
            }
            // Exact entry snapshots connect the synced seal to the intent.
            // The full body and security projection are checked afterward.
            before = expectedTree
        } else if usesPreflightMoveImage {
            guard let expectedGuard, expectedTree == expectedGuard.tree,
                  record.snapshot.version == 3, record.snapshot.operation == "Move",
                  from.device == to.device, from.device == journal.anchor.device,
                  privateTransferRename == nil, stagedTransferSource == nil else {
                throw FileOperationFailure.invalidRequest
            }
            let identity = expectedGuard.tree.identity
            guard (identity.type == S_IFREG && checksSyncedDestination)
                || (identity.isDirectory && verifiesDirectoryAfterSync) else { throw FileOperationFailure.invalidRequest }
            if identity.isDirectory {
                let current = try snapshotTree(parent: from.fd, name: source.lastPathComponent, cancellation: cancellation)
                guard current.count == expectedGuard.identities.count,
                      current.allSatisfy({ expectedGuard.identities[$0.key] == $0.value.snapshot }) else {
                    throw guardFailure
                }
            }
            // The exact pinned root and descendant snapshots let the preflight
            // digest describe the intent. Read the source in full after saving
            // that intent and before submitting the rename.
            before = expectedGuard.tree
        } else if let expectedGuard {
            let observed = try ContinuationGuard.observe(parent: from.fd, name: source.lastPathComponent,
                cancellation: cancellation, nativeRename: beforeSecurity, ordinarySource: ordinarySource)
            guard expectedGuard.matches(observed) else { throw guardFailure }
            before = observed.tree
        } else { before = try verifiedTree(parent: from.fd, name: source.lastPathComponent, cancellation: cancellation,
            rootURL: source, expectedQuarantines: expectedQuarantines, nativeRename: beforeSecurity,
            osManagedSecurityV1: osManagedSecurityV1,
            publicTreeRequiresEveryNode: publicProducedTreeV16?.requiresMarkOnEveryNode, ordinarySource: ordinarySource) }
        if let expectedIdentity, before.identity != expectedIdentity { throw FileOperationFailure.sourceChanged }
        if let expectedTree, !expectedTree.matches(before) { throw FileOperationFailure.sourceChanged }
        if validatePublishedMove != nil {
            guard record.snapshot.operation == "Move", before.identity.type == S_IFREG,
                  expectedGuard != nil, revalidatePublication == nil else { throw FileOperationFailure.invalidRequest }
        }
        if verifiesDirectoryAfterSync {
            guard before.identity.isDirectory, from.device == to.device, !osManagedSecurityV1 else {
                throw FileOperationFailure.invalidRequest
            }
            switch (record.snapshot.operation, privateTransferRename?.entry) {
            case ("Move", nil):
                guard expectedGuard != nil, stagedTransferSource == nil else { throw FileOperationFailure.invalidRequest }
            case ("Copy", .payload?):
                guard let stagedTransferSource, stagedTransferSource.destinationIdentity == nil,
                      stagedTransferSource.sourceIdentity.isDirectory, stagedTransferSource.sourceIdentity.device == to.device,
                      privateTransferRename?.storage.externalRegistration == nil, expectedGuard == nil, expectedTree != nil,
                      let seal = record.area(at: from.url, matching: from.identity)?.stagingProof,
                      seal.version == 2, seal.stepCount == record.steps.count, seal.payload.matches(before),
                      sealedDirectorySnapshots.map({ $0.count == seal.nodeCount }) != false else {
                    throw FileOperationFailure.invalidRequest
                }
            default: throw FileOperationFailure.invalidRequest
            }
        }
        let pinned = try pinEntry(parent: from.fd, name: source.lastPathComponent, matching: before.identity)
        defer { close(pinned) }
        if usesPreflightMoveImage || sealedDirectorySnapshots != nil {
            try from.validate(); try to.validate()
            guard try EntrySnapshot(fd: pinned) == before.identity,
                  try EntrySnapshot(parent: from.fd, name: source.lastPathComponent) == before.identity else {
                throw guardFailure
            }
            try ordinarySource?.requireEntry(parent: from.fd, name: source.lastPathComponent, relative: "", matching: before.identity)
        }
        if publicMarkRequired {
            try requireReceivedPublicQuarantine(parent: from, name: source.lastPathComponent,
                descriptor: pinned, identity: before.identity)
        }
        try requireAbsent(destination.lastPathComponent, in: to.fd)
        try record.bindPersistentVolume(in: from)
        try record.bindPersistentVolume(in: to)
        try record.appendNewLocations([source, destination])
        try record.appendStep(JournalStep(source: source, destination: destination, sourceParent: from.identity,
            destinationParent: to.identity, before: before,
            publicZIPExtractionMarkRequired: publicZIPExtractionMarkRequired,
            publicTARExtractionMarkRequired: publicTARExtractionMarkRequired))
        record.setState("mutating"); try journal.save(record)
        hooks.afterIntent?()
        try cancellation.check(); try from.validate(); try to.validate()
        if let expectedGuard {
            let observed = try ContinuationGuard.observe(parent: from.fd, name: source.lastPathComponent,
                cancellation: cancellation, nativeRename: usesPreflightMoveImage ? beforeSecurity : nil,
                ordinarySource: ordinarySource)
            guard expectedGuard.matches(observed) else { throw guardFailure }
        } else {
            guard before.matches(try verifiedTree(parent: from.fd, name: source.lastPathComponent, cancellation: cancellation,
                rootURL: source, expectedIdentities: sealedDirectorySnapshots, expectedQuarantines: expectedQuarantines,
                nativeRename: sealedDirectorySnapshots != nil ? beforeSecurity : nil,
                osManagedSecurityV1: osManagedSecurityV1,
                publicTreeRequiresEveryNode: publicProducedTreeV16?.requiresMarkOnEveryNode, ordinarySource: ordinarySource))
            else { throw FileOperationFailure.sourceChanged }
        }
        if publicMarkRequired {
            try requireReceivedPublicQuarantine(parent: from, name: source.lastPathComponent,
                descriptor: pinned, identity: before.identity)
        }
        do {
            try cancellation.beginMutation()
            try hooks.beforeExclusiveRename?(source, destination)
            // Check the already published copy after the durable retention intent.
            // Keep the source and backup namespace checks after this traversal.
            try validatePublishedMove?()
            try privateTransferRename?.requireEntry(from: from, sourceName: source.lastPathComponent, to: to,
                                                    destinationName: destination.lastPathComponent, record: record)
            if privateTransferRename?.entry.leavesStorage != true {
                try protection?.requireEntry(parent: from, name: source.lastPathComponent)
            }
            if privateTransferRename?.entry.leavesStorage != false {
                try protection?.requireEntry(parent: to, name: destination.lastPathComponent)
            }
            if ordinaryRename {
                try OrdinaryRenameAccess.requireLocalItem(in: from, name: source.lastPathComponent, matching: before.identity)
            }
            if let ordinaryCloudAccess {
                try ordinaryCloudAccess.requireTree(in: from, name: source.lastPathComponent, matching: before.identity,
                    cancellation: cancellation)
                if let stagedTransferSource { try validateTransferSource(stagedTransferSource, cloudAccess: ordinaryCloudAccess) }
                try ordinaryCloudAccess.requireDirectory(to)
            }
            if let revalidatePublication {
                try revalidatePublication()
                try from.validate(); try to.validate()
            }
            if validatePublishedMove != nil {
                try from.validate(); try to.validate()
                guard try EntrySnapshot(fd: pinned) == before.identity,
                      try EntrySnapshot(parent: from.fd, name: source.lastPathComponent) == before.identity else {
                    throw FileOperationFailure.sourceChanged
                }
            }
            hooks.beforeRename?()
            observeRenameSubmission?(true)
            do { try exclusiveRename(from: from.fd, name: source.lastPathComponent, to: to.fd, name: destination.lastPathComponent) }
            catch FileOperationFailure.conflict {
                observeRenameSubmission?(false)
                throw FileOperationFailure.conflict
            }
            hooks.afterRename?()
            func observeRenamedTree() throws -> VerifiedTree {
                try ordinaryCloudAccess?.requireDirectory(to)
                let relocatedOrdinarySource = ordinaryCloudAccess.map { OrdinaryCloudSource(root: destination, access: $0) }
                let afterSecurity = NativeRenameSecurityProjection()
                let after: VerifiedTree
                if let expectedGuard {
                    let observed = try ContinuationGuard.observe(parent: to.fd, name: destination.lastPathComponent,
                        cancellation: cancellation.draining(), nativeRename: afterSecurity, ordinarySource: relocatedOrdinarySource)
                    guard expectedGuard.matchesRelocatedIdentities(observed),
                          expectedGuard.tree.matches(observed.tree) || beforeSecurity.permitsNativeTransition(to: afterSecurity, before: before, after: observed.tree, origin: origin)
                    else { throw FileOperationFailure.recoveryUncertain }
                    after = observed.tree
                } else { after = try verifiedTree(parent: to.fd, name: destination.lastPathComponent, cancellation: cancellation.draining(),
                    rootURL: destination, expectedQuarantines: expectedQuarantines, nativeRename: afterSecurity,
                    osManagedSecurityV1: osManagedSecurityV1,
                    publicTreeRequiresEveryNode: publicProducedTreeV16?.requiresMarkOnEveryNode, ordinarySource: relocatedOrdinarySource,
                    matchingRootObject: verifiesDirectoryAfterSync && stagedTransferSource != nil ? before.identity : nil) }
                if publicMarkRequired {
                    try requireReceivedPublicQuarantine(parent: to, name: destination.lastPathComponent,
                        descriptor: pinned, identity: after.identity)
                }
                guard before.matches(after) || !osManagedSecurityV1
                    && beforeSecurity.permitsNativeTransition(to: afterSecurity, before: before, after: after, origin: origin)
                else { throw FileOperationFailure.recoveryUncertain }
                return after
            }
            let beforeSync: VerifiedTree?
            if verifiesDirectoryAfterSync {
                // Retain an immediate exact root binding. A whole-tree proof
                // follows both syncs so nested edits during sync stay visible.
                try from.validate(); try to.validate()
                let installed = try EntrySnapshot(fd: pinned)
                guard installed.sameObject(as: before.identity),
                      try EntrySnapshot(parent: to.fd, name: destination.lastPathComponent) == installed else {
                    throw FileOperationFailure.recoveryUncertain
                }
                try ordinaryCloudAccess?.requireDirectory(to)
                beforeSync = nil
            } else { beforeSync = try observeRenamedTree() }
            cancellation.progress?.transition(.syncing)
            try from.validate(); try to.validate(); try hooks.beforeSync?(destination)
            try syncDirectory(from)
            if !from.identity.sameObject(as: to.identity) { try syncDirectory(to) }
            if verifiesDirectoryAfterSync, stagedTransferSource != nil {
                cancellation.progress?.transition(.verifying)
            }
            let after = try beforeSync ?? observeRenamedTree()
            if checksSyncedDestination || verifiesDirectoryAfterSync {
                // Rebind the fully verified after-image before committing or coalescing.
                // A later path, byte or metadata change needs review of the held object.
                do {
                    try from.validate(); try to.validate()
                    guard try EntrySnapshot(fd: pinned) == after.identity,
                          try EntrySnapshot(parent: to.fd, name: destination.lastPathComponent) == after.identity else {
                        throw FileOperationFailure.recoveryUncertain
                    }
                } catch { throw FileOperationFailure.recoveryUncertain }
            }
            try record.setStepOutcome(after, at: record.steps.count - 1)
            // The next area reservation or rename intent commits this outcome
            // before the next operation touches a file. Stop and final commit
            // also flush it. Native security transitions need an immediate
            // after-image because the intent alone cannot prove their metadata.
            let canCoalesce = coalescesTransferOutcome && checksSyncedDestination && from.device == to.device && before.matches(after)
                && record.snapshot.persistentVolumes?.binding(for: from.device) != nil
            if !canCoalesce { try journal.save(record) }
        } catch {
            let known = [from.currentURL?.appendingPathComponent(source.lastPathComponent),
                         to.currentURL?.appendingPathComponent(destination.lastPathComponent), entryURL(for: pinned, matching: before.identity)].compactMap { $0 }
            try record.appendNewLocations(known)
            record.setState("needsReview"); try? journal.save(record)
            throw error
        }
    }

    /// macOS may finish adding native access metadata while the first post-Trash
    /// observation runs. Retry only unstable observations, with bounded off-main delay.
    /// Every attempt binds the same object and the final stable content/metadata guard.
    internal func verifyNativeTrashResult(_ target: URL, before: VerifiedTree, cancellation: OperationCancellation,
                                          requiresMaterialized: Bool = false, recordID: UUID? = nil,
                                          beforeFamilies: NativeTrashFamilySnapshot? = nil,
                                          ordinaryMode: NativeTrashVerificationMode = .strict,
                                          ordinaryDirectoryAdmission: NativeTrashDirectoryAdmission = .strict,
                                          verifiedRootMetadata: ((NativeTrashRootMetadataProofV4?) -> Void)? = nil,
                                          verifiedQuarantineChange: ((Bool) -> Void)? = nil) throws -> VerifiedTree {
        for attempt in 0..<3 {
            try cancellation.check()
            var checkpoint = OperationDiagnosticCheckpoint.nativeTrashReturnedParent
            var familyFinding: NativeTrashFamilyFinding?
            var rootMetadataProof: NativeTrashRootMetadataProofV4?
            do {
                let parent = try DirectoryAnchor(target.deletingLastPathComponent(), resolve: false)
                checkpoint = .nativeTrashReturnedIdentity
                guard try EntrySnapshot(parent: parent.fd, name: target.lastPathComponent).sameObject(as: before.identity) else {
                    throw FileOperationFailure.recoveryUncertain
                }
                checkpoint = .nativeTrashTreeRead
                let families = beforeFamilies.map { _ in NativeTrashFamilyCollector() }
                #if DEBUG
                let syntheticRootMetadata = hooks.nativeTrashSyntheticRootMetadata
                #else
                let syntheticRootMetadata: NativeTrashSyntheticRootMetadata? = nil
                #endif
                let candidate = try verifiedTree(parent: parent.fd, name: target.lastPathComponent,
                                                 cancellation: cancellation, beforeRootValidation: hooks.duringNativeTrashVerification,
                                                 requiresMaterialized: requiresMaterialized,
                                                 nativeTrashFamilyCollector: families,
                                                 nativeTrashSyntheticRootMetadata: syntheticRootMetadata)
                checkpoint = .nativeTrashParentValidation
                try parent.validate()
                checkpoint = .nativeTrashFingerprint
                if !before.matchesNativeTrashTransition(candidate) {
                    let afterFamilies = families?.snapshot()
                    if let beforeFamilies {
                        if let afterFamilies {
                            familyFinding = beforeFamilies.finding(comparedWith: afterFamilies,
                                before: before, returned: candidate)
                        } else {
                            familyFinding = .unavailable
                        }
                    }
                    let admittedPair = (ordinaryMode == .ordinaryRegularFilePairCandidate
                        || ordinaryMode == .ordinaryRegularFileNativeMetadata)
                        && before.identity.type == S_IFREG && candidate.identity.type == S_IFREG
                        && before.identity.sameObject(as: candidate.identity)
                        && familyFinding == .complete(nativeChanged: [.provenance],
                            osAccessAttributeChanged: true)
                    let admittedOrdinaryMetadata = ordinaryMode == .ordinaryRegularFileNativeMetadata
                        && before.identity.type == S_IFREG && candidate.identity.type == S_IFREG
                        && before.identity.sameObject(as: candidate.identity)
                        && (familyFinding == .complete(nativeChanged: [.quarantine],
                                osAccessAttributeChanged: true)
                            || familyFinding == .complete(nativeChanged: [.quarantine],
                                osAccessAttributeChanged: false))
                        && beforeFamilies.flatMap { prior in
                            afterFamilies.map { later in
                                prior.permitsBoundedRootQuarantineChange(comparedWith: later,
                                    before: before, returned: candidate)
                            }
                        } == true
                    if ordinaryMode == .retainedTextDirectoryRootNativeMetadata,
                       let beforeFamilies, let afterFamilies {
                        rootMetadataProof = beforeFamilies.rootMetadataProof(comparedWith: afterFamilies,
                            before: before, returned: candidate)
                    } else if ordinaryDirectoryAdmission == .nativeRootMetadata,
                              before.identity.isDirectory, candidate.identity.isDirectory,
                              let beforeFamilies, let afterFamilies {
                        rootMetadataProof = beforeFamilies.rootMetadataProof(comparedWith: afterFamilies,
                            before: before, returned: candidate, nativeDirectoryV12: true)
                    } else if ordinaryDirectoryAdmission == .additiveRootOnlyCandidate,
                              before.identity.isDirectory, candidate.identity.isDirectory,
                              let beforeFamilies, let afterFamilies,
                              let proof = beforeFamilies.rootMetadataProof(comparedWith: afterFamilies,
                                  before: before, returned: candidate),
                              proof.validatesAdditiveRoot(before: before, after: candidate) {
                        rootMetadataProof = proof
                    }
                    guard admittedPair || admittedOrdinaryMetadata || rootMetadataProof != nil else {
                        throw FileOperationFailure.recoveryUncertain
                    }
                } else if ordinaryDirectoryAdmission == .nativeRootMetadata,
                          before.identity.isDirectory {
                    guard let beforeFamilies, let afterFamilies = families?.snapshot(),
                          beforeFamilies.permitsExactNativeDirectoryTransition(comparedWith: afterFamilies,
                              before: before, returned: candidate) else {
                        throw FileOperationFailure.recoveryUncertain
                    }
                }
                if let verifiedQuarantineChange {
                    guard let beforeFamilies, let afterFamilies = families?.snapshot(),
                          let changed = beforeFamilies.rootQuarantineChanged(comparedWith: afterFamilies,
                              before: before, returned: candidate) else {
                        throw FileOperationFailure.recoveryUncertain
                    }
                    verifiedQuarantineChange(changed)
                }
                verifiedRootMetadata?(rootMetadataProof)
                return candidate
            } catch {
                if error as? FileOperationFailure == .sourceChanged, checkpoint != .nativeTrashReturnedParent,
                   checkpoint != .nativeTrashReturnedIdentity, attempt < 2 {
                    try cancellation.check()
                    Thread.sleep(forTimeInterval: 0.01 * Double(attempt + 1))
                    continue
                }
                // Report only the final caught boundary. Retried unstable reads
                // are not terminal failures; diagnostics never settle a move.
                cancellation.progress?.observeCaughtFailure(checkpoint, error: error, recordID: recordID,
                    nativeTrashFinding: checkpoint == .nativeTrashFingerprint ? familyFinding : nil)
                throw error
            }
        }
        throw FileOperationFailure.sourceChanged
    }

    internal func trash(_ sources: [URL], observing selection: FileOperationSelection?, cancellation: OperationCancellation,
                        guarded: GuardedTrashPolicy? = nil, ordinaryCloudAccess: OrdinaryCloudAccess? = nil) -> RecoverableOperationResult {
        #if DEBUG
        let requestedMode = hooks.nativeTrashQualificationMode ?? NativeTrashVerificationMode.ordinaryRegularFileNativeMetadata
        // The retained-text directory mode is never an ordinary Trash policy,
        // including when a DEBUG diagnostic sink collects directory families.
        let ordinaryMode: NativeTrashVerificationMode = requestedMode == .retainedTextDirectoryRootNativeMetadata
            ? .strict : requestedMode
        #else
        let ordinaryMode = NativeTrashVerificationMode.ordinaryRegularFileNativeMetadata
        #endif
        let nativeDirectoryContract = nativeTrashPolicy == .regularFilesAndDirectories
            && nativeTrashDirectoryAdmission == .strict
            && ordinaryMode == .ordinaryRegularFileNativeMetadata
        let directoryAdmission: NativeTrashDirectoryAdmission = nativeDirectoryContract
            ? .nativeRootMetadata : nativeTrashDirectoryAdmission
        var active: JournalRecord?
        var activeSession: JournalEditSession?
        var activeCheckpoint: JournalEditSession.Checkpoint?
        func remember(_ session: JournalEditSession) {
            active = session.snapshot; activeCheckpoint = session.checkpoint()
        }
        var store: OperationJournal?
        var outcomes: [FileOperationOutcome] = []
        var unconfirmedItem: Int?
        var failureStage = "source-observation"
        do {
            guard !sources.isEmpty, sources.count <= OperationJournal.maximumInputs else { throw FileOperationFailure.invalidRequest }
            try sources.forEach { try ordinaryCloudAccess?.requirePath($0.deletingLastPathComponent()) }
            let protection = try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations)
            for source in sources { try protection.requireEntry(source) }
            // Reuse the legacy batch preflight for overlap/type/access rules, but perform each
            // native Trash call through the same serial executor after its durable intent.
            cancellation.progress?.begin(.verifying, count: sources.count)
            let budget = TraversalBudget()
            let observations = try sources.map { source -> (URL, EntrySnapshot, EntrySnapshot, VerifiedTree, NativeTrashFamilySnapshot?) in
                let parent = try DirectoryAnchor(source.deletingLastPathComponent())
                let url = parent.url.appendingPathComponent(source.lastPathComponent)
                let needsBoundedProof: Bool
                if ordinaryMode.requiresRegularFilePreflight || directoryAdmission != .strict {
                    let observedIdentity = try EntrySnapshot(parent: parent.fd, name: url.lastPathComponent)
                    needsBoundedProof = ordinaryMode.requiresRegularFilePreflight && observedIdentity.type == S_IFREG
                        || directoryAdmission != .strict && observedIdentity.isDirectory
                } else { needsBoundedProof = false }
                let families: NativeTrashFamilyCollector? = needsBoundedProof || cancellation.progress != nil && FileOperationDiagnostics.hasSink
                    ? NativeTrashFamilyCollector() : nil
                let tree = try verifiedTree(url, cancellation: cancellation, budget: budget, guarded: guarded,
                                            nativeTrashFamilyCollector: families, ordinaryCloudAccess: ordinaryCloudAccess)
                return (url, tree.identity, parent.identity, tree, families?.snapshot())
            }
            for a in observations { for b in observations where a.0 != b.0 {
                guard !b.0.path.hasPrefix(a.0.path + "/"), !a.1.sameObject(as: b.1) else { throw FileOperationFailure.invalidRequest }
            } }
            guard Set(observations.map { $0.0.path }).count == observations.count else { throw FileOperationFailure.invalidRequest }
            if let selection {
                for (url, identity) in zip(selection.urls, selection.identities) {
                    guard let observation = observations.first(where: { $0.0.path == url.path }), observation.1 == identity else { throw FileOperationFailure.sourceChanged }
                }
            }
            let nativeRegularFiles = nativeTrashDirectoryAdmission == .strict
                && ordinaryMode == .ordinaryRegularFileNativeMetadata
                && observations.allSatisfy { $0.1.type == S_IFREG && $0.4 != nil }
            let nativeDirectoryJob = nativeDirectoryContract
                && observations.contains { $0.1.isDirectory }
                && observations.allSatisfy { [S_IFREG, S_IFDIR].contains($0.1.type) && $0.4 != nil }
            switch nativeTrashPolicy {
            case .regularFilesOnly:
                guard nativeRegularFiles else { throw FileOperationFailure.unsupported }
            case .regularFilesAndDirectories:
                guard nativeRegularFiles || nativeDirectoryJob else { throw FileOperationFailure.unsupported }
            case .held, .existingVerifiedPaths: break
            }
            failureStage = "journal-open"
            let journal = try OperationJournal(directory, hooks: hooks.journalHooks, cancellation: cancellation); store = journal
            try protection.historyOpened(journal.anchor)
            try journal.reserveCapacity(steps: sources.count, areas: 0, locations: sources.count * 3, trashIntents: sources.count,
                estimatedBytes: 16_384 + sources.count * 8192 + sources.reduce(0) { $0 + $1.path.utf8.count * 16 })
            let record = try directoryAdmission == .additiveRootOnlyCandidate
                ? journal.beginAdditiveRootTrashEdit()
                : nativeDirectoryJob ? journal.beginNativeDirectoryTrashEdit()
                    : nativeRegularFiles ? journal.beginNativeTrashEdit()
                    : journal.beginEdit(operation: "Move to Trash")
            activeSession = record
            for observation in observations {
                let parent = try DirectoryAnchor(observation.0.deletingLastPathComponent(), resolve: false)
                guard parent.identity.sameObject(as: observation.2) else { throw FileOperationFailure.sourceChanged }
                try record.bindPersistentVolume(in: parent)
            }
            try record.appendLocations(observations.map { $0.0 }); record.setState("mutating")
            try journal.save(record); remember(record)
            for (index, observation) in observations.enumerated() {
                let (url, identity, parentIdentity, before, beforeFamilies) = observation
                if cancellation.isCancelled {
                    outcomes += observations.dropFirst(index).map { FileOperationOutcome(source: $0.0, destination: nil, status: .notStarted, recoveryURLs: []) }
                    break
                }
                try cancellation.check()
                try record.appendTrashIntent(JournalTrashIntent(source: url, sourceParent: parentIdentity, before: before))
                try journal.save(record); remember(record)
                cancellation.progress?.begin(.retaining, source: url)
                failureStage = "native-trash-call"
                let result = legacy.execute(.trash(sources: [url]), observing: FileOperationSelection(urls: [url], identities: [identity]),
                    cancellation: cancellation.draining(), beforeMutation: {
                        try protection.requireEntry(url)
                        try guarded?.validateRoot(index)
                        if ordinaryMode.requiresRegularFilePreflight && before.identity.type == S_IFREG
                            || directoryAdmission != .strict && before.identity.isDirectory {
                            #if DEBUG
                            try self.hooks.nativeTrashBeforeSourceRecheck?()
                            let measured = self.hooks.nativeTrashPreflightMeasured
                            let meter = measured == nil ? nil : NativeTrashWalkMeter()
                            let started = DispatchTime.now().uptimeNanoseconds
                            #else
                            let meter: NativeTrashWalkMeter? = nil
                            #endif
                            let candidateDirectory = directoryAdmission != .strict && before.identity.isDirectory
                            let rewalkFamilies = candidateDirectory ? NativeTrashFamilyCollector() : nil
                            let current = try verifiedTree(url, cancellation: cancellation, guarded: guarded,
                                                           requiresMaterialized: candidateDirectory,
                                                           nativeTrashFamilyCollector: rewalkFamilies,
                                                           nativeTrashWalkMeter: meter, ordinaryCloudAccess: ordinaryCloudAccess)
                            #if DEBUG
                            if let meter, let measured {
                                let proof = meter.snapshot
                                guard proof.valid else { throw FileOperationFailure.unsupported }
                                measured(proof.entries, proof.bodyBytes,
                                         DispatchTime.now().uptimeNanoseconds - started)
                            }
                            #endif
                            guard before.matches(current) else { throw FileOperationFailure.sourceChanged }
                            if candidateDirectory {
                                guard let beforeFamilies, let rewalk = rewalkFamilies?.snapshot(),
                                      beforeFamilies.matchesPreMutationRewalk(rewalk,
                                          before: before, current: current) else {
                                    throw FileOperationFailure.sourceChanged
                                }
                            }
                        }
                        if let ordinaryCloudAccess {
                            let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
                            guard parent.identity.sameObject(as: parentIdentity) else { throw FileOperationFailure.sourceChanged }
                            try ordinaryCloudAccess.requireTree(in: parent, name: url.lastPathComponent,
                                matching: identity, cancellation: cancellation)
                        }
                    })
                guard let item = result.items.first else { throw FileOperationFailure.recoveryUncertain }
                outcomes.append(item)
                if item.status == .succeeded { unconfirmedItem = outcomes.count - 1 }
                let known = ([item.destination].compactMap { $0 } + item.recoveryURLs)
                failureStage = "record-native-result"
                try record.appendNewLocations(known)
                remember(record) // Keep the native returned location even when its durable save fails.
                try journal.save(record); remember(record)
                guard item.status == .succeeded, let destination = item.destination else { throw FileOperationFailure.recoveryUncertain }
                failureStage = "target-parent-anchor"
                let targetParent = try DirectoryAnchor(destination.deletingLastPathComponent())
                try record.bindPersistentVolume(in: targetParent)
                let target = targetParent.url.appendingPathComponent(destination.lastPathComponent)
                failureStage = "target-content-verification"
                var firstRootAddition: NativeTrashRootMetadataProofV4?
                var nativeMarkChanged: Bool?
                let after = try verifyNativeTrashResult(target, before: before, cancellation: cancellation.draining(),
                                                       requiresMaterialized: guarded != nil ||
                                                           directoryAdmission != .strict && before.identity.isDirectory,
                                                       recordID: record.id, beforeFamilies: beforeFamilies,
                                                       ordinaryMode: ordinaryMode,
                                                       ordinaryDirectoryAdmission: directoryAdmission,
                                                       verifiedRootMetadata: { firstRootAddition = $0 },
                                                       verifiedQuarantineChange: (nativeRegularFiles || nativeDirectoryJob)
                                                           && before.identity.type == S_IFREG
                                                           ? { nativeMarkChanged = $0 } : nil)
                failureStage = "source-parent-revalidation"
                let originalParent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
                guard originalParent.identity.sameObject(as: parentIdentity) else { throw FileOperationFailure.recoveryUncertain }
                try requireAbsent(url.lastPathComponent, in: originalParent.fd)
                let directoryPostSync = nativeDirectoryJob && before.identity.isDirectory
                if firstRootAddition == nil && !directoryPostSync {
                    try record.appendStep(JournalStep(source: url, destination: target, sourceParent: parentIdentity,
                                                    destinationParent: targetParent.identity, before: before, after: after,
                                                    nativeTrashMarkChanged: nativeMarkChanged))
                    try record.appendLocation(target)
                    remember(record)
                }
                failureStage = "source-parent-sync"
                if firstRootAddition != nil || directoryPostSync { try hooks.beforeSync?(target) }
                try syncDirectory(originalParent)
                failureStage = "target-parent-sync"
                try syncDirectory(targetParent)
                if firstRootAddition != nil || directoryPostSync {
                    failureStage = "target-post-sync-verification"
                    var finalRootAddition: NativeTrashRootMetadataProofV4?
                    let final = try verifyNativeTrashResult(target, before: before, cancellation: cancellation.draining(),
                        requiresMaterialized: true, recordID: record.id, beforeFamilies: beforeFamilies,
                        ordinaryMode: ordinaryMode, ordinaryDirectoryAdmission: directoryAdmission,
                        verifiedRootMetadata: { finalRootAddition = $0 })
                    guard after.matches(final), firstRootAddition == finalRootAddition else {
                        throw FileOperationFailure.sourceChanged
                    }
                    try record.appendStep(JournalStep(source: url, destination: target, sourceParent: parentIdentity,
                        destinationParent: targetParent.identity, before: before, after: final,
                        nativeTrashRootAddition: firstRootAddition,
                        nativeTrashDirectoryDescendantIdentity: nativeDirectoryJob
                            ? beforeFamilies?.directoryDescendantIdentityWitness : nil))
                    try record.appendLocation(target)
                    remember(record)
                }
                failureStage = "record-validated-result"
                try journal.save(record); remember(record)
                unconfirmedItem = nil
            }
            failureStage = "record-completion"
            record.setState("committed"); try journal.save(record); remember(record)
        } catch {
            if let unconfirmedItem {
                let item = outcomes[unconfirmedItem]
                var locations = item.recoveryURLs
                if let returned = item.destination, !locations.contains(returned) { locations.append(returned) }
                outcomes[unconfirmedItem] = FileOperationOutcome(source: item.source, destination: item.destination,
                    status: .failed(.recoveryUncertain), recoveryURLs: locations)
            }
            if let record = activeSession, let checkpoint = activeCheckpoint, let store {
                do {
                    try record.restore(checkpoint)
                    record.setState("needsReview"); record.setFailureStage(failureStage)
                    try? store.save(record); remember(record)
                } catch { /* A stale checkpoint grants no new persistence authority. */ }
            }
            outcomes.append(FileOperationOutcome(source: nil, destination: nil, status: operationStatus(error),
                recoveryURLs: active?.locations ?? [], role: .job))
            let attempted = Set(outcomes.compactMap(\.source))
            outcomes += sources.filter { !attempted.contains($0) }.map { FileOperationOutcome(source: $0, destination: nil, status: .notStarted, recoveryURLs: []) }
        }
        return RecoverableOperationResult(result: FileOperationResult(items: outcomes, cancellationRequested: cancellation.isCancelled), recordID: active?.id)
    }

    func simple(source: URL?, parent: URL, name: String, observing: FileOperationSelection?, cancellation: OperationCancellation,
                        ordinaryCloudAccess: OrdinaryCloudAccess? = nil) -> RecoverableOperationResult {
        var record: JournalRecord?
        var journal: OperationJournal?
        var edit: JournalEditSession?
        var verifiedPrivateStage: (area: DirectoryAnchor, tree: VerifiedTree, target: URL)?
        var mayHavePublished = false
        do {
            try validateName(name)
            if source != nil { try OrdinaryRenameAccess.requireLocalParentPath(parent) }
            try ordinaryCloudAccess?.requirePath(parent)
            let destination = try DirectoryAnchor(parent)
            try ordinaryCloudAccess?.requireDirectory(destination)
            let protection = try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations)
            if let source { try protection.requireEntry(source) }
            try protection.requireEntry(parent: destination, name: name)
            if let observing {
                for (url, snapshot) in zip(observing.urls, observing.identities) {
                    if url.path == destination.url.path {
                        guard snapshot.sameObject(as: destination.identity) else { throw FileOperationFailure.destinationChanged }
                    } else if let source, url.path == source.path {
                        let anchor = try DirectoryAnchor(source.deletingLastPathComponent(), resolve: false)
                        guard try EntrySnapshot(parent: anchor.fd, name: source.lastPathComponent) == snapshot else { throw FileOperationFailure.sourceChanged }
                    } else { throw FileOperationFailure.invalidRequest }
                }
            }
            try requireAbsent(name, in: destination.fd)
            let originalSource = try source.map { try EntrySnapshot(parent: destination.fd, name: $0.lastPathComponent) }
            if let source, let originalSource {
                try OrdinaryRenameAccess.requireLocalItem(in: destination, name: source.lastPathComponent, matching: originalSource)
            }
            if let source, let observing, let originalSource {
                for (url, identity) in zip(observing.urls, observing.identities) where url.path == source.path {
                    guard identity == originalSource else { throw FileOperationFailure.sourceChanged }
                }
            }
            let store = try OperationJournal(directory, hooks: hooks.journalHooks, cancellation: cancellation); journal = store
            try protection.historyOpened(store.anchor)
            try store.validateWritableCatalog()
            cancellation.progress?.begin(.planning, source: source, destination: parent.appendingPathComponent(name))
            if let source { _ = try verifiedTree(source, cancellation: cancellation) }
            try store.reserveCapacity(steps: 1, areas: source == nil ? 1 : 0, locations: 3, trashIntents: 0,
                estimatedBytes: 16_384 + parent.path.utf8.count * 16 + name.utf8.count * 8)
            try cancellation.check()
            let value = try store.beginEdit(operation: source == nil ? "New Folder" : "Rename")
            edit = value
            try store.save(value); record = value.snapshot
            let input: URL, inputParent: EntrySnapshot
            var storage: PrivateTransferStorage?
            if let source {
                input = destination.url.appendingPathComponent(source.lastPathComponent)
                inputParent = destination.identity
            }
            else {
                if prefersPrivateTransferStorage, let ordinaryCloudAccess {
                    storage = PrivateTransferStorage.prepare(for: destination, journal: store, cloud: ordinaryCloudAccess)
                }
                let stageParent = storage?.root ?? (ordinaryCloudAccess == nil ? systemReplacementStageAnchor(near: destination) : nil) ?? destination
                let area = try recoveryArea(in: stageParent, record: value, journal: store,
                                            ordinaryCloudAccess: ordinaryCloudAccess)
                try ordinaryCloudAccess?.requireDirectory(area)
                guard mkdirat(area.fd, "payload", 0o755) == 0 else { throw posixFailure() }
                input = area.url.appendingPathComponent("payload", isDirectory: true)
                inputParent = area.identity
                if storage != nil {
                    let tree = try verifiedTree(parent: area.fd, name: "payload", cancellation: cancellation)
                    let empty = try area.openDescendant(input, requiringResident: true)
                    guard tree.identity == empty.identity,
                          try GroupedCopyFilesystemEvidence.children(in: empty, cancellation: cancellation, limit: 1).isEmpty
                    else { throw FileOperationFailure.sourceChanged }
                    verifiedPrivateStage = (area, tree, destination.url.appendingPathComponent(name))
                }
            }
            try destination.validate()
            try renameStep(input, destination.url.appendingPathComponent(name), expectedIdentity: originalSource,
                expectedTree: verifiedPrivateStage?.tree,
                expectedSourceParent: inputParent, expectedDestinationParent: destination.identity,
                record: value, journal: store, cancellation: cancellation, protection: protection, ordinaryRename: source != nil,
                ordinaryCloudAccess: ordinaryCloudAccess, privateTransferRename: storage.map { .init(storage: $0, entry: .newFolder) },
                observeRenameSubmission: { mayHavePublished = $0 })
            value.setState("committed"); try store.save(value); record = value.snapshot
            return RecoverableOperationResult(result: FileOperationResult(items: [FileOperationOutcome(source: source, destination: destination.url.appendingPathComponent(name), status: .succeeded, recoveryURLs: [])], cancellationRequested: cancellation.isCancelled), recordID: value.id)
        } catch {
            let status = operationStatus(error)
            if !mayHavePublished, let verifiedPrivateStage, let journal, let edit,
               settlePrivateCreationWithoutPublication(status, at: verifiedPrivateStage.target,
                    area: verifiedPrivateStage.area, tree: verifiedPrivateStage.tree,
                    record: edit, journal: journal, cancellation: cancellation.draining()) {
                return RecoverableOperationResult(result: FileOperationResult(items: [
                    FileOperationOutcome(source: nil, destination: verifiedPrivateStage.target, status: status, recoveryURLs: [])
                ], cancellationRequested: cancellation.isCancelled), recordID: edit.id, transferIsSettled: true)
            }
            // The newest durable revision remains authoritative even if an inout operation threw.
            if let journal, let id = record?.id, let latest = try? journal.openEdit(id) {
                latest.setState("needsReview"); try? journal.save(latest); record = latest.snapshot
            }
            let outcome: FileOperationStatus = verifiedPrivateStage != nil && mayHavePublished
                && (status == .failed(.conflict) || status == .cancelled)
                ? .failed(.recoveryUncertain) : status
            return RecoverableOperationResult(result: FileOperationResult(items: [FileOperationOutcome(source: source, destination: parent.appendingPathComponent(name), status: outcome, recoveryURLs: record?.locations ?? [])], cancellationRequested: cancellation.isCancelled), recordID: record?.id)
        }
    }

    func failure(_ error: Error, sources: [URL] = [], transferIsSettled: Bool = false) -> RecoverableOperationResult {
        RecoverableOperationResult(result: FileOperationResult(items: [FileOperationOutcome(source: nil, destination: nil, status: operationStatus(error), recoveryURLs: [], role: .job)] + sources.map { FileOperationOutcome(source: $0, destination: nil, status: .notStarted, recoveryURLs: []) }, cancellationRequested: error is CancellationError),
            recordID: nil, transferIsSettled: transferIsSettled)
    }
}
