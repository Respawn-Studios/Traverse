import AppKit
import Combine
@_spi(ApplicationOwnership) import FileOperations
import LocalStorage

/// Session-only execution ownership. The value queue decides ordering; this
/// object retains observations, access and the worker until it has drained.
@MainActor
final class ApplicationTransferQueue: ObservableObject {
    @Published private(set) var revision = UUID()
    private(set) var structureRevision = UUID()
    private unowned let coordinator: ApplicationOperationCoordinator
    private var queue = SerialTransferQueue(maximumOutstandingJobs: 16)
    private var jobs: [UUID: QueuedTransferJob] = [:]
    private var preparingAdmissions: [UUID: Int] = [:]
    private var worker: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?
    private var mailbox: OperationProgressMailbox?
    private var progressState = OperationProgressState()
    private(set) var activePresentation: OperationProgressPresentation?
    private(set) var results: [QueuedTransferResult] = []
    // Stop and Recovery can hold existing waiting jobs. An explicit Pause
    // stays in effect even after those jobs are gone.
    private var releasesPauseWhenEmpty = false
    // A captured Resume applies to this pause only, even when there is no
    // Recovery result ID. New reasons to hold waiting work renew the identity.
    private(set) var pauseID: UUID?
    private struct StorageHold {
        enum Reason {
            case operationStorage
            case destination(refusalID: UUID, failure: FileOperationFailure)
        }
        let reason: Reason
        var preservesPause: Bool
    }
    private struct DestinationSpaceRefusal {
        let id: UUID
        let folder: URL
        let failure: FileOperationFailure
        let identity: TransferDirectoryIdentity?

        @MainActor func applies(to job: QueuedTransferJob) -> Bool {
            guard let identity, let candidate = job.destinationIdentity else { return folder == job.destination }
            return identity == candidate
        }
    }
    private var storageHold: StorageHold?
    private var destinationsAwaitingSpace: [DestinationSpaceRefusal] = []
    private var waitingForOperationStorage: Bool {
        if case .operationStorage = storageHold?.reason { return true }
        return false
    }
    private var nextDestinationRefusal: DestinationSpaceRefusal? {
        guard let head = state.waiting.first, head.phase == .ready, let job = jobs[head.id] else { return nil }
        return destinationsAwaitingSpace.last { $0.applies(to: job) }
    }
    private var pendingRecoveryRefreshes: [ObjectIdentifier: RecoverableFileOperations] = [:]
    private var dispatchingRecoveryRefresh: ObjectIdentifier?
    private func canClearFinishedResult(_ result: QueuedTransferResult) -> Bool {
        !result.holdsQueueForReview && result.canClear
    }
    var finishedResultIDs: Set<UUID> { Set(results.lazy.filter(canClearFinishedResult).map(\.id)) }
    func clearFinishedResults(_ shown: Set<UUID>) {
        let cleared = shown.intersection(finishedResultIDs)
        guard !cleared.isEmpty else { return }
        results.removeAll { cleared.contains($0.id) }
        for browser in coordinator.liveBrowsers {
            browser.operationHistory.clearQueuedResults(cleared)
        }
        changed()
    }
    private let maximumRetainedSources = 4_096
    #if DEBUG
    var beforeAdmissionObservationReturnsForVerification: (@MainActor (UUID) async -> Void)?
    var beforeOperationStorageForVerification: (@MainActor (UUID) async throws -> Void)?
    var progressForVerification: (@Sendable (OperationProgress) -> Void)?
    func publishProgressForVerification(_ fraction: Double, active id: UUID) -> Bool {
        guard state.active?.id == id, state.active?.stopRequested == false,
              let job = jobs[id], job.isVerification, var presentation = activePresentation,
              (0...1).contains(fraction) else { return false }
        presentation.percentage = fraction
        publishProgress(presentation, for: job)
        return true
    }
    func copyExecutionForVerification(_ id: UUID) -> (request: CopyExecutionRequest, decision: TransferExecutionDecision?)? {
        guard let job = jobs[id] else { return nil }
        return (job.copyExecution, job.executionDecision)
    }
    #endif

    init(coordinator: ApplicationOperationCoordinator) { self.coordinator = coordinator }

    var state: SerialTransferQueue.State { queue.snapshot }
    var hasOutstandingWork: Bool { state.outstandingCount > 0 }
    var hasUnfinishedWork: Bool { hasOutstandingWork || !preparingAdmissions.isEmpty || worker != nil || progressTask != nil }
    var isIdleForCopyPreview: Bool { !hasUnfinishedWork }
    var isIdleForVolumeAction: Bool { state.active == nil && preparingAdmissions.isEmpty && worker == nil && progressTask == nil }
    func volumeJobs(affecting devices: Set<Int64>) -> [DriveJobSummary] {
        var summaries = jobs.values.filter { job in
            guard let observation = job.observation else { return true }
            let observed = Set(observation.urls)
            guard observed.contains(job.destination), job.sources.allSatisfy(observed.contains) else { return true }
            return !observation.observedFileSystemIDs.isDisjoint(with: devices)
        }.map { DriveJobSummary(id: $0.id, title: $0.title, detail: $0.destination.path) }
        for id in cancelledAdmissions.keys {
            summaries.append(DriveJobSummary(id: id, title: "Finishing cancelled preparation", detail: "Waiting for its filesystem worker."))
        }
        return summaries.sorted { $0.id.uuidString < $1.id.uuidString }
    }
    var canRunExclusiveCommand: Bool {
        coordinator.copyPreviewOwner == nil && state.active == nil && (state.waiting.isEmpty || state.isPaused)
    }
    // A cancelled reservation can still hold its source list, leases and an
    // observation worker. Count it until preparation actually returns.
    private var cancelledAdmissions: [UUID: Int] {
        preparingAdmissions.filter { jobs[$0.key] == nil }
    }
    var canAdmit: Bool {
        coordinator.volumeBarrierOwner == nil && coordinator.copyPreviewOwner == nil
            && coordinator.activeOwner == nil && coordinator.preparationOwner == nil
            && state.outstandingCount + cancelledAdmissions.count < queue.maximumOutstandingJobs
    }
    var canResume: Bool {
        coordinator.copyPreviewOwner == nil && coordinator.activeOwner == nil && coordinator.preparationOwner == nil && state.active?.stopRequested != true
    }
    var canInspectResults: Bool { coordinator.copyPreviewOwner == nil && state.active == nil && coordinator.activeOwner == nil && coordinator.preparationOwner == nil }
    var canInspect: Bool { hasOutstandingWork || !results.isEmpty || storageHold != nil }
    var activeOrigin: BrowserViewController? { state.active.flatMap { jobs[$0.id]?.origin } }
    var reviewResult: QueuedTransferResult? { results.first(where: \.holdsQueueForReview) }
    var reviewResultID: UUID? { reviewResult?.id }
    var pendingChoice: QueuedTransferChoice? {
        guard let active = state.active, !active.stopRequested else { return nil }
        return jobs[active.id]?.pendingChoice
    }

    func canShowChoice(_ choice: QueuedTransferChoice) -> Bool {
        guard pendingChoice == choice, let window = jobs[choice.jobID]?.window else { return false }
        return window.isVisible || window.isMiniaturized
    }

    @discardableResult func showChoice(_ choice: QueuedTransferChoice) -> Bool {
        guard canShowChoice(choice), let window = jobs[choice.jobID]?.window else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        return true
    }

    var activeQueueHold: String? {
        let state = state
        guard state.isPaused, state.active?.stopRequested == false else { return nil }
        return reviewResult == nil ? "Pauses after current" : "Needs attention · waiting jobs held"
    }
    var pausedSummary: String {
        if let result = reviewResult {
            return "Review: \(result.title) · \(result.summary)"
        }
        switch storageHold?.reason {
        case .operationStorage: return "Operation storage unavailable. Check its location, then resume."
        case .destination(_, .quotaExceeded): return "A transfer reached this destination’s quota. Free space, then resume."
        case .destination: return "A transfer ran out of space at this destination. Free space, then resume."
        case nil: return "The queue is paused. Resume when ready."
        }
    }
    var presentation: OperationProgressPresentation? {
        if var current = activePresentation {
            if let pendingChoice {
                current = .init(phaseTitle: "Waiting for choices", summary: pendingChoice.kind.prompt,
                    sourcePath: current.sourcePath, destinationPath: current.destinationPath)
            }
            let waiting = state.waiting.count
            var notes: [String] = []
            if let activeQueueHold { notes.append(activeQueueHold) }
            else if reviewResult != nil { notes.append("Needs attention · queue paused") }
            if waiting > 0 { notes.append("\(waiting) waiting") }
            current.queueSummary = notes.isEmpty ? nil : notes.joined(separator: " · ")
            return current
        }
        guard hasOutstandingWork || reviewResultID != nil || storageHold != nil else { return nil }
        let preparing = state.waiting.first?.phase == .preparing
        let preparation = state.waiting.first.flatMap { jobs[$0.id]?.preparationStage }
        return OperationProgressPresentation(
            phaseTitle: reviewResult != nil ? "Needs attention" : (state.isPaused ? "Queue paused" : (preparing ? "Preparing" : "Waiting")),
            summary: state.isPaused ? pausedSummary
                : (preparing ? preparation?.message : nil) ?? "Waiting for this transfer's turn.",
            terminal: true, queueSummary: state.waiting.isEmpty ? nil : "\(state.waiting.count) waiting")
    }

    @discardableResult
    func enqueue(sources: [URL], destination: URL, move: Bool, title: String,
                 origin: BrowserViewController, engine: RecoverableFileOperations,
                 observation: FileOperationSelection? = nil,
                 retaining access: FileAccessLifetimes? = nil,
                 clipboard: MoveClipboardContext? = nil,
                 metadataPolicy: TransferMetadataPolicy, copyExecution: CopyExecutionRequest = .standard,
                 chooseMetadata: Bool = false,
                 duplicate: Bool = false,
                 requireVacantDestination: Bool = false,
                 validateAdmission: (@Sendable () async throws -> Void)? = nil) -> UUID? {
        guard canAdmit, !sources.isEmpty, sources.count <= 1_024,
              sources.allSatisfy({ $0.isFileURL }), destination.isFileURL,
              jobs.values.reduce(0, { $0 + $1.sources.count }) + cancelledAdmissions.values.reduce(0, +)
                + sources.count <= maximumRetainedSources else { return nil }
        guard !duplicate || (!move && clipboard == nil && !chooseMetadata && metadataPolicy == .strict
            && copyExecution == .standard && sources.allSatisfy({ $0.deletingLastPathComponent() == destination })) else { return nil }
        guard !origin.ordinaryOperationRequiresFinder(sources + [destination]) else {
            origin.status.stringValue = FileOperationFailure.cloudOperationUnsupported.userMessage
            return nil
        }
        guard (sources + [destination]).allSatisfy({ coordinator.drives.offlineVolume(containing: $0) == nil }) else {
            origin.status.stringValue = "A captured drive is unmounted or disconnected. Mount it before adding this transfer."
            return nil
        }
        let observed = Set(observation?.urls ?? [])
        let fullyObserved = observed.contains(destination) && sources.allSatisfy(observed.contains)
        guard coordinator.drives.admitNewWork(fileSystemIDs: fullyObserved ? observation?.observedFileSystemIDs : nil) else {
            origin.status.stringValue = "Eject is pending. Cancel Eject in Drives before adding work on that device."
            return nil
        }
        let id = UUID()
        guard queue.reserve(id) else { return nil }
        let job = QueuedTransferJob(id: id, sources: sources, destination: destination,
            move: move, title: title, origin: origin, engine: engine, clipboard: clipboard,
            metadataPolicy: metadataPolicy, copyExecution: move ? .standard : copyExecution, observation: observation,
            access: access, duplicate: duplicate, requireVacantDestination: requireVacantDestination)
        jobs[id] = job
        recordQueue(job, phase: .admitted, checkpoint: .queueAdmission)
        // Admission uses the independent local observation worker. The serial
        // recoverable mutation worker may be occupied by another transfer.
        let observer = origin.fileOperations
        let folderAccess = origin.folderAccess
        preparingAdmissions[id] = sources.count
        job.preparation = Task { [weak self, weak job, incomingAccess = job.access] in
            guard let self else { return }
            defer { self.preparingAdmissions.removeValue(forKey: id); self.changed() }
            guard let job, self.isWaiting(job), !Task.isCancelled else { return }
            defer { withExtendedLifetime(incomingAccess) {} }
            do {
                guard self.updatePreparation(job, stage: .access) else { return }
                let lease = await retainQueuedAccess(folderAccess, for: sources + [destination])
                defer { withExtendedLifetime(lease) {} }
                guard self.isWaiting(job), !Task.isCancelled else { return }
                job.access = FileAccessLifetimes(leases: (job.access?.leases ?? []) + lease.leases)
                if let validateAdmission {
                    try await validateAdmission()
                    guard self.isWaiting(job), !Task.isCancelled else { return }
                }
                let observed = Set(job.observation?.urls ?? [])
                let missingSources = sources.filter { !observed.contains($0) }
                if !missingSources.isEmpty {
                    guard self.updatePreparation(job, stage: .sources) else { return }
                    let sourceObservation = try await observer.observeSelection(missingSources, preventingMaterialization: true)
                    guard self.isWaiting(job), !Task.isCancelled else { return }
                    job.observation = job.observation.map { $0.combining(sourceObservation) } ?? sourceObservation
                }
                if job.observation?.urls.contains(destination) != true {
                    guard self.updatePreparation(job, stage: .destination) else { return }
                    let destinationObservation = try await observer.observeDirectory(destination, preventingMaterialization: true)
                    guard self.isWaiting(job), !Task.isCancelled else { return }
                    job.observation = job.observation.map { $0.combining(destinationObservation) } ?? destinationObservation
                    job.destinationIdentity = destinationObservation.urls.first.flatMap { destinationObservation.directoryIdentity(at: $0) }
                } else {
                    job.destinationIdentity = job.observation?.directoryIdentity(at: destination)
                }
                #if DEBUG
                if let hook = self.beforeAdmissionObservationReturnsForVerification { await hook(id) }
                #endif
                job.chooseMetadata = chooseMetadata
                guard self.isWaiting(job), !Task.isCancelled, self.queue.markReady(id) else { return }
                self.recordQueue(job, phase: .waiting, checkpoint: .queueReady)
                job.preparation = nil
                self.retireObsoleteQueueHolds()
                self.changed()
                self.startIfPossible()
            } catch {
                guard self.isWaiting(job), !Task.isCancelled else { return }
                self.failAdmission(job, error: error)
            }
        }
        // A cancellation from this first update must already own the preparation drain.
        changed()
        return id
    }

    private func updatePreparation(_ job: QueuedTransferJob, stage: QueuedTransferPreparation) -> Bool {
        job.preparationStage = stage
        recordQueue(job, phase: stage.diagnosticPhase, checkpoint: stage.checkpoint)
        changed()
        return isWaiting(job) && !Task.isCancelled
    }

    private func recordQueue(_ job: QueuedTransferJob, phase: DiagnosticPhase, checkpoint: DiagnosticCheckpoint) {
        var flags: [DiagnosticStateFlag] = []
        if state.isPaused { flags.append(.paused) }
        if state.active != nil { flags.append(.activeTransfer) }
        if coordinator.activeOwner != nil { flags.append(.exclusiveOperation) }
        if coordinator.preparationOwner != nil { flags.append(.exclusivePreparation) }
        if coordinator.volumeBarrierOwner != nil { flags.append(.volumeBarrier) }
        if coordinator.copyPreviewOwner != nil { flags.append(.copyPreview) }
        let observed = Set(job.observation?.urls ?? [])
        if job.sources.allSatisfy(observed.contains) { flags.append(.sourceObserved) }
        if observed.contains(job.destination) { flags.append(.destinationObserved) }
        if job.access != nil { flags.append(.retainedScope) }
        ApplicationDiagnostics.shared.event(.queue, phase, trace: job.diagnosticTrace, count: UInt64(job.sources.count),
            context: .init(checkpoint, flags: flags, queueDepth: state.waiting.count, preparingAdmissions: preparingAdmissions.count))
    }

    @discardableResult
    func cancelWaiting(_ id: UUID) -> Bool { cancelWaitingJobs([id]) }

    func cancelSelectedWaiting(_ ids: [UUID]) -> Bool { ids.count > 1 && cancelWaitingJobs(ids) }

    private func cancelWaitingJobs(_ ids: [UUID]) -> Bool {
        var remaining = queue
        var cancelled: [QueuedTransferJob] = []
        for id in ids {
            guard let job = jobs[id], remaining.cancelWaiting(id) else { return false }
            cancelled.append(job)
        }
        // Retire every reservation before waking the next transfer.
        queue = remaining
        for job in cancelled { jobs.removeValue(forKey: job.id) }
        for job in cancelled {
            ApplicationDiagnostics.shared.event(.queue, .cancelled, trace: job.diagnosticTrace)
            job.preparation?.cancel()
            job.preparation = nil
            job.access = nil
        }
        retireObsoleteQueueHolds()
        changed()
        startIfPossible()
        return true
    }

    func cancelAllWaiting() {
        for entry in state.waiting {
            guard queue.cancelWaiting(entry.id), let job = jobs.removeValue(forKey: entry.id) else { continue }
            job.preparation?.cancel(); job.preparation = nil; job.access = nil
        }
        retireObsoleteQueueHolds()
        changed()
        refreshPendingRecoveryHistory()
    }

    private func retireObsoleteQueueHolds() {
        defer { _ = releaseTransientPauseIfEmpty() }
        let waiting = state.waiting
        destinationsAwaitingSpace = destinationsAwaitingSpace.filter { refusal in waiting.contains { mayNeed(refusal, for: $0) } }
        guard let storageHold else { return }
        switch storageHold.reason {
        case .operationStorage:
            guard !hasOutstandingWork else { return }
        case .destination(let id, _):
            guard nextDestinationRefusal?.id != id else { return }
        }
        self.storageHold = nil
        guard reviewResultID == nil else { return }
        if storageHold.preservesPause {
            pauseID = UUID()
        } else {
            _ = queue.resume()
            pauseID = nil
        }
    }

    private func releaseTransientPauseIfEmpty() -> Bool {
        guard releasesPauseWhenEmpty, reviewResultID == nil, storageHold == nil, !hasOutstandingWork,
              queue.resume() else { return false }
        releasesPauseWhenEmpty = false
        pauseID = nil
        return true
    }

    private func mayNeed(_ refusal: DestinationSpaceRefusal, for entry: SerialTransferQueue.WaitingJob) -> Bool {
        guard let job = jobs[entry.id] else { return false }
        // A still-unobserved alias can resolve to this directory. It cannot
        // pause the queue until its preparation returns a ready job.
        return refusal.applies(to: job) || (entry.phase == .preparing && job.destinationIdentity == nil && refusal.identity != nil)
    }

    private func rememberCapacityRefusal(_ failure: FileOperationFailure, for job: QueuedTransferJob) {
        let refusal = DestinationSpaceRefusal(id: job.id, folder: job.destination, failure: failure, identity: job.destinationIdentity)
        let waiting = state.waiting
        guard waiting.contains(where: { mayNeed(refusal, for: $0) }) else { return }
        destinationsAwaitingSpace.removeAll { $0.applies(to: job) }
        // Prefer actual waiting matches when bounding provisional observations
        // from jobs that were reprioritized around a long admission.
        if destinationsAwaitingSpace.count == queue.maximumOutstandingJobs {
            let provisional = destinationsAwaitingSpace.firstIndex { candidate in
                !waiting.contains { entry in jobs[entry.id].map(candidate.applies) == true }
            }
            destinationsAwaitingSpace.remove(at: provisional ?? destinationsAwaitingSpace.startIndex)
        }
        destinationsAwaitingSpace.append(refusal)
    }

    func pause() {
        releasesPauseWhenEmpty = false
        storageHold?.preservesPause = true
        if !state.isPaused { pauseID = UUID() }
        queue.pause()
        changed()
        refreshPendingRecoveryHistory()
    }

    @discardableResult
    func moveWaiting(_ id: UUID, offset: Int, expectedOrder: [UUID]) -> Bool {
        moveWaiting([id], offset: offset, expectedOrder: expectedOrder)
    }

    @discardableResult
    func moveWaiting(_ ids: [UUID], offset: Int, expectedOrder: [UUID]) -> Bool {
        guard ids.allSatisfy({ jobs[$0] != nil }), queue.moveWaiting(ids, offset: offset, expectedOrder: expectedOrder) else { return false }
        retireObsoleteQueueHolds()
        changed(); startIfPossible(); return true
    }

    @discardableResult
    func moveWaitingToFront(_ ids: [UUID], expectedOrder: [UUID]) -> Bool {
        guard ids.allSatisfy({ jobs[$0] != nil }), queue.moveWaitingToFront(ids, expectedOrder: expectedOrder) else { return false }
        retireObsoleteQueueHolds()
        changed(); startIfPossible(); return true
    }

    @discardableResult
    func resume(expectedPauseID: UUID) -> Bool {
        guard state.isPaused, pauseID == expectedPauseID else { return false }
        return resumeCurrentPause()
    }

    #if DEBUG
    /// Generated workflows can act as a second live host synchronously.
    @discardableResult
    func resume() -> Bool { resumeCurrentPause() }
    #endif

    private func resumeCurrentPause() -> Bool {
        guard canResume, queue.resume() else { return false }
        if case .destination(let id, _) = storageHold?.reason {
            destinationsAwaitingSpace.removeAll { $0.id == id }
        }
        pauseID = nil
        for index in results.indices { results[index].requiresQueueReview = false }
        releasesPauseWhenEmpty = false
        storageHold = nil
        changed()
        startIfPossible()
        return true
    }

    @discardableResult
    func stopActive(expectedID: UUID? = nil) -> Bool {
        let current = state
        guard let active = current.active, expectedID == nil || expectedID == active.id,
              queue.requestStop(active.id) else { return false }
        if !current.isPaused { releasesPauseWhenEmpty = true }
        pauseID = UUID()
        let id = active.id
        ApplicationDiagnostics.shared.event(.queue, .draining, trace: jobs[id]?.diagnosticTrace)
        activePresentation?.stopping = true
        activePresentation?.phaseTitle = "Stopping"
        activePresentation?.summary = "Stopping: finishing the current safe step. The queue is paused."
        changed()
        jobs[id]?.prompt.cancel()
        worker?.cancel()
        return true
    }

    func hasPendingRecoveryRefresh(for engine: RecoverableFileOperations) -> Bool {
        let id = ObjectIdentifier(engine)
        return pendingRecoveryRefreshes[id] != nil || dispatchingRecoveryRefresh == id
    }

    /// An existing browser refresh also satisfies this engine's queued request.
    func takePendingRecoveryRefresh(for engine: RecoverableFileOperations) -> Bool {
        pendingRecoveryRefreshes.removeValue(forKey: ObjectIdentifier(engine)) != nil
    }

    func refreshPendingRecoveryHistory() {
        guard dispatchingRecoveryRefresh == nil else { return }
        while state.active == nil, worker == nil, state.waiting.isEmpty || state.isPaused,
              !waitingForOperationStorage, coordinator.activeOwner == nil, coordinator.preparationOwner == nil,
              coordinator.canRefreshRecoveryHistory, let entry = pendingRecoveryRefreshes.first {
            // Reading can synchronously notify observers. Retire this request
            // before dispatch so a reentrant queue callback cannot repeat it.
            dispatchingRecoveryRefresh = entry.key
            pendingRecoveryRefreshes.removeValue(forKey: entry.key)
            coordinator.refreshRecoveryHistory(for: entry.value, afterQueueCompletion: true)
            dispatchingRecoveryRefresh = nil
        }
    }

    func startIfPossible() {
        if state.active == nil, storageHold == nil, reviewResultID == nil, let refusal = nextDestinationRefusal {
            holdWaiting(for: .destination(refusalID: refusal.id, failure: refusal.failure))
            changed()
        }
        refreshPendingRecoveryHistory()
        guard coordinator.volumeBarrierOwner == nil, coordinator.copyPreviewOwner == nil, coordinator.activeOwner == nil, coordinator.preparationOwner == nil, worker == nil,
              let head = state.waiting.first, let job = jobs[head.id], let observation = job.observation,
              let id = queue.startNext() else { return }
        recordQueue(job, phase: .dispatched, checkpoint: .queueStart)
        progressState = OperationProgressState()
        activePresentation = OperationProgressPresentation(phaseTitle: "Planning", summary: job.title,
            sourcePath: job.sources.count == 1 ? job.sources.first?.path : "\(job.sources.count) captured items",
            destinationPath: job.destination.path)
        let mailbox = OperationProgressMailbox()
        self.mailbox = mailbox
        progressTask = Task { [weak self] in
            for await update in mailbox.stream {
                guard let self, self.state.active?.id == id else { break }
                if let value = self.progressState.receive(update, stopping: self.state.active?.stopRequested == true) {
                    self.publishProgress(value, for: job)
                }
            }
        }
        let diagnosticBinding = ApplicationDiagnostics.shared.operationBinding(trace: job.diagnosticTrace)
        worker = Task { [weak self] in
            guard let self else { return }
            #if DEBUG
            let verificationSink = self.progressForVerification
            let sink: @Sendable (OperationProgress) -> Void = { diagnosticBinding.receive($0.jobID); mailbox.send($0); verificationSink?($0) }
            #else
            let sink: @Sendable (OperationProgress) -> Void = { diagnosticBinding.receive($0.jobID); mailbox.send($0) }
            #endif
            var names: PrivateMoveBatch?
            var beganHistoryPreparation = false
            do {
                try Task.checkCancellation()
                if job.chooseMetadata {
                    let policy: TransferMetadataPolicy? = try await self.awaitChoice(.options, for: job) {
                        if let prompt = job.metadataPrompt { return await prompt(job.metadataPolicy) }
                        let (alert, values) = makeTransferOptionsAlert(metadata: job.metadataPolicy, conflicts: job.conflictPreferences)
                        if try await confirm(alert, for: job) {
                            let selected = values()
                            job.conflictPreferences = selected.1
                            return selected.0
                        }
                        return nil
                    }
                    guard !Task.isCancelled, let policy else { self.complete(job, outcome: self.stopped(job)); return }
                    job.metadataPolicy = policy
                }
                try Task.checkCancellation()
                self.recordQueue(job, phase: .preparing, checkpoint: .queuePlan)
                let plan = try await job.engine.prepareTransfer(sources: job.sources,
                    destinationDirectory: job.destination, move: job.move, observing: observation,
                    metadataPolicy: job.metadataPolicy, copyExecution: job.copyExecution,
                    requireVacantDestination: job.requireVacantDestination, chosenCloudRoots: job.currentCloudRoots, progress: sink)
                job.executionDecision = plan.executionDecision
                self.changed()
                if job.move, let clipboard = job.clipboard {
                    // Clipboard URLs preserve a browsed alias, while guarded
                    // engine outcomes use physical source paths. Keep the native
                    // generation/references and use only the validated plan for
                    // deciding whether that captured Move was fully consumed.
                    job.clipboard = MoveClipboardContext(changeCount: clipboard.changeCount,
                        sources: clipboard.sources, operationSources: plan.sources, revision: clipboard.revision)
                }
                var choices: [UUID: TransferConflictResolution] = [:]
                let conflictChoices = job.duplicate ? (automatic: try DuplicateChoices.resolutions(for: plan), asking: [])
                    : job.conflictPreferences.choices(for: plan.conflicts)
                choices = conflictChoices.automatic
                if !conflictChoices.asking.isEmpty {
                    guard !Task.isCancelled else { self.complete(job, outcome: self.stopped(job)); return }
                    let answer: [UUID: TransferConflictResolution]? = try await self.awaitChoice(.conflicts, for: job) {
                        if let prompt = job.conflictPrompt { return await prompt(conflictChoices.asking) }
                        let (alert, resolutions) = makeTransferConflictAlert(conflictChoices.asking)
                        return try await confirm(alert, for: job) ? resolutions() : nil
                    }
                    guard !Task.isCancelled, let answer else { self.complete(job, outcome: self.stopped(job)); return }
                    choices.merge(answer) { _, explicit in explicit }
                }
                guard !Task.isCancelled else { self.complete(job, outcome: self.stopped(job)); return }
                if plan.skipsAllInputs(resolutions: choices) {
                    let skipped = await job.engine.perform(plan, resolutions: choices,
                        chosenCloudRoots: job.currentCloudRoots, progress: sink)
                    self.complete(job, outcome: skipped)
                    return
                }
                self.recordQueue(job, phase: .preparing, checkpoint: .queueStatePreparation)
                beganHistoryPreparation = true
                #if DEBUG
                try await self.beforeOperationStorageForVerification?(job.id)
                #endif
                try await self.coordinator.prepareOperationState(for: job.engine)
                try Task.checkCancellation()
                names = await job.privateNames.prepareMoveNames(plan: plan, choices: choices, engine: job.engine)
                try Task.checkCancellation()
                self.recordQueue(job, phase: .transferring, checkpoint: .queueMutation)
                let checkedPlan = names?.plan ?? plan
                let outcome = await job.engine.perform(checkedPlan, resolutions: choices,
                    chosenCloudRoots: job.currentCloudRoots, progress: sink)
                await job.privateNames.finishMoveNames(names, engine: job.engine, result: outcome)
                // Terminal progress is presentation only. This point is reached
                // only after the serial engine has returned and drained.
                self.complete(job, outcome: outcome, plan: checkedPlan, holdingForStorage: outcome.initialJournalWriteRefused)
            } catch {
                await job.privateNames.finishMoveNames(names, engine: job.engine)
                ApplicationDiagnostics.shared.event(.queue, error is CancellationError ? .cancelled : .failed,
                    trace: job.diagnosticTrace, error: DiagnosticErrors.project(error),
                    context: .init(.queueTerminal), causes: DiagnosticErrors.causes(error))
                if Task.isCancelled || error is CancellationError {
                    self.complete(job, outcome: self.stopped(job))
                } else if let stateError = error as? StateDirectoryPreparationError {
                    job.preparationMessage = stateError.errorDescription
                    // This failure occurs during private storage preparation, before
                    // a history intent or destination mutation can be attempted.
                    let outcome = self.failed(job, error: stateError, beforeHistoryPreparation: true)
                    self.complete(job, outcome: outcome, holdingForStorage: true)
                } else {
                    self.complete(job, outcome: self.failed(job, error: error, beforeHistoryPreparation: !beganHistoryPreparation))
                }
            }
        }
        // Publish the active job only after Stop can cancel its worker.
        changed()
    }

    private func awaitChoice<Value: Sendable>(_ kind: QueuedTransferChoice.Kind, for job: QueuedTransferJob,
        _ choice: @MainActor () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        job.pendingChoice = .init(jobID: job.id, kind: kind)
        if !job.isVerification { coordinator.dock.restore() }
        changed()
        defer { job.pendingChoice = nil; changed() }
        try Task.checkCancellation()
        return try await choice()
    }

    private func confirm(_ alert: NSAlert, for job: QueuedTransferJob) async throws -> Bool {
        guard let window = job.window, job.isVerification || window.isVisible || window.isMiniaturized else {
            job.preparationMessage = "The original window closed before confirmation. No files were changed."
            return false
        }
        let response = try await job.prompt.present(alert, in: window)
        if response == .abort, !Task.isCancelled {
            job.preparationMessage = "The confirmation closed before any files were changed."
        }
        return response == .alertFirstButtonReturn
    }

    private func complete(_ job: QueuedTransferJob, outcome: RecoverableOperationResult,
                          plan: TransferPlan? = nil, holdingForStorage: Bool = false) {
        guard state.active?.id == job.id, jobs[job.id] === job else { return }
        let disposition: SerialTransferQueue.Disposition
        if !outcome.transferIsSettled && outcome.result.disposition != .succeeded { disposition = .needsReview }
        else if state.active?.stopRequested == true { disposition = .cancelled }
        else { disposition = outcome.result.disposition == .succeeded ? .succeeded : .completedWithIssues }
        let wasPaused = state.isPaused
        guard queue.finish(job.id, disposition: disposition) else { return }
        if holdingForStorage, !state.waiting.isEmpty {
            holdWaiting(for: .operationStorage)
        } else if disposition == .completedWithIssues, reviewResultID == nil {
            for item in outcome.result.items where item.role == .transfer {
                if case .failed(let failure) = item.status, failure == .outOfSpace || failure == .quotaExceeded {
                    rememberCapacityRefusal(failure, for: job)
                    break
                }
            }
        }
        mailbox?.finish(); mailbox = nil
        progressTask?.cancel(); progressTask = nil
        activePresentation = nil
        worker = nil
        coordinator.dock.restore()
        jobs.removeValue(forKey: job.id)
        job.access = nil
        let requiresReview = disposition == .needsReview
        record(job, outcome: outcome, requiresReview: requiresReview)
        if requiresReview { beginReviewPause(wasPaused: wasPaused) }
        retireObsoleteQueueHolds()
        // A settled result without a record leaves the current history read in place.
        // Any refresh already queued for a previous transfer still drains.
        if !holdingForStorage && (outcome.recordID != nil || !outcome.transferIsSettled) {
            pendingRecoveryRefreshes[ObjectIdentifier(job.engine)] = job.engine
        }
        job.clipboardState.consumeCompletedMove(job.clipboard, after: outcome.result)
        changed()
        var refreshed: BrowserViewController?
        if let origin = job.origin, origin.activeID == job.tabID, origin.sessionID == job.visitID,
           let folder = origin.location.directoryURL, origin.canApplyDirectoryRefresh {
            let destinations = outcome.result.items.compactMap { $0.status == .succeeded ? $0.destination : nil }
            let visibleDestinations = destinations.filter {
                $0.deletingLastPathComponent().path.utf8.elementsEqual(folder.path.utf8)
            }
            if !visibleDestinations.isEmpty {
                origin.saveViewState()
                origin.tabs[origin.activeIndex].state.selection = Set(visibleDestinations)
                origin.loadLocation(preservingVisibleRows: true)
                refreshed = origin
            }
        }
        var aliases: [(captured: URL, resolved: URL)] = []
        if let plan {
            aliases.append((job.destination, plan.destinationDirectory))
            if job.move {
                // Preparation retains input order and resolves each source's parent.
                aliases += zip(job.sources, plan.sources).map {
                    ($0.0.deletingLastPathComponent(), $0.1.deletingLastPathComponent())
                }
            }
        }
        coordinator.reloadLocalDirectories(affectedBy: outcome.result, includingSources: job.move, aliases: aliases, excluding: refreshed)
        presentResult(for: job)
        startIfPossible()
    }

    private func failAdmission(_ job: QueuedTransferJob, error: Error) {
        guard queue.cancelWaiting(job.id), jobs.removeValue(forKey: job.id) != nil else { return }
        job.preparation = nil
        job.access = nil
        let outcome = failed(job, error: error, beforeHistoryPreparation: true)
        let requiresReview = !outcome.transferIsSettled
        let wasPaused = state.isPaused
        record(job, outcome: outcome, requiresReview: requiresReview)
        if requiresReview {
            queue.pause()
            beginReviewPause(wasPaused: wasPaused)
        }
        retireObsoleteQueueHolds()
        changed()
        presentResult(for: job)
        startIfPossible()
    }

    private func holdWaiting(for reason: StorageHold.Reason) {
        storageHold = .init(reason: reason, preservesPause: state.isPaused)
        pauseID = UUID()
        queue.pause()
    }

    private func beginReviewPause(wasPaused: Bool) {
        pauseID = UUID()
        releasesPauseWhenEmpty = releasesPauseWhenEmpty || !wasPaused
    }

    private func record(_ job: QueuedTransferJob, outcome: RecoverableOperationResult, requiresReview: Bool) {
        recordQueue(job, phase: .finished, checkpoint: .queueTerminal)
        ApplicationDiagnostics.shared.recordOperationResult(outcome.result, trace: job.diagnosticTrace)
        job.history.setQueuedResult(outcome.result, id: job.id)
        job.history.transferIsSettled = outcome.transferIsSettled
        job.history.diagnosticTrace = job.diagnosticTrace
        job.history.continuation = outcome.continuation
        job.history.moveClipboard = job.clipboard
        job.history.recoveryRecordID = outcome.recordID
        let description = OperationResultDescription(result: outcome.result, transferIsSettled: outcome.transferIsSettled,
            operationStorageRefused: outcome.initialJournalWriteRefused)
        results.append(QueuedTransferResult(id: job.id, title: job.title, sources: job.sources,
            destination: job.destination, originDescription: job.originDescription,
            outcome: outcome, clipboard: job.clipboard, engine: job.engine, historyBoundary: job.historyBoundary,
            copyExecution: job.copyExecution, executionDecision: job.executionDecision,
            originalSummary: description.summary, canStayInFooter: description.canStayInFooter,
            preparationMessage: job.preparationMessage, diagnosticTrace: job.diagnosticTrace, requiresQueueReview: requiresReview))
        // Keep recent per-job results without retaining unbounded path arrays.
        while results.count > 16 || (results.count > 1 && results.reduce(0, { $0 + $1.outcome.result.items.count }) > 32_768) {
            let lead = reviewResultID
            guard let index = results.firstIndex(where: { $0.id != job.id && !$0.holdsQueueForReview })
                ?? results.firstIndex(where: { $0.id != job.id && $0.id != lead })
                ?? results.firstIndex(where: { $0.id != lead }) else { break }
            results.remove(at: index)
        }
    }

    private func failed(_ job: QueuedTransferJob, error: Error, beforeHistoryPreparation: Bool) -> RecoverableOperationResult {
        let failure = error as? FileOperationFailure ?? .ioFailure
        // The observation and planning workers have made no changes. A failed
        // input read belongs to this job; history uncertainty still holds the queue.
        let settled = failure.isTransferInputRefusal || (beforeHistoryPreparation && failure != .recoveryUncertain)
        return RecoverableOperationResult(result: FileOperationResult(items:
            job.sources.map { FileOperationOutcome(source: $0,
                destination: job.destination.appendingPathComponent($0.lastPathComponent), status: .notStarted, recoveryURLs: []) }
            + [FileOperationOutcome(source: nil, destination: job.destination,
                status: .failed(failure), recoveryURLs: [], role: .job)], cancellationRequested: false), recordID: nil,
            transferIsSettled: settled)
    }

    private func stopped(_ job: QueuedTransferJob) -> RecoverableOperationResult {
        RecoverableOperationResult(result: FileOperationResult(items: job.sources.map {
            FileOperationOutcome(source: $0, destination: job.destination.appendingPathComponent($0.lastPathComponent),
                status: .notStarted, recoveryURLs: [])
        }, cancellationRequested: true), recordID: nil, transferIsSettled: true)
    }

    private func isWaiting(_ job: QueuedTransferJob) -> Bool {
        jobs[job.id] === job && state.waiting.contains { $0.id == job.id }
    }

    private func presentResult(for job: QueuedTransferJob) {
        if let origin = job.origin, !origin.isBrowserSuspended {
            let sameVisit = origin.activeID == job.tabID && origin.locationVisitID == job.folderVisitID
            origin.presentQueuedTransferResult(job.id, announcingInFooter: sameVisit)
        } else if let host = (job.window as? BrowserWindow)?.workspace?.activeBrowser, !host.isBrowserSuspended {
            host.presentQueuedTransferResult(job.id, announcingInFooter: false)
        }
    }

    private func publishProgress(_ presentation: OperationProgressPresentation, for job: QueuedTransferJob) {
        activePresentation = presentation
        guard pendingChoice == nil else { return }
        coordinator.dock.update(presentation, enabled: job.settings.showsDockProgress && !job.isVerification)
        revision = UUID()
    }

    private func publishStructureChange() {
        structureRevision = UUID()
        revision = UUID()
    }

    private func changed() {
        publishStructureChange()
        coordinator.drives.workDidChange()
    }

    func continuationDidFinish(_ continuation: TransferContinuation) {
        guard !continuation.isUnclaimed,
              results.contains(where: { $0.outcome.continuation?.id == continuation.id }) else { return }
        publishStructureChange()
    }

    func reconcileHistory(_ records: [OperationRecoveryRecord], using engine: RecoverableFileOperations) {
        let settled = records.filter(\.isSettledInHistory)
        guard !settled.isEmpty else { return }
        let previousReview = reviewResultID
        var resolved: Set<UUID> = []
        for index in results.indices {
            let result = results[index]
            guard !result.transferIsSettled, result.engine === engine, let recordID = result.outcome.recordID,
                  let record = settled.first(where: { $0.id == recordID }),
                  result.historyBoundary.permits(record, using: engine) else { continue }
            results[index].resolvedInHistory = true
            resolved.insert(result.id)
        }
        guard !resolved.isEmpty else { return }
        if let previousReview, resolved.contains(previousReview) {
            // The next unresolved result becomes current. An empty queue can
            // release its temporary pause after the last review settles.
            if !releaseTransientPauseIfEmpty(), state.isPaused { pauseID = UUID() }
        }
        for browser in coordinator.liveBrowsers where browser.recoverableFileOperations === engine {
            if let displayed = browser.operationHistory.queuedResultID, resolved.contains(displayed) {
                browser.operationHistory.transferIsSettled = true
            }
        }
        changed()
    }

    func retireContinuations(afterGroupedUndo outcome: RecoverableOperationResult, using engine: RecoverableFileOperations) {
        guard let recordID = outcome.recordID, outcome.result.items.contains(where: { $0.status == .succeeded }) else { return }
        retireContinuations(using: engine) { engine.retireGroupedContinuation($0, afterUndoOf: recordID) }
    }

    func retireContinuations(afterOrdinaryUndo outcome: RecoverableOperationResult, of record: OperationRecoveryRecord,
                             using engine: RecoverableFileOperations) {
        retireContinuations(using: engine) { engine.retireOrdinaryContinuation($0, afterUndo: outcome, of: record) }
    }

    private func retireContinuations(using engine: RecoverableFileOperations, retiring retire: (TransferContinuation) -> Bool) {
        let queued = results.filter { $0.engine === engine }.compactMap(\.availableContinuation)
        let displayed = coordinator.liveBrowsers.filter { $0.recoverableFileOperations === engine }.compactMap(\.availableTransferContinuation)
        var changed = false
        for continuation in queued + displayed {
            if retire(continuation) { changed = true }
        }
        if changed { publishStructureChange() }
    }

    func waitingDescription(_ id: UUID) -> (title: String, detail: String)? {
        guard let job = jobs[id] else { return nil }
        let verb = job.move ? "Move" : "Copy"
        let item = job.sources.count == 1 ? job.sources[0].lastPathComponent : "\(job.sources.count) items"
        return ("\(verb) \(item)", job.destination.path)
    }

    func showResult(_ id: UUID, in browser: BrowserViewController) {
        guard let result = results.first(where: { $0.id == id }), !browser.isBrowserSuspended,
              canInspectResults, browser.view.window?.attachedSheet == nil else { return }
        browser.operationHistory.setQueuedResult(result.outcome.result, id: result.id)
        browser.operationHistory.transferIsSettled = result.transferIsSettled
        browser.operationHistory.diagnosticTrace = result.diagnosticTrace
        browser.lastTransferContinuation = result.engine === browser.recoverableFileOperations ? result.availableContinuation : nil
        browser.continuationMoveClipboard = result.clipboard
        browser.lastRecoveryRecordID = result.outcome.recordID
        browser.showOperationResultSheet(result.outcome.result, queuedResult: result)
    }
}

struct QueuedTransferChoice: Equatable {
    enum Kind: Equatable {
        case options, conflicts

        var prompt: String {
            switch self {
            case .options: "Choose the transfer options in the original window."
            case .conflicts: "Choose how to handle existing items in the original window."
            }
        }
    }

    let id = UUID()
    let jobID: UUID
    let kind: Kind
}

/// Preparation is observational. A slow OS/disk request remains cancellable
/// without releasing its access or admitting file changes before it drains.
private enum QueuedTransferPreparation {
    case access, sources, destination
    var diagnosticPhase: LocalStorage.DiagnosticPhase {
        switch self { case .access: .resolving; case .sources: .preparing; case .destination: .verifying }
    }
    var checkpoint: DiagnosticCheckpoint {
        switch self { case .access: .queueAccess; case .sources: .queueSources; case .destination: .queueDestination }
    }
    var message: String {
        let step: String
        switch self {
        case .access: step = "Checking selected folder access with macOS."
        case .sources: step = "Checking source files before this transfer starts."
        case .destination: step = "Checking the destination folder before this transfer starts."
        }
        return step + " If macOS or the disk is busy, you can cancel this waiting transfer from Queue."
    }
}

@MainActor
private final class QueuedTransferJob {
    let id: UUID
    let diagnosticTrace: UUID
    let sources: [URL]
    let destination: URL
    let move: Bool
    let duplicate: Bool
    let requireVacantDestination: Bool
    private let admittedCloudRoots: [URL]
    let title: String
    let originDescription: String
    weak var origin: BrowserViewController?
    weak var window: NSWindow?
    let tabID: UUID
    let visitID: UUID
    let folderVisitID: UUID
    let engine: RecoverableFileOperations
    let historyBoundary: LocalFileUndoBoundary
    let history: BrowserOperationHistory
    let clipboardState: BrowserClipboardState
    var clipboard: MoveClipboardContext?
    let settings: BrowserSettings
    let privateNames: ApplicationPrivateNames
    var conflictPreferences: TransferConflictPreferences
    let isVerification: Bool
    let conflictPrompt: (([TransferConflict]) async -> [UUID: TransferConflictResolution]?)?
    let metadataPrompt: ((TransferMetadataPolicy) async -> TransferMetadataPolicy?)?
    let prompt = TransferQueuePrompt()
    var metadataPolicy: TransferMetadataPolicy
    let copyExecution: CopyExecutionRequest
    var executionDecision: TransferExecutionDecision?
    var observation: FileOperationSelection?
    var destinationIdentity: TransferDirectoryIdentity?
    var access: FileAccessLifetimes?
    var preparation: Task<Void, Never>?
    fileprivate var preparationStage = QueuedTransferPreparation.access
    var preparationMessage: String?
    var pendingChoice: QueuedTransferChoice?
    var chooseMetadata = false
    var currentCloudRoots: [URL] { Array(Set(admittedCloudRoots + (origin?.chosenCloudRoots ?? []))) }

    init(id: UUID, sources: [URL], destination: URL, move: Bool, title: String,
         origin: BrowserViewController, engine: RecoverableFileOperations, clipboard: MoveClipboardContext?,
         metadataPolicy: TransferMetadataPolicy, copyExecution: CopyExecutionRequest,
         observation: FileOperationSelection?, access: FileAccessLifetimes?, duplicate: Bool, requireVacantDestination: Bool) {
        diagnosticTrace = ApplicationDiagnostics.shared.currentTrace ?? ApplicationDiagnostics.shared.begin(move ? .move : .copy)
        self.id = id; self.sources = sources; self.destination = destination; self.move = move; self.title = title
        self.duplicate = duplicate
        self.requireVacantDestination = requireVacantDestination
        admittedCloudRoots = origin.chosenCloudRoots
        // Paste is invoked from the destination pane. Its current folder is
        // not evidence of where the captured clipboard sources came from.
        let parents = Set(sources.map { $0.deletingLastPathComponent() })
        if parents.count == 1, let parent = parents.first {
            originDescription = parent.path == "/" ? "/" : parent.lastPathComponent
        } else { originDescription = "\(parents.count) source folders" }
        self.origin = origin; window = origin.view.window; tabID = origin.activeID; visitID = origin.sessionID
        folderVisitID = origin.locationVisitID
        self.engine = engine; history = origin.operationHistory; clipboardState = origin.clipboardState
        historyBoundary = LocalFileUndoBoundary(engine: engine)
        self.clipboard = clipboard; settings = origin.settings; isVerification = origin.isVerificationSession
        privateNames = origin.privateNames
        conflictPreferences = origin.settings.conflictPreferences
        conflictPrompt = origin.transferConflictPrompt; metadataPrompt = origin.transferMetadataPrompt
        self.metadataPolicy = metadataPolicy
        self.copyExecution = copyExecution
        self.observation = observation; self.access = access
    }
}

struct QueuedTransferResult: Identifiable {
    let id: UUID
    let title: String
    let sources: [URL]
    let destination: URL
    let originDescription: String
    let outcome: RecoverableOperationResult
    let clipboard: MoveClipboardContext?
    let engine: RecoverableFileOperations
    let historyBoundary: LocalFileUndoBoundary
    let copyExecution: CopyExecutionRequest
    let executionDecision: TransferExecutionDecision?
    let originalSummary: String
    let canStayInFooter: Bool
    var preparationMessage: String? = nil
    var diagnosticTrace: UUID? = nil
    var resolvedInHistory = false
    var requiresQueueReview = false

    var availableContinuation: TransferContinuation? {
        guard let continuation = outcome.continuation, continuation.isUnclaimed else { return nil }
        return continuation
    }

    var summary: String { resolvedInHistory ? "Resolved in History" : originalSummary }
    var transferIsSettled: Bool { outcome.transferIsSettled || resolvedInHistory }
    var holdsQueueForReview: Bool { requiresQueueReview && !transferIsSettled }
    var operationStorageRefused: Bool { outcome.initialJournalWriteRefused }
    var canClear: Bool { (canStayInFooter || resolvedInHistory) && availableContinuation == nil }

    var resultDescription: OperationResultDescription {
        .init(result: outcome.result, transferIsSettled: transferIsSettled,
              operationStorageRefused: operationStorageRefused)
    }

    var contextDescription: String {
        let source = sources.count == 1 ? sources[0].path : "\(sources.count) captured sources"
        let preparation = preparationMessage.map { "\n\($0)" } ?? ""
        return "\(title) · From \(originDescription)\(preparation)\nSource: \(source)\nDestination: \(destination.path)"
    }
}

@MainActor
private func retainQueuedAccess(_ controller: FolderAccessController, for urls: [URL]) async -> FileAccessLifetimes {
    var leases: [FolderAccessLease] = []
    for url in urls {
        guard !Task.isCancelled else { break }
        if leases.contains(where: { url.path == $0.url.path || url.path.hasPrefix($0.url.path == "/" ? "/" : $0.url.path + "/") }) { continue }
        if let lease = await controller.acquireAccess(to: url) { leases.append(lease) }
    }
    return FileAccessLifetimes(leases: leases)
}
