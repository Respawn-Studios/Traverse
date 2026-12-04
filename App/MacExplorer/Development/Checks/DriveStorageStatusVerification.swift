#if DEBUG
import AppKit
@_spi(ApplicationOwnership) import DiskImages
import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage
import ObjectiveC

/// Existing native Details owner with generated observations and held failures.
@MainActor enum DriveStorageStatusVerification {
    private enum Failure: Error { case scope, check(UInt), wait(String) }
    private static func require(_ value: Bool, _ line: UInt = #line) throws {
        if !value { throw Failure.check(line) }
    }
    private static func wait(_ stage: @autoclosure () -> String? = nil, _ condition: @MainActor () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= end, let name = stage() { throw Failure.wait(name) }
            try require(.now < end); try await Task.sleep(for: .milliseconds(10))
        }
    }
    static func run() async {
        if ProcessInfo.processInfo.arguments.contains("--offscreen") {
            await runFormatReviewOffscreen()
            return
        }
        var area: URL?, owner: ApplicationDriveDetails?, held: Reader?, healthReader: HealthReader?
        var checks: [String] = [], clips: [[String: Any]] = [], failure: UInt?, texts: [String] = []
        var failureKind: String?
        var waitStage: String?, liveFailureFacts: [String: Any] = [:]
        var actualHealth: ApplicationDriveDetails?, nativeHealth: [String: Any] = [:]
        do {
            guard let raw = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"] else { throw Failure.scope }
            let root = URL(fileURLWithPath: raw), repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let marker = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("reservation.json"))) as? [String: Any]
            try require(root.deletingLastPathComponent() == repo.appendingPathComponent(".build/traverse-development")
                && root.resolvingSymlinksInPath() == root && UUID(uuidString: root.lastPathComponent)?.uuidString == root.lastPathComponent
                && marker?["action"] as? String == "native-drive-storage-status"
                && Bundle.main.bundleIdentifier == "local.macexplorer.development")
            area = root
            let recent = Date(timeIntervalSinceReferenceDate: 50_000)
            try require([0.8, 1.01, 2.4, 2.99].allSatisfy {
                DriveHealthSummary.readingAge(recent, relativeTo: recent.addingTimeInterval($0)) == "just now"
            } && DriveHealthSummary.readingAge(recent, relativeTo: recent.addingTimeInterval(4)) != "just now")
            checks.append("One-second SMART polling keeps a stable recent label through normal scheduling jitter")
            try await verifyAPFSRequestPermission()
            checks.append("Shared APFS request permission tracks pre-submission cancellation, exact drained owner and post-submission refusal without native requests")
            let large = ProcessInfo.processInfo.arguments.contains("--large-interface")
            let record = ProcessInfo.processInfo.arguments.contains("--record-storage-status")
            let review = ProcessInfo.processInfo.arguments.contains("--review-storage-status")
            let settings = BrowserSettings(persist: false)
            settings.driveHealthLiveUpdates = false // This flow checks explicit one-shot lifetime; live sampling is exercised separately.
            settings.navigationStyle = .glass; settings.glassFileContent = true
            settings.appearance = large ? .light : .dark; settings.interfaceSize = .init(large ? 150 : 100)
            settings.motion.mode = large ? .reduced : .full; InterfacePresentation.shared.bind(settings)
            let reader = Reader(); held = reader
            var handoffs = 0
            let model = ApplicationDriveDetails(reader: reader, utilityHandoff: { handoffs += 1; return true }); owner = model
            let a = volume("Generated SSD", internalDisk: true), b = volume("Generated other drive"), c = volume("Generated unmounted media", mounted: false)
            model.show(a, settings: settings)
            try await wait { !model.isReading && model.inspection != nil }
            guard let window = model.window, let original = model.inspection else { throw Failure.scope }
            window.title = "Drive Details · generated review · storage status"
            window.setContentSize(.init(width: large ? 780 : 620, height: large ? 710 : 610)); window.center()
            checks.append("Initial Details uses only the generated verified observation; no device or external action")

            reader.arm(.unavailable); model.refresh(); try await wait { reader.isHeld }
            // Exact red: the old model clears its useful observation here.
            try require(model.inspection?.capturedAt == original.capturedAt && model.isReading
                && !model.showsInspectionFeedback && !model.observationIsStale)
            checks.append("Same-target Refresh retains the previous observation while the actual reader is held")
            for _ in 0..<5 { try await Task.sleep(for: .milliseconds(10)); try require(model.isReading) }
            try require(!visibleTexts(window).contains("Refreshing drive details…"))
            try await wait("held-detail-read-shows-progress-after-delay") {
                model.showsInspectionFeedback && visibleTexts(window).contains("Refreshing drive details…")
            }
            if record {
                let capture = try await NativeMotionRecorder.record(window: window, root: root, label: "drive-status-refresh",
                    sampling: .diagnostic(for: window)) { reader.release() }
                try JSONEncoder().encode(capture).write(to: root.appendingPathComponent("evidence/drive-status-refresh.json"), options: .withoutOverwriting)
                clips.append(["label": "drive-status-refresh", "frames": capture.frames.count, "dropped": capture.droppedEncoderFrames])
            } else { reader.release() }
            await model.drain()
            try require(model.inspection?.capturedAt == original.capturedAt && !model.notice.isEmpty && !model.isReading
                && !model.showsInspectionFeedback)
            try await wait { visibleTexts(window).joined(separator: " ").contains("Previous check") }
            reader.wrongTarget = b; model.refresh(); await model.drain()
            try require(model.inspection?.capturedAt == original.capturedAt && !model.notice.isEmpty)
            reader.wrongTarget = nil
            checks.append("Failed Refresh keeps useful facts visibly marked Previous check; failure never becomes current")

            var feedback: [Bool] = []
            let observation = model.$showsInspectionFeedback.sink { feedback.append($0) }
            model.refresh(); await model.drain(); observation.cancel()
            try require(model.inspection?.volume == a && model.inspection?.capturedAt != original.capturedAt && model.notice.isEmpty
                && feedback == [false])
            try await wait { !visibleTexts(window).joined(separator: " ").contains("Previous check") }
            checks.append("Fast retry installs new facts without showing progress or changing the previous notice before completion")

            reader.writable = nil; reader.arm(nil); model.show(b, settings: settings)
            try require(model.inspection == nil)
            try await wait { reader.isHeld }; reader.release(); await model.drain()
            try require(model.inspection?.volume == b && model.inspection?.fields.writable == nil)
            try await wait { let value = visibleTexts(window).joined(separator: " "); return value.contains("Storage status") && value.contains("Not reported") && value.contains("Not measured") }
            checks.append("A different target clears old facts; unknown media capability is not reported as writable or healthy")

            reader.writable = false; model.show(c, settings: settings); await model.drain()
            try require(model.inspection?.volume == c && reader.maximumConcurrent == 1 && handoffs == 0)
            window.title = "Drive Details · generated review · storage status"
            try await wait { let value = visibleTexts(window).joined(separator: " "); return value.contains("Not mounted") && value.contains("Read-only media") && value.contains("Not measured") }
            texts = visibleTexts(window)
            checks.append("Mount state, media capability and unmeasured hardware health remain distinct in the native view")

            if review {
                try Data("generated storage status ready".utf8).write(to: root.appendingPathComponent("state/Ready"), options: .withoutOverwriting)
                let end = ContinuousClock.now + .seconds(90)
                while window.isVisible && .now < end { try await Task.sleep(for: .milliseconds(30)) }
            }
            if model.window == nil { model.show(c, settings: settings); await model.drain() }
            let unsupported = HealthReader()
            unsupported.next = .init(outcome: .unavailable(.unsupported), childReaped: true, nativeCleanupConfirmed: true)
            model.healthCheckForVerification = { selected in await unsupported.check(selected) }
            model.checkHardwareHealth(); await model.drainHealth()
            try require(unsupported.calls == 1 && model.health == .unavailable(.unsupported) && model.healthMeasurements == nil
                && model.healthReadingSummary == nil)
            let previousFailure = model.healthNotice
            unsupported.next = .init(outcome: .unavailable(.denied), childReaped: true, nativeCleanupConfirmed: true)
            unsupported.hold = true
            model.checkHardwareHealth()
            try await wait("health-unavailable-retry-held") { unsupported.isHeld }
            try require(model.healthNotice == previousFailure && !model.healthIsStale)
            unsupported.release(); await model.drainHealth()
            try require(unsupported.calls == 2 && model.health == .unavailable(.denied) && !model.healthIsStale
                && model.healthDisplayTitle == "Access not allowed" && model.healthReadingSummary == nil
                && !model.healthNotice.contains("Live readings"))
            try await wait("health-unavailable-retry-reports-current-reason") {
                visibleTexts(window).contains("Access not allowed")
            }
            checks.append("An unavailable drive retains its explanation during retry, then shows the latest refusal without inventing a previous reading or pausing disabled Live")
            let hardware = HealthReader(); healthReader = hardware
            model.healthCheckForVerification = { selected in await hardware.check(selected) }
            model.show(a, settings: settings); await model.drain()
            window.title = "Drive Details · generated review · storage status"
            try require(model.health == nil && !model.isCheckingHealth && model.healthTitle == "Not measured")
            hardware.hold = true
            model.checkHardwareHealth()
            try await wait("health-manual-read-held") { hardware.isHeld }
            try await Task.sleep(for: .milliseconds(90))
            try require(!visibleTexts(window).contains("Checking hardware…")
                && !UIVerification.ownedAccessibilityButtons(in: window).contains { $0.name == "Stop hardware check" })
            try await wait("health-manual-slow-feedback") {
                visibleTexts(window).contains("Checking hardware…")
                    && UIVerification.ownedAccessibilityButtons(in: window).contains { $0.name == "Stop hardware check" }
            }
            if record {
                let capture = try await NativeMotionRecorder.record(window: window, root: root, label: "drive-health-readings",
                    sampling: .diagnostic(for: window)) { hardware.release() }
                try JSONEncoder().encode(capture).write(to: root.appendingPathComponent("evidence/drive-health-readings.json"), options: .withoutOverwriting)
                clips.append(["label": "drive-health-readings", "frames": capture.frames.count, "dropped": capture.droppedEncoderFrames])
            } else { hardware.release() }
            await model.drainHealth()
            try require(hardware.calls == 1 && model.health == hardware.next.outcome && !model.isCheckingHealth
                && model.healthMeasurements == hardware.next.nvmeMeasurements)
            try await wait {
                let text = visibleTexts(window).joined(separator: " ")
                return text.contains("No critical warning reported") && text.contains("37 °C")
                    && text.contains("97%") && text.contains("12%") && text.contains("Media/data errors")
            }
            let retainedHealth = model.health
            let summary = model.healthReadingSummary
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            try require(summary?.contains("SMART reading (NVMe)") == true && summary?.contains("Captured ") == true
                && summary?.contains("Temperature 37 °C") == true && summary?.contains("Spare capacity 97%") == true
                && summary?.contains("Endurance used 12%") == true && summary?.contains("Previous reading") == false
                && model.copyHealthReading(to: board) && board.string(forType: .string) == summary && hardware.calls == 1)
            model.refresh(); await model.drain()
            try require(model.health == retainedHealth && hardware.calls == 1
                && model.healthMeasurements == hardware.next.nvmeMeasurements)
            checks.append("Explicit health readings retain precise NVMe measurements and their own capture time; metadata Refresh performs no second health read")
            checks.append("A fresh manual SMART request keeps the layout still until slow feedback is needed; a held request then offers Stop")
            let childReading = hardware.next
            hardware.next = .init(outcome: childReading.outcome, transport: .serviceReply(settled: true),
                nativeCleanupConfirmed: true, nvmeMeasurements: childReading.nvmeMeasurements)
            hardware.hold = true; model.checkHardwareHealth()
            try await wait("health-refresh-keeps-the-current-reading") {
                model.healthFeedbackTitle != nil && visibleTexts(window).contains("No critical warning reported")
                    && visibleTexts(window).contains("37 °C")
                    && UIVerification.ownedAccessibilityButtons(in: window).contains { $0.name == "Stop hardware check" }
            }
            try require(!visibleTexts(window).contains("Checking hardware…") && model.health == retainedHealth)
            hardware.release(); await model.drainHealth()
            checks.append("A slow SMART refresh retains the dated heading and values while its existing control offers Stop")
            try require(!hardware.next.childReaped && hardware.next.transportSettled
                && model.healthMeasurements == childReading.nvmeMeasurements && !model.hasPendingHealthCheck
                && !model.hasUncertainHealthState && ApplicationFileActivity.gate.activeCount == 0)
            hardware.next = .init(outcome: .unavailable(.stale), transport: .serviceReply(settled: true),
                nativeCleanupConfirmed: true, nvmeMeasurements: childReading.nvmeMeasurements)
            model.checkHardwareHealth(); await model.drainHealth()
            try require(model.health == retainedHealth && model.healthMeasurements == childReading.nvmeMeasurements && model.healthIsStale
                && !model.hasPendingHealthCheck && ApplicationFileActivity.gate.activeCount == 0 && !model.healthNotice.contains("Live readings"))
            try require(model.healthReadingSummary?.contains("Previous reading") == true)
            try await wait { visibleTexts(window).contains("Previous reading") }
            checks.append("A settled service reply releases activity without child-reap evidence; a failed refresh preserves the dated previous reading")
            hardware.next = childReading
            model.checkHardwareHealth(); await model.drainHealth()
            hardware.hold = true; model.checkHardwareHealth()
            try await wait { hardware.isHeld }
            try require(model.health == retainedHealth && model.healthMeasurements == hardware.next.nvmeMeasurements)
            model.window?.close()
            try require(model.hasPendingHealthCheck && ApplicationFileActivity.gate.activeCount > 0 && model.health == nil)
            hardware.release(); await model.drainHealth()
            try require(!model.hasPendingHealthCheck && model.health == nil && model.healthMeasurements == nil && model.healthReadingSummary == nil
                && !model.copyHealthReading(to: board) && board.string(forType: .string) == summary
                && ApplicationFileActivity.gate.activeCount == 0)
            checks.append("Closing suppresses stale health publication and keeps actual work/activity owned through its return")
            let liveBaseline = hardware.calls
            hardware.hold = true
            model.healthCheckForVerification = { selected in
                let result = await hardware.check(selected)
                guard case .warning = result.outcome else { return result }
                let temperature = UInt16(304 + min(hardware.calls - liveBaseline, 6))
                return .init(outcome: .warning(kind: .nvme, rawByte: 0, capturedAt: Date()),
                    transport: result.transport, nativeCleanupConfirmed: result.nativeCleanupConfirmed,
                    nvmeMeasurements: .init(temperatureKelvin: temperature, availableSpare: 97,
                        spareThreshold: 10, percentageUsed: 12, counters: [1_000_000, 2_000_000, 500, 600, 70, 121, 2_000, 3, 0, 4]))
            }
            settings.driveHealthLiveUpdates = true
            model.show(a, settings: settings); await model.drain()
            guard let liveWindow = model.window else { throw Failure.scope }
            liveWindow.setContentSize(.init(width: large ? 780 : 620, height: large ? 710 : 610)); liveWindow.center()
            // Keyboard and accessibility actions drive this check. Keep the
            // real pointer from holding an older temperature chart sample.
            liveWindow.ignoresMouseEvents = true
            // Closing the only window can leave the app behind the controller.
            // Establish the generated window's real visibility, rather than
            // weakening the product's occlusion/non-overlap admission checks.
            liveWindow.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
            try await wait("health-live-window-visible") {
                NSApp.isActive && liveWindow.isVisible && !liveWindow.isMiniaturized && liveWindow.occlusionState.contains(.visible)
            }
            try await wait("health-live-first-read-held") { hardware.isHeld }
            try await Task.sleep(for: .milliseconds(1_100))
            try require(hardware.calls == liveBaseline + 1 && model.hasPendingHealthCheck
                && model.healthFeedbackTitle == nil && !visibleTexts(liveWindow).contains("Checking hardware…"))
            hardware.release()
            try await wait("health-live-next-sample") { hardware.calls >= liveBaseline + 2 && model.healthHistory.count >= 2 }
            let older = "Older SMART reading", newer = "Newer SMART reading", follow = "Follow latest SMART reading"
            func pressReading(_ name: String) -> Bool {
                UIVerification.ownedAccessibilityButtons(in: liveWindow).first { $0.name == name }?.accessibilityPerformPress() == true
            }
            func rowShows(_ point: DriveHealthTrendPoint?) -> Bool {
                guard let temperature = point?.temperature else { return false }
                let display = temperature.formatted(.number.precision(.fractionLength(1)))
                return visibleTexts(liveWindow).contains { $0.contains("Temperature: \(display) °C · Spare: 97%") }
            }
            if !rowShows(model.healthHistory.last) { _ = pressReading(follow) }
            try await wait("health-current-reading") { rowShows(model.healthHistory.last) }
            try require(pressReading(older))
            let firstSample = model.healthHistory.first
            try await wait("health-pinned-reading") { rowShows(firstSample) }
            try await wait("health-new-sample-while-pinned") { model.healthHistory.count >= 3 }
            try require(rowShows(firstSample))
            try require(pressReading(newer))
            try await wait("health-browse-next-reading") { rowShows(model.healthHistory.dropFirst().first) }
            try require(pressReading(follow))
            try await wait("health-follow-latest-reading") { rowShows(model.healthHistory.last) }
            checks.append("Native older, newer and latest controls keep a specific verified reading while live measurements advance")
            if let content = liveWindow.contentView,
               let scroll = UIVerification.viewTree(from: content).compactMap({ $0 as? NSScrollView }).first,
               let document = scroll.documentView,
               let control = UIVerification.ownedAccessibilityButtons(in: liveWindow).first(where: { $0.name == older }) {
                let frame = document.convert(liveWindow.convertFromScreen(control.accessibilityFrame()), from: nil)
                let chart = frame.offsetBy(dx: 0, dy: document.isFlipped ? 80 : -80).insetBy(dx: 0, dy: -115)
                document.scrollToVisible(chart)
            }
            try await UIVerification.snapshot(liveWindow, to: root.appendingPathComponent("evidence/drive-health-live.png"))
            hardware.next = .init(outcome: .unavailable(.busy), childReaped: true, nativeCleanupConfirmed: true)
            try await wait("health-live-failure-pauses") { !model.isCheckingHealth && model.healthIsStale && model.healthNotice.contains("Live readings are paused") }
            let paused = hardware.calls
            try await Task.sleep(for: .milliseconds(1_100))
            try require(hardware.calls == paused && model.healthReadingSummary?.contains("Previous reading") == true)
            hardware.next = childReading
            model.checkHardwareHealth(); await model.drainHealth()
            try require(hardware.calls >= paused + 1 && !model.healthIsStale && model.healthNotice.isEmpty)
            try await wait("health-successful-manual-retry-resumes-live") { hardware.calls >= paused + 2 && !model.isCheckingHealth }
            checks.append("A failed Live sample pauses the schedule and retains the reading; a successful manual retry resumes the already-enabled schedule")
            model.window?.orderOut(nil); await model.drainHealth()
            let hiddenCount = hardware.calls
            try await Task.sleep(for: .milliseconds(1_100))
            try require(hardware.calls == hiddenCount)
            settings.driveHealthLiveUpdates = false; model.pauseHealthMonitoring()
            model.healthCheckForVerification = { selected in await hardware.check(selected) }
            checks.append("Visible one-second live readings reuse one native owner, keep held reads visually quiet and stop admitting work while hidden")
            model.show(a, settings: settings); await model.drain()
            hardware.next = .init(outcome: .unavailable(.uncertain), childReaped: true, nativeCleanupConfirmed: false)
            model.checkHardwareHealth(); await model.drainHealth()
            try require(model.hasUncertainHealthState && !model.canCheckHealth && !model.hasPendingHealthCheck
                && ApplicationFileActivity.gate.activeCount == 0 && model.healthDisplayTitle == "Hardware check needs review"
                && model.healthReadingSummary == nil)
            checks.append("An abnormal reaped health result fences further checks while releasing only its ended process lifetime")

            reader.arm(nil); model.refresh(); try await wait { reader.isHeld }
            model.window?.close()
            var drained = false
            let task = Task { await model.drain(); drained = true }
            try await Task.sleep(for: .milliseconds(40))
            try require(!drained && model.isReading && model.window == nil && model.inspection == nil)
            reader.release(); await task.value
            try require(!model.isReading && model.inspection == nil && reader.maximumConcurrent == 1 && handoffs == 0)
            checks.append("Closing retires the window but retains and drains the actual held reader without stale publication")
            try await verifyMountedVolumeNavigation(in: root, settings: settings, details: model)
            checks.append("Compact Drives keeps all four external APFS controls readable. Format refresh waits for a real focus departure. Partition Ranges keeps keyboard navigation and the checked mount action.")
            if ProcessInfo.processInfo.arguments.contains("--sample-selected-internal-health") {
                try require(marker?["healthSamplesMaximum"] as? Int == 5)
                let backend = VolumeLifecycle.shared
                var target: ManagedVolume?
                for _ in 0..<50 {
                    target = await backend.observationsForQualification().first { $0.isInternal == true && $0.url?.path == "/" && $0.mediaID != nil }
                    if target != nil { break }
                    try await Task.sleep(for: .milliseconds(40))
                }
                guard let target else { throw Failure.scope }
                let actual = ApplicationDriveDetails(reader: backend, utilityHandoff: { false }); actualHealth = actual
                let live = BrowserSettings(persist: false); live.navigationStyle = .glass; live.appearance = .dark
                live.driveHealthLiveUpdates = true; live.driveHealthIntervalSeconds = 1
                actual.show(target, settings: live); actual.window?.title = "Drive Health · actual read-only cadence check"
                await actual.drain()
                let end = ContinuousClock.now + .seconds(20)
                while actual.healthRequestsStarted < 5 && ContinuousClock.now < end {
                    if case .unavailable = actual.health { break }
                    try await Task.sleep(for: .milliseconds(15))
                }
                live.driveHealthLiveUpdates = false; actual.pauseHealthMonitoring(); await actual.drainHealth()
                try require(actual.healthRequestsStarted > 0 && actual.healthRequestsStarted <= 5
                    && !actual.hasPendingHealthCheck && !actual.hasUncertainHealthState)
                if case .warning = actual.health { try require(actual.healthHistory.count == 5) }
                let dates = actual.healthHistory.map(\.capturedAt)
                let intervals = zip(dates.dropFirst(), dates).map { $0.timeIntervalSince($1) * 1000 }
                nativeHealth = ["requestedIntervalSeconds": 1, "requests": actual.healthRequestsStarted,
                    "successfulSamples": dates.count, "sampleIntervalsMilliseconds": intervals,
                    "actualSamplingQualified": dates.count == 5,
                    "nvmeMeasurementsAvailable": actual.healthMeasurements != nil,
                    "actualProcessDrained": !actual.hasPendingHealthCheck]
                if let window = actual.window, CGPreflightScreenCaptureAccess() {
                    try await GlassVerification.captureOwnedWindow(window, to: root.appendingPathComponent("evidence/actual-health-cadence.png"))
                }
                await actual.closeAndDrain()
                checks.append("Actual selected internal-drive cadence uses the same one-shot owner, at most five read-only requests and confirmed process cleanup; unavailable is not healthy")
            }
        } catch {
            if case let Failure.check(line) = error { failure = line; failureKind = "check" }
            else if case let Failure.wait(stage) = error {
                failure = 0; failureKind = "wait"; waitStage = stage
                if let window = owner?.window { texts = visibleTexts(window) }
                liveFailureFacts = ["appActive": NSApp.isActive, "windowVisible": owner?.window?.isVisible == true,
                    "windowMiniaturized": owner?.window?.isMiniaturized == true,
                    "windowOcclusionVisible": owner?.window?.occlusionState.contains(.visible) == true,
                    "readerEligible": owner?.healthReaderAvailable == true, "canCheckHealth": owner?.canCheckHealth == true,
                    "hasPendingHealthCheck": owner?.hasPendingHealthCheck == true,
                    "generatedReaderCalls": healthReader?.calls ?? 0, "historyCount": owner?.healthHistory.count ?? 0]
            }
            else if let motion = error as? NativeMotionRecorder.Failure { failure = 0; failureKind = "motion." + motion.rawValue }
            else { failure = 0; failureKind = "native-flow" }
        }
        held?.release(); healthReader?.release(); await owner?.closeAndDrain(); await actualHealth?.closeAndDrain()
        if let area {
            let report: [String: Any] = ["passed": failure == nil, "checks": checks, "clips": clips, "visibleTexts": texts,
                "line": failure.map { $0 as Any } ?? NSNull(), "failure": failureKind.map { $0 as Any } ?? NSNull(), "deviceActions": 0,
                "waitStage": waitStage as Any? ?? NSNull(), "liveFailureFacts": liveFailureFacts,
                "hardwareSamples": nativeHealth["successfulSamples"] ?? 0, "nativeHealth": nativeHealth,
                "externalApplications": 0, "fileBodyReads": 0, "drained": owner?.isReading != true]
            do {
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                    .write(to: area.appendingPathComponent("evidence/native-storage-status.json"), options: .withoutOverwriting)
            } catch {
                fputs("Could not write the generated drive-status report.\n", stderr)
            }
        }
        NSApp.terminate(nil)
    }

    private static func runFormatReviewOffscreen() async {
        guard let raw = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"] else { NSApp.terminate(nil); return }
        let root = URL(fileURLWithPath: raw)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let marker = try? JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("reservation.json"))) as? [String: Any]
        guard root.deletingLastPathComponent() == repo.appendingPathComponent(".build/traverse-development"), root.resolvingSymlinksInPath() == root,
              UUID(uuidString: root.lastPathComponent)?.uuidString == root.lastPathComponent,
              marker?["action"] as? String == "native-drive-storage-status",
              Bundle.main.bundleIdentifier == "local.macexplorer.development" else { NSApp.terminate(nil); return }
        var result: [String: Any] = ["passed": false, "formatReviewGeneratedOnly": true, "deviceActions": 0, "externalApplications": 0]
        var work: ApplicationDriveManagement?
        do {
            let settings = BrowserSettings(persist: false)
            settings.driveHealthLiveUpdates = false
            InterfacePresentation.shared.bind(settings)
            let mount = root.appendingPathComponent("source", isDirectory: true)
            let topology = try DriveManagementVerification.fixture(formatHeld: true, generatedMount: mount)
            let reader = DriveManagementVerification.Reader(snapshot: topology)
            defer { reader.release() }
            var handoffs = 0
            let model = ApplicationDriveManagement(reader: reader, health: ApplicationDriveDetails(reader: Reader()),
                utilityHandoff: { handoffs += 1; return handoffs == 2 })
            work = model
            model.show(settings: settings, offscreen: true, initialPage: .volumes)
            await model.drain()
            model.selectRoot(1)
            model.showFormatReview()
            guard let diskReview = model.formatReview else { throw Failure.scope }
            try require(diskReview.protection == "System storage" && diskReview.scope == "Whole device"
                && diskReview.partitionScheme == "GUID Partition Map"
                && Set(diskReview.impact.volumes.map(\.id)) == [4, 5] && diskReview.impact.graphHasGaps)
            try await wait("offscreen-format-device-sheet") { model.window?.attachedSheet?.contentView != nil }
            if let deviceSheet = model.window?.attachedSheet {
                try await UIVerification.snapshot(deviceSheet, to: root.appendingPathComponent("evidence/format-device-review.png"))
            }
            reader.arm()
            let priorReads = reader.calls
            model.continueFormatReview(diskReview)
            try await wait("format-handoff-check-in-flight") { reader.isHeld && model.isCheckingFormatReview(diskReview) }
            model.continueFormatReview(diskReview)
            try require(handoffs == 0 && reader.calls == priorReads + 1)
            reader.replace(try .init(nodes: topology.nodes.filter { $0.id != 5 }))
            reader.release(); await model.drain()
            try require(model.selectedNode == diskReview.node && !model.isCurrentFormatReview(diskReview))
            model.continueFormatReview(diskReview)
            try require(handoffs == 0)
            model.formatReview = nil
            try await wait("offscreen-format-device-sheet-dismissed") { model.window?.attachedSheet == nil }
            reader.replace(topology)
            model.refresh(); await model.drain()
            model.selectRoot(6); model.selectNode(7)
            model.showFormatReview()
            guard let review = model.formatReview, let window = model.window else { throw Failure.scope }
            try require(review.node.id == 7 && review.fileSystem == "APFS" && review.scope == "Volume"
                && review.partitionScheme == "GUID Partition Map" && handoffs == 0)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            try require(model.copyFormatIdentifier(review, to: board) && board.string(forType: .string) == review.node.deviceName)
            try await wait("offscreen-format-review-sheet") { window.attachedSheet?.contentView != nil }
            guard let sheet = window.attachedSheet else { throw Failure.scope }
            try await UIVerification.snapshot(sheet, to: root.appendingPathComponent("evidence/format-review.png"))

            reader.fail = true
            model.continueFormatReview(review)
            await model.drain()
            try require(handoffs == 0 && !model.copyFormatIdentifier(review, to: board))
            reader.fail = false
            model.refresh(); await model.drain()
            model.continueFormatReview(review)
            await model.drain()
            try require(handoffs == 1 && model.formatReview?.id == review.id && model.diskUtilityNotice == "Disk Utility could not be opened.")

            reader.arm()
            model.continueFormatReview(review)
            try await wait("format-handoff-cancel-in-flight") { reader.isHeld && model.isCheckingFormatReview(review) }
            model.dismissFormatReview(review)
            reader.release(); await model.drain()
            try require(handoffs == 1)
            try await wait("format-handoff-cancel-sheet-dismissed") { model.window?.attachedSheet == nil }
            model.showFormatReview()
            guard let current = model.formatReview else { throw Failure.scope }
            model.continueFormatReview(current)
            await model.drain()
            try require(handoffs == 2 && model.formatReview == nil && !model.showsVolumeFormat && !NativeAPFSFormatFeature.ordinaryEnabled)
            try await verifyGeneratedDiskImageProperties(root: root, settings: settings)
            try await verifyVHDXProperties(root: root, settings: settings)
            result["passed"] = true
            result["checks"] = ["The selected APFS volume review shows and copies its exact device identifier.",
                "The whole-device review lists reported child volumes, marks an incomplete map, and retires when a child changes.",
                "The explicit handoff rereads the device once. A failed observation holds review actions.",
                "Closing the sheet during that read suppresses the launch. A failed launch leaves the review open.",
                "File Properties reads generated FAT32, exFAT, NTFS, HFSX, ext4 and mapped UDIF layouts, checks matching FAT32 allocation tables, and refuses unsupported data or a replaced selection.",
                "Check Layout displays the case comparison mode from the generated HFSX catalog header.",
                "Check Layout displays the generated ext4 label, UUID and read-only flag from the checked superblock.",
                "Check Layout displays the NTFS label, version and warning from matching mapped and mirrored volume records.",
                "Copy Layout exports exact byte ranges from the checked image and retires when the selection changes.",
                "A checked hybrid shows both layouts and explains why partition gaps may overlap the ISO volume.",
                "Check Layout reads the generated QCOW2 guest with the same NTFS metadata, without attachment.",
                "Check Metadata shows fixed VHDX geometry, identifies a damaged redundant copy, and refuses an active log and conflicting region tables.",
                "Check Layout identifies the generated invalid primary GUID table and withholds the partition map."]
        } catch Failure.check(let line) { result["line"] = line }
        catch Failure.wait(let stage) { result["failureStage"] = stage }
        catch { result["failureType"] = String(describing: type(of: error)) }
        await work?.closeAndDrain()
        if let bytes = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? bytes.write(to: root.appendingPathComponent("evidence/native-storage-status.json"), options: .withoutOverwriting)
        }
        NSApp.terminate(nil)
    }

    private static func verifyGeneratedDiskImageProperties(root: URL, settings: BrowserSettings) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let image = directory.appendingPathComponent("Generated Disk Image.img")
        let fatImage = directory.appendingPathComponent("Generated FAT32 Disk Image.raw")
        let logicalImage = directory.appendingPathComponent("Generated Logical FAT32 Disk Image.raw")
        let exFATImage = directory.appendingPathComponent("Generated exFAT Disk Image.raw")
        let ext4Image = directory.appendingPathComponent("Generated ext4 Disk Image.raw")
        let ntfsImage = directory.appendingPathComponent("Generated NTFS Disk Image.raw")
        let qcowImage = directory.appendingPathComponent("Generated QCOW2 Disk Image.qcow2")
        let hfsImage = directory.appendingPathComponent("Generated Mac OS Extended Image.hfsx")
        let opticalImage = directory.appendingPathComponent("Generated Optical Disk Image.iso")
        let hybridImage = directory.appendingPathComponent("Generated Hybrid Optical Disk Image.iso")
        let wrappedImage = directory.appendingPathComponent("Generated UDIF Disk Image.dmg")
        let damagedGUID = directory.appendingPathComponent("Generated Damaged GUID Image.img")
        let conflictingFAT = directory.appendingPathComponent("Generated Conflicting FAT32 Image.img")
        let bytes = Data(count: 4_096)
        try bytes.write(to: image, options: .withoutOverwriting)
        try Self.writeGeneratedFATImage(to: fatImage, exFAT: false)
        try Self.writeGeneratedFATImage(to: logicalImage, exFAT: false, logical: true)
        try Self.writeGeneratedFATImage(to: exFATImage, exFAT: true)
        try Self.writeGeneratedFATImage(to: conflictingFAT, exFAT: false, disagreeingCopies: true)
        try Self.writeGeneratedExt4Image(to: ext4Image)
        try Self.writeGeneratedNTFSImage(to: ntfsImage)
        try Self.wrapGeneratedQCOW2Image(ntfsImage, writing: qcowImage)
        try Self.writeGeneratedHFSImage(to: hfsImage)
        try Self.writeGeneratedISOImage(to: opticalImage)
        let hybridBase = directory.appendingPathComponent("Generated Hybrid Base.img")
        try Self.writeGeneratedNTFSImage(to: hybridBase, partitioned: true)
        try Self.writeGeneratedISOImage(to: hybridImage, baseImage: Data(contentsOf: hybridBase))
        try Self.wrapGeneratedFAT32Image(fatImage, writing: wrappedImage)
        var damaged = Data(count: 16 * 512)
        damaged[450] = 0xee; damaged[454] = 1; damaged[458] = 15
        damaged[510] = 0x55; damaged[511] = 0xaa
        damaged.replaceSubrange(512..<520, with: "EFI PART".utf8)
        try damaged.write(to: damagedGUID, options: .withoutOverwriting)
        let images: Set<URL> = [image, fatImage, logicalImage, exFATImage, ext4Image, ntfsImage, qcowImage, hfsImage,
                                opticalImage, hybridImage, wrappedImage, damagedGUID, conflictingFAT]
        var entries: [URL: FileEntry] = [:]
        for try await event in LocalFileSystem().entries(in: directory) {
            if case .batch(let files) = event {
                for entry in files where images.contains(entry.url) { entries[entry.url] = entry }
            }
        }
        guard let listed = entries[image], let listedFAT32 = entries[fatImage],
              let listedLogical = entries[logicalImage],
              let listedExFAT = entries[exFATImage], let listedExt4 = entries[ext4Image],
              let listedNTFS = entries[ntfsImage], let listedQCOW = entries[qcowImage], let listedHFS = entries[hfsImage],
              let listedISO = entries[opticalImage], let listedHybrid = entries[hybridImage],
              let listedUDIF = entries[wrappedImage], let listedDamaged = entries[damagedGUID],
              let listedConflict = entries[conflictingFAT] else { throw Failure.scope }
        var copiedLayout: String?
        let properties = FilePropertiesWindowController(settings: settings, copyText: { copiedLayout = $0 }, copyPaths: { _ in })
        guard let window = properties.window else { throw Failure.scope }
        defer { window.close() }
        properties.show(urls: [image], diskImage: .init(entry: listed, excludedCloudRoots: []))
        window.setFrameOrigin(.init(x: -12000, y: -12000))
        try await wait("disk-image-properties") { properties.model.selectedObservation?.url == image && !properties.model.isLoading }
        guard let source = properties.model.diskImageSource else { throw Failure.scope }
        try await UIVerification.snapshot(window, to: root.appendingPathComponent("evidence/disk-image-properties.png"))
        do {
            _ = try await properties.model.readDiskImage(source)
            throw Failure.scope
        } catch RawDiskImageLayout.Failure.unsupported {}
        try FileManager.default.moveItem(at: image, to: directory.appendingPathComponent("Previous Disk Image.img"))
        try bytes.write(to: image, options: .withoutOverwriting)
        if let modified = listed.modifiedAt {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: image.path)
        }
        do {
            _ = try await properties.model.readDiskImage(source)
            throw Failure.scope
        } catch RawDiskImageLayout.Failure.changed {}

        properties.show(urls: [fatImage], diskImage: .init(entry: listedFAT32, excludedCloudRoots: []))
        try await wait("fat32-image-properties") { properties.model.selectedObservation?.url == fatImage && !properties.model.isLoading }
        guard let fatSource = properties.model.diskImageSource else { throw Failure.scope }
        let layout = try await properties.model.readDiskImage(fatSource)
        let expectedFree: UInt64 = (70_000 - 32 - 1_200 - 2) * 512
        try require(layout.scheme == .masterBootRecord && layout.logicalSectorBytes == 512 && layout.partitions.count == 1
            && layout.partitions[0].fat32BootRecord?.clusterBytes == 512
            && layout.partitions[0].fat32BootRecord?.capacity == 70_000 * 512
            && layout.partitions[0].fat32BootRecord?.allocation?.freeBytes == expectedFree
            && layout.partitions[0].fat32BootRecord?.allocation?.badClusters == 1
            && layout.partitions[0].fat32BootRecord?.allocation?.checkedMirror == true)
        func button(_ name: String) -> UIVerification.OwnedAccessibilityControl? {
            UIVerification.ownedAccessibilityButtons(in: window).first { $0.name == name }
        }
        try require(button("Copy Layout") == nil)
        try await wait("fat32-check-layout-button") { button("Check Layout") != nil }
        try require(button("Check Layout")?.accessibilityPerformPress() == true)
        try await wait("fat32-copy-layout-button") { button("Copy Layout") != nil }
        try require(button("Copy Layout")?.accessibilityPerformPress() == true)
        let partition = layout.partitions[0].bytes
        let partitionLine = "Partition 1 · FAT32: \(partition.lowerBound) to before \(partition.upperBound)"
        try await wait("fat32-copy-layout-text") {
            copiedLayout?.contains("Logical sector: 512 bytes") == true
                && copiedLayout?.contains(partitionLine) == true
                && copiedLayout?.contains("Unallocated in primary MBR") == true
                && copiedLayout?.contains(directory.path) == false
        }
        properties.show(urls: [logicalImage], diskImage: .init(entry: listedLogical, excludedCloudRoots: []))
        try await wait("logical-image-properties") {
            properties.model.selectedObservation?.url == logicalImage && !properties.model.isLoading
        }
        guard let logicalSource = properties.model.diskImageSource else { throw Failure.scope }
        try await wait("old-layout-copy-retired") { button("Copy Layout") == nil }
        let logical = try await properties.model.readDiskImage(logicalSource)
        try require(logical.scheme == .masterBootRecord && logical.logicalSectorBytes == 512
            && logical.partitions.map(\.id) == [5] && !logical.hasUnverifiedExtendedPartition
            && logical.partitions[0].fat32BootRecord == layout.partitions[0].fat32BootRecord)
        let extendedRange: Range<UInt64> = (16 * 512)..<(70_032 * 512)
        try require(logical.extendedMBRContainer?.primarySlot == 1 && logical.extendedMBRContainer?.bytes == extendedRange
            && logical.extendedMBROutsideUnallocatedRanges == [512..<extendedRange.lowerBound])
        copiedLayout = nil
        try await wait("logical-image-check-layout-button") { button("Check Layout") != nil }
        try require(button("Check Layout")?.accessibilityPerformPress() == true)
        try await wait("logical-image-extended-container") {
            visibleTexts(window).joined(separator: " ").contains("Extended MBR container") && button("Copy Layout") != nil
        }
        try require(button("Copy Layout")?.accessibilityPerformPress() == true)
        try await wait("logical-image-copy-extended-container") {
            copiedLayout?.contains("Extended MBR container in primary slot 1 · 8192 to before 35856384") == true
                && copiedLayout?.contains("Unallocated outside MBR primary entries\n  512 to before 8192 (7680 bytes)") == true
                && copiedLayout?.contains("8192 to before 16384") == false
        }
        properties.show(urls: [exFATImage], diskImage: .init(entry: listedExFAT, excludedCloudRoots: []))
        try await wait("exfat-image-properties") { properties.model.selectedObservation?.url == exFATImage && !properties.model.isLoading }
        guard let exFATSource = properties.model.diskImageSource else { throw Failure.scope }
        let exFAT = try await properties.model.readDiskImage(exFATSource)
        try require(exFAT.scheme == .masterBootRecord && exFAT.logicalSectorBytes == 512 && exFAT.partitions.count == 1
            && exFAT.partitions[0].exFATBootRecord?.clusterBytes == 2_048
            && exFAT.partitions[0].exFATBootRecord?.capacity == 4_096 * 512
            && exFAT.partitions[0].exFATBootRecord?.markedDirty == true
            && exFAT.partitions[0].exFATBootRecord?.reportsMediaFailure == true)
        properties.show(urls: [wrappedImage], diskImage: .init(entry: listedUDIF, excludedCloudRoots: []))
        try await wait("udif-image-properties") { properties.model.selectedObservation?.url == wrappedImage && !properties.model.isLoading }
        guard let wrapped = properties.model.diskImageSource else { throw Failure.scope }
        let inner = try await properties.model.readDiskImage(wrapped)
        try require(inner.imageFormat == .udif && inner.byteCount == 70_032 * 512 && inner.partitions == layout.partitions)

        properties.show(urls: [ext4Image], diskImage: .init(entry: listedExt4, excludedCloudRoots: []))
        try await wait("ext4-image-properties") { properties.model.selectedObservation?.url == ext4Image && !properties.model.isLoading }
        guard let ext4Source = properties.model.diskImageSource else { throw Failure.scope }
        let ext4 = try await properties.model.readDiskImage(ext4Source)
        let ext4UUID = "01020304-0506-0708-090A-0B0C0D0E0F10"
        try require(ext4.scheme == .volumeOnly && ext4.logicalSectorBytes == nil && ext4.partitions.first?.kind == .ext4
            && ext4.partitions.first?.ext4Superblock?.blockBytes == 4_096
            && ext4.partitions.first?.ext4Superblock?.capacity == 16 << 20
            && ext4.partitions.first?.ext4Superblock?.reportedFreeBytes == 2_997 * 4_096
            && ext4.partitions.first?.ext4Superblock?.reportsJournal == true
            && ext4.partitions.first?.ext4Superblock?.volumeLabel == "Generated ext4"
            && ext4.partitions.first?.ext4Superblock?.uuid?.uuidString == ext4UUID
            && ext4.partitions.first?.ext4Superblock?.markedReadOnly == true)
        func layoutButton() -> UIVerification.OwnedAccessibilityControl? {
            button("Check Layout")
        }
        try await wait("ext4-check-layout-button") { layoutButton() != nil }
        try require(layoutButton()?.accessibilityPerformPress() == true)
        try await wait("ext4-check-layout-facts") {
            let texts = visibleTexts(window).joined(separator: " ")
            return texts.contains("Volume label Generated ext4") && texts.contains(ext4UUID)
                && texts.contains("Superblock marks the volume read-only")
        }
        try await UIVerification.snapshot(window, to: root.appendingPathComponent("evidence/ext4-checked-properties.png"))
        properties.show(urls: [ntfsImage], diskImage: .init(entry: listedNTFS, excludedCloudRoots: []))
        try await wait("ntfs-image-properties") { properties.model.selectedObservation?.url == ntfsImage && !properties.model.isLoading }
        guard let ntfsSource = properties.model.diskImageSource else { throw Failure.scope }
        let ntfs = try await properties.model.readDiskImage(ntfsSource)
        try require(ntfs.scheme == .volumeOnly && ntfs.logicalSectorBytes == 512 && ntfs.partitions.first?.kind == .ntfs
            && ntfs.partitions.first?.ntfsBootRecord?.clusterBytes == 4_096
            && ntfs.partitions.first?.ntfsBootRecord?.fileRecordBytes == 1_024
            && ntfs.partitions.first?.ntfsBootRecord?.indexRecordBytes == 4_096
            && ntfs.partitions.first?.ntfsBootRecord?.volumeMetadata?.label == "Generated NTFS"
            && ntfs.partitions.first?.ntfsBootRecord?.volumeMetadata?.markedDirty == true)
        try await wait("ntfs-check-layout-button") { layoutButton() != nil }
        try require(layoutButton()?.accessibilityPerformPress() == true)
        try await wait("ntfs-check-layout-facts") {
            let texts = visibleTexts(window).joined(separator: " ")
            return texts.contains("Volume label Generated NTFS") && texts.contains("NTFS 3.1")
                && texts.contains("NTFS volume is marked dirty")
        }
        try await UIVerification.snapshot(window, to: root.appendingPathComponent("evidence/ntfs-checked-properties.png"))

        properties.show(urls: [qcowImage], diskImage: .init(entry: listedQCOW, excludedCloudRoots: []))
        try await wait("qcow2-image-properties") { properties.model.selectedObservation?.url == qcowImage && !properties.model.isLoading }
        guard let qcowSource = properties.model.diskImageSource else { throw Failure.scope }
        let qcow = try await properties.model.readDiskImage(qcowSource)
        try require(qcow.imageFormat == .qcow2 && qcow.scheme == ntfs.scheme && qcow.byteCount == ntfs.byteCount
            && qcow.partitions == ntfs.partitions && RawDiskImageLayout.supportsPartitionCopy(listedQCOW))
        do {
            _ = try await RawDiskImageLayout.inspectPartitionCopy(listedQCOW, excluding: [])
            throw Failure.scope
        } catch RawDiskImageLayout.Failure.unsupported {}
        try await wait("qcow2-check-layout-button") { layoutButton() != nil }
        try require(layoutButton()?.accessibilityPerformPress() == true)
        try await wait("qcow2-check-layout-facts") {
            let texts = visibleTexts(window).joined(separator: " ")
            return texts.contains("QCOW2 disk image") && texts.contains("virtual capacity") && texts.contains("Volume label Generated NTFS")
        }
        try await UIVerification.snapshot(window, to: root.appendingPathComponent("evidence/qcow2-checked-properties.png"))

        properties.show(urls: [hfsImage], diskImage: .init(entry: listedHFS, excludedCloudRoots: []))
        try await wait("hfs-image-properties") { properties.model.selectedObservation?.url == hfsImage && !properties.model.isLoading }
        guard let hfsSource = properties.model.diskImageSource else { throw Failure.scope }
        let hfs = try await properties.model.readDiskImage(hfsSource)
        try require(hfs.scheme == .volumeOnly && hfs.logicalSectorBytes == nil && hfs.partitions.count == 1
            && hfs.partitions.first?.hfsVolumeHeader?.format == .hfsX
            && hfs.partitions.first?.hfsVolumeHeader?.capacity == 128 * 4_096
            && hfs.partitions.first?.hfsVolumeHeader?.reportedFreeBytes == 120 * 4_096
            && hfs.partitions.first?.hfsVolumeHeader?.catalogComparison == .caseSensitive)
        try await wait("hfsx-check-layout-button") { layoutButton() != nil }
        try require(layoutButton()?.accessibilityPerformPress() == true)
        try await wait("hfsx-case-comparison") {
            let texts = visibleTexts(window).joined(separator: " ")
            return texts.contains("Catalog names") && texts.contains("Case-sensitive")
        }
        try await UIVerification.snapshot(window, to: root.appendingPathComponent("evidence/hfsx-checked-properties.png"))

        properties.show(urls: [opticalImage], diskImage: .init(entry: listedISO, excludedCloudRoots: []))
        try await wait("iso-image-properties") { properties.model.selectedObservation?.url == opticalImage && !properties.model.isLoading }
        guard let opticalSource = properties.model.diskImageSource else { throw Failure.scope }
        let optical = try await properties.model.readDiskImage(opticalSource)
        try require(optical.scheme == .opticalDisc && optical.partitions.isEmpty && !optical.hasUnverifiedEmbeddedMap
            && optical.opticalVolume?.name == "TRAVERSE_DISC" && optical.opticalVolume?.blockBytes == 2_048
            && optical.opticalVolume?.capacity == 32 * 2_048)

        properties.show(urls: [hybridImage], diskImage: .init(entry: listedHybrid, excludedCloudRoots: []))
        try await wait("hybrid-image-properties") {
            properties.model.selectedObservation?.url == hybridImage && !properties.model.isLoading && layoutButton() != nil
        }
        guard let hybridSource = properties.model.diskImageSource else { throw Failure.scope }
        let hybrid = try await properties.model.readDiskImage(hybridSource)
        let hybridExtent: Range<UInt64> = (1 << 20)..<(3 << 20)
        try require(hybrid.scheme == .masterBootRecord && !hybrid.hasUnverifiedEmbeddedMap
            && hybrid.partitions.map(\.bytes) == [hybridExtent]
            && hybrid.opticalVolume?.capacity == hybridExtent.upperBound
            && hybrid.primaryMBRUnallocatedRanges == [512..<hybridExtent.lowerBound])
        try require(layoutButton()?.accessibilityPerformPress() == true)
        let opticalGapNote = "Areas outside the checked partitions can overlap the ISO 9660 volume."
        try await wait("hybrid-layout-partition-and-optical-facts") {
            visibleTexts(window).joined(separator: " ").contains(opticalGapNote) && button("Copy Layout") != nil
        }
        try require(button("Unallocated in primary MBR") == nil)
        copiedLayout = nil
        try require(button("Copy Layout")?.accessibilityPerformPress() == true)
        try await wait("hybrid-copy-layout-distinguishes-the-volume-and-partition") {
            copiedLayout?.contains("ISO 9660: 3145728 bytes") == true
                && copiedLayout?.contains("Partition 1 · Microsoft Basic Data: 1048576 to before 3145728") == true
                && copiedLayout?.contains(opticalGapNote) == true
                && copiedLayout?.contains("Unallocated") == false
        }

        properties.show(urls: [damagedGUID], diskImage: .init(entry: listedDamaged, excludedCloudRoots: []))
        try await wait("damaged-guid-check-layout-button") {
            properties.model.selectedObservation?.url == damagedGUID && !properties.model.isLoading && layoutButton() != nil
        }
        try require(layoutButton()?.accessibilityPerformPress() == true)
        try await wait("damaged-guid-primary-table-notice") {
            visibleTexts(window).joined(separator: " ").contains("The primary GUID partition table couldn’t be verified.")
        }
        try require(!UIVerification.ownedAccessibilityButtons(in: window).contains { $0.name.hasPrefix("Partition ") })

        properties.show(urls: [conflictingFAT], diskImage: .init(entry: listedConflict, excludedCloudRoots: []))
        try await wait("conflicting-fat-check-layout-button") {
            properties.model.selectedObservation?.url == conflictingFAT && !properties.model.isLoading && layoutButton() != nil
        }
        try require(layoutButton()?.accessibilityPerformPress() == true)
        try await wait("conflicting-fat-allocation-notice") {
            let texts = visibleTexts(window).joined(separator: " ")
            return texts.contains("FAT32 clusters of 512 bytes") && texts.contains("The FAT copies disagree")
        }
    }

    private static func verifyVHDXProperties(root: URL, settings: BrowserSettings) async throws {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let variants = ["fixed", "degraded", "pending", "conflict"]
        let names = Set(variants.map { "Generated \($0) VHDX.vhdx" })
        var entries: [String: FileEntry] = [:]
        for try await event in LocalFileSystem().entries(in: directory) {
            if case .batch(let files) = event {
                for entry in files where names.contains(entry.name) { entries[entry.name] = entry }
            }
        }
        let properties = FilePropertiesWindowController(settings: settings, copyPaths: { _ in })
        guard let window = properties.window else { throw Failure.scope }
        defer { window.close() }
        func show(_ variant: String) async throws -> FilePropertiesModel.DiskImageSource {
            guard let row = entries["Generated \(variant) VHDX.vhdx"] else { throw Failure.scope }
            try require(VHDXDiskImage.supports(row))
            properties.show(urls: [row.url], diskImage: .init(entry: row, excludedCloudRoots: []))
            window.setFrameOrigin(.init(x: -12000, y: -12000))
            try await wait("properties-vhdx-\(variant)") { properties.model.selectedObservation?.url == row.url && !properties.model.isLoading }
            guard let source = properties.model.diskImageSource, source.isVHDX else { throw Failure.scope }
            return source
        }
        func checkButton() -> UIVerification.OwnedAccessibilityControl? {
            UIVerification.ownedAccessibilityButtons(in: window).first { $0.name == "Check Metadata" }
        }
        let fixedSource = try await show("fixed")
        let fixed = try await properties.model.readVHDX(fixedSource)
        try require(fixed.allocation == .fixed && fixed.capacity == 8 << 20 && fixed.logicalSectorBytes == 512
            && fixed.physicalSectorBytes == 4096 && fixed.blockBytes == 1 << 20
            && fixed.validHeaderCopies == 2 && fixed.agreeingRegionCopies == 2
            && fixed.diskID.uuidString == "46A53284-E4C9-4058-A7EC-DD385AAF108E")
        try await wait("vhdx-check-metadata") { checkButton() != nil }
        try require(checkButton()?.accessibilityPerformPress() == true)
        try await wait("vhdx-layout-facts") {
            let labels = visibleTexts(window).joined(separator: " ")
            return labels.contains("Fixed VHDX") && labels.contains("Virtual capacity") && labels.contains("Physical sector")
        }
        try await UIVerification.snapshot(window, to: root.appendingPathComponent("evidence/vhdx-properties.png"))
        let degradedSource = try await show("degraded")
        let degraded = try await properties.model.readVHDX(degradedSource)
        try require(degraded.allocation == .dynamic && degraded.validHeaderCopies == 1 && degraded.agreeingRegionCopies == 1)
        let pending = try await show("pending")
        do {
            _ = try await properties.model.readVHDX(pending)
            throw Failure.scope
        } catch VHDXDiskImage.Failure.pendingLog {}
        let conflicting = try await show("conflict")
        do {
            _ = try await properties.model.readVHDX(conflicting)
            throw Failure.scope
        } catch VHDXDiskImage.Failure.invalidMetadata {}
    }

    private static func writeGeneratedHFSImage(to url: URL) throws {
        let block = 4_096, size = 128 * 4_096
        var image = Data(count: size), header = Data(count: 512), catalog = Data(count: block)
        func store<T: FixedWidthInteger>(_ value: T, at offset: Int, in output: inout Data) {
            withUnsafeBytes(of: value.bigEndian) { output.replaceSubrange(offset..<(offset + $0.count), with: $0) }
        }
        for (field, value) in [(0, 0x4858_0005), (40, block), (44, 128), (48, 120), (284, 2), (288, 3), (292, 2)] {
            store(UInt32(value), at: field, in: &header)
        }
        store(UInt64(2 * block), at: 272, in: &header)
        image.replaceSubrange(1_024..<1_536, with: header)
        image.replaceSubrange((size - 1_024)..<(size - 512), with: header)
        catalog[8] = 1
        catalog[51] = 0xbc
        for (field, value) in [(10, 3), (14, 1), (32, block), (34, 516),
                               (block - 8, block - 8), (block - 6, 248), (block - 4, 120), (block - 2, 14)] {
            store(UInt16(value), at: field, in: &catalog)
        }
        for (field, value) in [(16, 1), (20, 2), (24, 1), (28, 1), (36, 2), (52, 6)] {
            store(UInt32(value), at: field, in: &catalog)
        }
        image.replaceSubrange((3 * block)..<(4 * block), with: catalog)
        try image.write(to: url, options: .withoutOverwriting)
    }

    private static func writeGeneratedISOImage(to url: URL, baseImage: Data? = nil) throws {
        let sector = 2_048
        var image = baseImage ?? Data(count: 32 * sector), primary = Data(count: sector)
        guard image.count.isMultiple(of: sector), let count = UInt32(exactly: image.count / sector), count >= 32
        else { throw Failure.scope }
        func store<T: FixedWidthInteger>(_ value: T, at offset: Int, bigEndian: Bool = false) {
            withUnsafeBytes(of: bigEndian ? value.bigEndian : value.littleEndian) {
                primary.replaceSubrange(offset..<(offset + $0.count), with: $0)
            }
        }
        func both<T: FixedWidthInteger>(_ value: T, at offset: Int) {
            store(value, at: offset); store(value, at: offset + MemoryLayout<T>.size, bigEndian: true)
        }
        primary[0] = 1; primary[6] = 1
        primary.replaceSubrange(1..<6, with: "CD001".utf8)
        primary.replaceSubrange(40..<72, with: "TRAVERSE_DISC".padding(toLength: 32, withPad: " ", startingAt: 0).utf8)
        both(count, at: 80)
        both(UInt16(1), at: 120); both(UInt16(1), at: 124); both(UInt16(sector), at: 128)
        both(UInt32(10), at: 132)
        store(UInt32(20), at: 140); store(UInt32(21), at: 148, bigEndian: true)
        primary[156] = 34; primary[181] = 2; primary[188] = 1; primary[881] = 1
        both(UInt32(22), at: 158); both(UInt32(sector), at: 166); both(UInt16(1), at: 184)
        image.replaceSubrange((16 * sector)..<(17 * sector), with: primary)
        image.replaceSubrange((17 * sector)..<(17 * sector + 7), with: [255, 67, 68, 48, 48, 49, 1])
        try image.write(to: url, options: .withoutOverwriting)
    }

    private static func wrapGeneratedQCOW2Image(_ source: URL, writing target: URL) throws {
        let cluster = 64 << 10, raw = try Data(contentsOf: source)
        guard raw.count == cluster else { throw Failure.scope }
        var image = Data(count: 5 * cluster)
        func store<T: FixedWidthInteger>(_ value: T, at offset: Int) {
            withUnsafeBytes(of: value.bigEndian) { image.replaceSubrange(offset..<(offset + $0.count), with: $0) }
        }
        store(UInt32(0x5146_49fb), at: 0); store(UInt32(3), at: 4)
        store(UInt32(16), at: 20); store(UInt64(cluster), at: 24)
        store(UInt32(1), at: 36); store(UInt64(3 * cluster), at: 40)
        store(UInt64(cluster), at: 48); store(UInt32(1), at: 56)
        store(UInt32(4), at: 96); store(UInt32(104), at: 100)
        store(UInt64(2 * cluster), at: cluster)
        for index in 0..<6 { store(UInt16(1), at: 2 * cluster + 2 * index) }
        store((UInt64(1) << 63) | UInt64(4 * cluster), at: 3 * cluster)
        store((UInt64(1) << 63) | UInt64(5 * cluster), at: 4 * cluster)
        image.append(raw)
        try image.write(to: target, options: .withoutOverwriting)
    }

    nonisolated static func writeGeneratedNTFSImage(to url: URL, partitioned: Bool = false, forStandaloneFormatting: Bool = false) throws {
        let count = forStandaloneFormatting ? 64 << 20 : (partitioned ? 4_096 : 128) * 512
        let start = partitioned ? 1 << 20 : 0
        var boot = Data(count: 512)
        func store<T: FixedWidthInteger>(_ value: T, at offset: Int, in bytes: inout Data) {
            withUnsafeBytes(of: value.littleEndian) { bytes.replaceSubrange(offset..<(offset + $0.count), with: $0) }
        }
        boot.replaceSubrange(0..<3, with: [0xeb, 0x52, 0x90])
        boot.replaceSubrange(3..<11, with: "NTFS    ".utf8)
        store(UInt16(512), at: 11, in: &boot)
        boot[13] = 8; boot[21] = 0xf8
        store(UInt32(start / 512), at: 28, in: &boot)
        store(UInt64(count / 512 - 1), at: 40, in: &boot)
        store(UInt64(4), at: 48, in: &boot)
        store(UInt64(8), at: 56, in: &boot)
        boot[64] = 0xf6; boot[68] = 0xf4
        store(UInt64(123_456), at: 72, in: &boot)
        boot[510] = 0x55; boot[511] = 0xaa
        func record(_ number: UInt32, name: String) -> Data {
            var record = Data(count: 1_024), cursor = 56
            func resident(_ type: UInt32, _ payload: Data) {
                let extent = (24 + payload.count + 7) & ~7
                store(type, at: cursor, in: &record)
                store(UInt32(extent), at: cursor + 4, in: &record)
                store(UInt32(payload.count), at: cursor + 16, in: &record)
                store(UInt16(24), at: cursor + 20, in: &record)
                record.replaceSubrange((cursor + 24)..<(cursor + 24 + payload.count), with: payload)
                cursor += extent
            }
            var filename = Data(count: 66)
            filename[64] = UInt8(name.utf16.count)
            filename.append(name.data(using: .utf16LittleEndian)!)
            resident(0x30, filename)
            if number == 0 {
                store(UInt32(0x80), at: cursor, in: &record)
                store(UInt32(72), at: cursor + 4, in: &record)
                record[cursor + 8] = 1
                store(UInt16(64), at: cursor + 32, in: &record)
                for offset in [40, 48, 56] { store(UInt64(4_096), at: cursor + offset, in: &record) }
                record.replaceSubrange((cursor + 64)..<(cursor + 68), with: [0x11, 1, 4, 0])
                cursor += 72
            } else {
                resident(0x60, "Generated NTFS".data(using: .utf16LittleEndian)!)
                resident(0x70, Data([0, 0, 0, 0, 0, 0, 0, 0, 3, 1, partitioned || forStandaloneFormatting ? 0 : 1, 0]))
            }
            store(UInt32.max, at: cursor, in: &record)
            record.replaceSubrange(0..<4, with: "FILE".utf8)
            for (offset, value) in [(4, 48), (6, 3), (16, 1), (20, 56), (22, 1), (48, 17), (510, 17), (1_022, 17)] {
                store(UInt16(value), at: offset, in: &record)
            }
            store(UInt32(cursor + 8), at: 24, in: &record)
            store(UInt32(1_024), at: 28, in: &record)
            store(number, at: 44, in: &record)
            return record
        }
        var image = Data(count: start + count)
        if partitioned {
            image[450] = 0x07; image[510] = 0x55; image[511] = 0xaa
            store(UInt32(start / 512), at: 454, in: &image)
            store(UInt32(count / 512), at: 458, in: &image)
        }
        image.replaceSubrange(start..<(start + 512), with: boot)
        image.replaceSubrange((start + count - 512)..<(start + count), with: boot)
        let table = start + 4 * 4_096, volume = record(3, name: "$Volume")
        image.replaceSubrange(table..<(table + 1_024), with: record(0, name: "$MFT"))
        for lcn in [4, 8] {
            let recordOffset = start + lcn * 4_096 + 3 * 1_024
            image.replaceSubrange(recordOffset..<(recordOffset + 1_024), with: volume)
        }
        try image.write(to: url, options: .withoutOverwriting)
    }

    private static func writeGeneratedExt4Image(to url: URL) throws {
        // Fixed primary header for the Properties fixture. No content or allocation tree is emitted.
        var header = Data(count: 1_024)
        func store<T: FixedWidthInteger>(_ value: T, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { header.replaceSubrange(offset..<(offset + $0.count), with: $0) }
        }
        let counts: [(Int, UInt32)] = [(0, 2_048), (4, 4_096), (12, 2_997), (16, 2_037), (24, 2), (28, 2),
            (32, 32_768), (36, 32_768), (40, 2_048), (0x4c, 1), (0x5c, 4), (0x60, 0xc0), (0x64, 0x1400)]
        for (offset, value) in counts { store(value, at: offset) }
        store(UInt16(0xef53), at: 0x38)
        store(UInt16(1), at: 0x3a)
        store(UInt16(256), at: 0x58)
        header.replaceSubrange(0x68..<0x78, with: [UInt8](1...16))
        let label = "Generated ext4".utf8
        header.replaceSubrange(0x78..<(0x78 + label.count), with: label)
        store(UInt16(64), at: 0xfe)
        header[0x175] = 1
        store(UInt32(0xfedd_ea3b), at: 0x3fc)
        try Data().write(to: url, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.truncate(atOffset: 16 << 20)
        try file.seek(toOffset: 1_024)
        try file.write(contentsOf: header)
    }

    private static func wrapGeneratedFAT32Image(_ source: URL, writing output: URL) throws {
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        var payload = Data()
        for sector in [UInt64(0), 32, 64, 664] {
            try file.seek(toOffset: sector * 512)
            guard let bytes = try file.read(upToCount: 512), bytes.count == 512 else { throw Failure.scope }
            payload.append(bytes)
        }
        func store<T: FixedWidthInteger>(_ number: T, at offset: Int, in bytes: inout Data) {
            withUnsafeBytes(of: number.bigEndian) { bytes.replaceSubrange(offset..<(offset + $0.count), with: $0) }
        }
        let sectors: UInt64 = 70_032
        let blocks: [(kind: UInt32, first: UInt64, count: UInt64, offset: UInt64, bytes: UInt64)] = [
            (1, 0, 1, 0, 512), (2, 1, 31, 0, 0), (1, 32, 1, 512, 512), (2, 33, 31, 0, 0),
            (1, 64, 1, 1_024, 512), (2, 65, 599, 0, 0), (1, 664, 1, 1_536, 512),
            (2, 665, sectors - 665, 0, 0), (UInt32.max, sectors, 0, 0, 0)
        ]
        var table = Data(count: 204 + blocks.count * 40)
        table.replaceSubrange(0..<4, with: "mish".utf8)
        store(UInt32(1), at: 4, in: &table)
        store(sectors, at: 16, in: &table)
        store(UInt32(blocks.count), at: 200, in: &table)
        for (index, block) in blocks.enumerated() {
            let start = 204 + index * 40
            store(block.kind, at: start, in: &table); store(block.first, at: start + 8, in: &table)
            store(block.count, at: start + 16, in: &table); store(block.offset, at: start + 24, in: &table)
            store(block.bytes, at: start + 32, in: &table)
        }
        let xml = Data("""
            <plist version="1.0"><dict><key>resource-fork</key><dict><key>blkx</key><array><dict>
            <key>Data</key><data>\(table.base64EncodedString())</data></dict></array></dict></dict></plist>
            """.utf8)
        var trailer = Data(count: 512)
        trailer.replaceSubrange(0..<4, with: "koly".utf8)
        store(UInt32(4), at: 4, in: &trailer)
        store(UInt32(512), at: 8, in: &trailer)
        store(UInt64(payload.count), at: 32, in: &trailer)
        store(UInt32(1), at: 56, in: &trailer); store(UInt32(1), at: 60, in: &trailer)
        store(UInt64(payload.count), at: 216, in: &trailer)
        store(UInt64(xml.count), at: 224, in: &trailer)
        store(sectors, at: 492, in: &trailer)
        try (payload + xml + trailer).write(to: output, options: .withoutOverwriting)
    }

    private static func writeGeneratedFATImage(to image: URL, exFAT: Bool, logical: Bool = false,
                                               disagreeingCopies: Bool = false) throws {
        var mbr = Data(count: 512), boot = Data(count: exFAT ? 12 * 512 : 512)
        func store<T: FixedWidthInteger>(_ number: T, at offset: Int, in bytes: inout Data) {
            withUnsafeBytes(of: number.littleEndian) { bytes.replaceSubrange(offset..<(offset + $0.count), with: $0) }
        }
        let volumeSectors: UInt32 = exFAT ? 4_096 : 70_000
        let dataType: UInt8 = exFAT ? 0x07 : 0x0c
        let extendedSector: UInt32 = 16
        mbr[450] = logical ? 0x0f : dataType
        mbr[510] = 0x55; mbr[511] = 0xaa
        store(logical ? extendedSector : 32, at: 454, in: &mbr)
        store(logical ? volumeSectors + extendedSector : volumeSectors, at: 458, in: &mbr)
        boot[0] = 0xeb; boot[2] = 0x90; boot[510] = 0x55; boot[511] = 0xaa
        if exFAT {
            boot[1] = 0x76
            boot.replaceSubrange(3..<11, with: "EXFAT   ".utf8)
            store(UInt64(32), at: 64, in: &boot)
            store(UInt64(volumeSectors), at: 72, in: &boot)
            store(UInt32(24), at: 80, in: &boot)
            store(UInt32(64), at: 84, in: &boot)
            store(UInt32(128), at: 88, in: &boot)
            store(UInt32(992), at: 92, in: &boot)
            store(UInt32(2), at: 96, in: &boot)
            store(UInt16(0x0100), at: 104, in: &boot)
            boot[106] = 6; boot[108] = 9; boot[109] = 2; boot[110] = 1
            for index in 2...9 { store(UInt32(0xaa55_0000), at: index * 512 - 4, in: &boot) }
            for offset in stride(from: 11 * 512, to: 12 * 512, by: 4) {
                store(UInt32(0xc1995676), at: offset, in: &boot)
            }
        } else {
            boot[13] = 1; boot[16] = 2; boot[21] = 0xf8
            store(UInt16(512), at: 11, in: &boot)
            store(UInt16(32), at: 14, in: &boot)
            store(volumeSectors, at: 32, in: &boot)
            store(UInt32(600), at: 36, in: &boot)
            store(UInt32(2), at: 44, in: &boot)
        }
        try mbr.write(to: image, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: image)
        defer { try? file.close() }
        try file.truncate(atOffset: UInt64(32 + volumeSectors) * 512)
        if logical {
            var ebr = Data(count: 512)
            ebr[450] = dataType
            ebr[510] = 0x55; ebr[511] = 0xaa
            store(32 - extendedSector, at: 454, in: &ebr)
            store(volumeSectors, at: 458, in: &ebr)
            try file.seek(toOffset: UInt64(extendedSector) * 512)
            try file.write(contentsOf: ebr)
        }
        try file.seek(toOffset: 32 * 512)
        try file.write(contentsOf: boot)
        if exFAT {
            boot[106] = 0
            try file.write(contentsOf: boot)
        } else {
            var fat = Data(count: 512)
            store(UInt32(0x0fff_fff8), at: 0, in: &fat)
            store(UInt32(0x0fff_ffff), at: 4, in: &fat)
            store(UInt32(0x0fff_ffff), at: 8, in: &fat)
            store(UInt32(0x0fff_fff7), at: 12, in: &fat)
            for sector in [UInt64(64), 664] {
                if sector == 664 && disagreeingCopies { store(UInt32(0x0fff_ffff), at: 16, in: &fat) }
                try file.seek(toOffset: sector * 512)
                try file.write(contentsOf: fat)
            }
        }
    }

    @MainActor private final class HealthReader {
        var next = DriveHealthReport(outcome: .warning(kind: .nvme, rawByte: 0,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)), childReaped: true, nativeCleanupConfirmed: true,
            nvmeMeasurements: NVMeHealthMeasurements(temperatureKelvin: 310, availableSpare: 97,
                spareThreshold: 10, percentageUsed: 12,
                counters: [1_000_000, 2_000_000, 500, 600, 70, 121, 2_000, 3, 0, 4]))
        var hold = false
        private var continuation: CheckedContinuation<DriveHealthReport, Never>?
        private(set) var calls = 0
        var isHeld: Bool { continuation != nil }
        func check(_ selected: ManagedVolume) async -> DriveHealthReport {
            calls += 1
            if hold { return await withCheckedContinuation { continuation = $0 } }
            return next
        }
        func release() { hold = false; let old = continuation; continuation = nil; old?.resume(returning: next) }
    }
    private static func verifyAPFSRequestPermission() async throws {
        let gate = FileActivityGate()
        let permission = NativeAPFSRequestPermission(activity: gate)
        try require(!permission.allowed && !permission.wasSubmitted)
        permission.start()
        try require(permission.allowed && permission.cancelBeforeSubmission() && !permission.allowed)

        permission.start()
        var lease: FileActivityGate.Lease? = try gate.begin()
        guard let token = gate.closeAdmission() else { throw Failure.check(#line) }
        permission.requireDrained(token, protectionCurrent: { true })
        try withExtendedLifetime(lease) { try require(!permission.allowed) }
        lease = nil
        try require(gate.activeCount == 0 && permission.allowed)
        await Task.detached { permission.markSubmitted() }.value
        try require(permission.wasSubmitted && !permission.cancelBeforeSubmission()
            && permission.wasSubmitted && permission.allowed)
        permission.reset()
        try require(!permission.allowed && !permission.wasSubmitted && gate.reopen(token))

        let foreignGate = FileActivityGate()
        guard let foreignToken = foreignGate.closeAdmission() else { throw Failure.check(#line) }
        permission.start()
        permission.requireDrained(foreignToken, protectionCurrent: { true })
        try require(!permission.allowed && permission.cancelBeforeSubmission())
        try require(foreignGate.reopen(foreignToken))

        permission.start()
        guard let nextToken = gate.closeAdmission() else { throw Failure.check(#line) }
        permission.requireDrained(nextToken, protectionCurrent: { false })
        try require(!permission.allowed)
        permission.reset()
        try require(gate.reopen(nextToken))
        permission.start()
        try require(permission.allowed && !permission.wasSubmitted)
        permission.reset()
    }
    private static func verifyMountedVolumeNavigation(in root: URL, settings: BrowserSettings,
                                                       details: ApplicationDriveDetails) async throws {
        let mount = root.appendingPathComponent("source", isDirectory: true)
        let snapshot = try DriveManagementVerification.fixture(generatedMount: mount, externalAPFS: true)
        guard let target = snapshot.node(7)?.volume else { throw Failure.scope }
        let backend = DriveLifecycleVerification.Backend()
        let operations = ApplicationOperationCoordinator.shared
        let drives = ApplicationVolumeCoordinator(operations: operations, backend: backend)
        drives.startDiscovery()
        backend.emit([target])
        let browser = BrowserViewController(settings: settings)
        browser.permitsBackgroundVerification = true
        browser.folderAccess = FolderAccessController(stateDirectory: nil)
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("test-history"))
        let prior = BrowserTab(location: .directory(root))
        browser.tabs = [prior]; browser.activeID = prior.id
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 860, height: 620),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Generated storage browser"
        window.contentViewController = browser
        var utilityRequests = 0
        let topology = DriveManagementVerification.Reader(snapshot: snapshot)
        let overview = ApplicationDriveManagement(reader: topology, health: details,
            utilityHandoff: { utilityRequests += 1; return utilityRequests == 1 })
        defer { overview.window?.close(); browser.suspendBrowser(); window.close() }
        try await wait("browse-mounted-volume-discovery") { drives.volumes == [target] }
        overview.show(settings: settings, drives: drives, browser: browser, initialPage: .overview)
        await overview.drain()
        guard let overviewWindow = overview.window else { throw Failure.scope }
        func refreshButton() -> UIVerification.OwnedAccessibilityControl? {
            UIVerification.ownedAccessibilityButtons(in: overviewWindow).first { $0.name == "Refresh Devices" }
        }
        try await wait("refresh-devices-button") { refreshButton() != nil }
        let resting = refreshButton()?.accessibilityFrame()
        var feedback: [Bool] = []
        let feedbackObservation = overview.$showsReadingFeedback.sink { feedback.append($0) }
        defer { feedbackObservation.cancel() }
        overview.refreshDevices(); await overview.drain()
        try require(feedback == [false] && !overview.isReading)
        topology.arm()
        defer { topology.release() }
        overview.refresh()
        try require(overview.isReading && !overview.showsReadingFeedback)
        try await wait("held-drive-list-shows-progress-after-delay") { topology.isHeld && overview.showsReadingFeedback }
        try await wait("drive-refresh-does-not-move-when-progress-appears") {
            guard let resting, let loading = refreshButton()?.accessibilityFrame() else { return false }
            return abs(resting.width - loading.width) < 1 && abs(resting.minX - loading.minX) < 1
        }
        overview.refresh()
        topology.release(); await overview.drain()
        try require(feedback == [false, true, false] && !overview.isReading && topology.maximum == 1)
        func formatButton() -> UIVerification.OwnedAccessibilityControl? {
            UIVerification.ownedAccessibilityButtons(in: overviewWindow).first { $0.name == "Review Format…" }
        }
        func reviewedHandoffButton() -> UIVerification.OwnedAccessibilityControl? {
            guard let sheet = overviewWindow.attachedSheet else { return nil }
            return UIVerification.ownedAccessibilityButtons(in: sheet).first { $0.name == "Open Disk Utility…" }
        }
        try await wait("overview-format-wide") { formatButton() != nil && overview.canReviewFormat }
        let buttonWidth = formatButton()?.accessibilityFrame().width ?? 0
        try require(buttonWidth > 0)
        let contentSize = overviewWindow.contentRect(forFrameRect: overviewWindow.frame).size
        let minimumWidth = DriveWorkspaceView.minimumContentSize.width
        func currentWidth() -> CGFloat { overviewWindow.contentRect(forFrameRect: overviewWindow.frame).width }
        for width in [minimumWidth + 80, minimumWidth] {
            overviewWindow.setContentSize(.init(width: width, height: contentSize.height))
            try await wait("overview Disk Utility key=\(overviewWindow.isKeyWindow) opacity=\(overviewWindow.alphaValue)"
                + " width=\(currentWidth())/\(width) buttonWidth=\(formatButton()?.accessibilityFrame().width ?? 0)/\(buttonWidth)"
                + " available=\(overview.canReviewFormat)") {
                guard let frame = formatButton()?.accessibilityFrame() else { return false }
                return overviewWindow.isKeyWindow && overviewWindow.alphaValue == 1
                    && abs(currentWidth() - width) < 1 && frame.width >= buttonWidth - 1
                    && overviewWindow.frame.contains(frame) && overview.canReviewFormat
            }
        }
        if overviewWindow.occlusionState.contains(.visible), CGPreflightScreenCaptureAccess() {
            try await GlassVerification.captureOwnedWindow(overviewWindow, to: root.appendingPathComponent("evidence/drive-overview-utility.png"))
        }
        guard let selected = overview.selectedNode else { throw Failure.scope }
        let beforeHandoff = overview.refreshCount
        try require(formatButton()?.accessibilityPerformPress() == true)
        try await wait("overview-format-selection") { reviewedHandoffButton() != nil && overview.formatReview?.node == selected }
        guard let review = overview.formatReview else { throw Failure.scope }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try require(utilityRequests == 0 && overview.copyFormatIdentifier(review, to: board)
            && board.string(forType: .string) == selected.deviceName)
        let previousPage = overview.page
        overview.selectPage(.health)
        overview.continueFormatReview(review)
        try require(utilityRequests == 0 && !overview.copyFormatIdentifier(review, to: board))
        overview.selectPage(previousPage)
        try await wait("current-format-selection") { overview.isCurrentFormatReview(review) && reviewedHandoffButton() != nil }
        try require(reviewedHandoffButton()?.accessibilityPerformPress() == true)
        try await wait("overview-disk-utility-result requests=\(utilityRequests) refreshes=\(overview.refreshCount - beforeHandoff)"
            + " sheet=\(overviewWindow.attachedSheet != nil) review=\(overview.formatReview != nil) notice=\(!overview.diskUtilityNotice.isEmpty)") {
            utilityRequests == 1 && overview.diskUtilityNotice.contains(selected.name)
                && overview.diskUtilityNotice.contains(selected.deviceName)
                && overview.diskUtilityNotice.contains("Show All Devices")
                && overview.formatReview == nil && overviewWindow.attachedSheet == nil
        }
        try require(!overview.showsVolumeFormat && overview.refreshCount == beforeHandoff + 1)
        window.makeKeyAndOrderFront(nil)
        try await wait("disk-utility-review-left-drives") { window.isKeyWindow && !overviewWindow.isKeyWindow }
        overviewWindow.makeKeyAndOrderFront(nil)
        try await wait("disk-utility-return-refreshes-once") {
            overviewWindow.isKeyWindow && overview.refreshCount == beforeHandoff + 2 && !overview.isReading
        }
        window.makeKeyAndOrderFront(nil)
        try await wait("second-return-control-leaves-drives") { window.isKeyWindow && !overviewWindow.isKeyWindow }
        overviewWindow.makeKeyAndOrderFront(nil)
        try await wait("second-return-keeps-the-fresh-observation") { overviewWindow.isKeyWindow }
        try require(overview.refreshCount == beforeHandoff + 2 && overview.selectedNodeID == selected.id)
        overviewWindow.setContentSize(contentSize)
        overview.selectRoot(1)
        func rangeDisclosure() -> UIVerification.OwnedAccessibilityControl? {
            UIVerification.ownedAccessibilityButtons(in: overviewWindow).first { $0.name == "Partition Ranges" }
        }
        func rangeTable() -> NSTableView? {
            UIVerification.nativeTables(in: overviewWindow.contentView).first { $0.identifier?.rawValue == "drive-partition-ranges" }
        }
        try await wait("overview-partition-disclosure") { rangeDisclosure() != nil && rangeTable() == nil }
        try require(rangeDisclosure()?.accessibilityPerformPress() == true)
        try await wait("overview-partition-range-table") { rangeTable()?.numberOfRows == 1 }
        guard let ranges = rangeTable(), overviewWindow.makeFirstResponder(ranges) else { throw Failure.scope }
        overviewWindow.sendEvent(UIVerification.key("\u{f701}", code: 125, flags: [], window: overviewWindow))
        try await wait("overview-partition-selection-from-keyboard") {
            overview.selectedRootID == 1 && overview.selectedNodeID == 2 && ranges.selectedRow == 0
        }
        try await wait("overview-partition-uses-current-selection") {
            overview.diskUtilityNotice.isEmpty
                && visibleTexts(overviewWindow).joined(separator: " ").contains("outside the reported partition ranges")
        }
        if overviewWindow.occlusionState.contains(.visible), CGPreflightScreenCaptureAccess() {
            try await GlassVerification.captureOwnedWindow(overviewWindow, to: root.appendingPathComponent("evidence/drive-partition-ranges.png"))
        }
        try require(rangeDisclosure()?.accessibilityPerformPress() == true)
        try await wait("overview-partition-closed-keeps-selection") { rangeTable() == nil && overview.selectedNodeID == 2 }
        func openButton() -> UIVerification.OwnedAccessibilityControl? {
            UIVerification.ownedAccessibilityButtons(in: overviewWindow).first { $0.name == "Open in Traverse" }
        }
        overview.selectRoot(6)
        try require(openButton() == nil)
        overview.selectNode(7)
        try await wait("browse-mounted-volume-button") { openButton() != nil }
        let actions = Set(["Private Copy Storage…", "Add Volume…", "Review Format…", "Refresh Devices"])
        overviewWindow.setContentSize(.init(width: minimumWidth, height: contentSize.height))
        try await wait("all four external APFS actions fit the compact overview") {
            let buttons = UIVerification.ownedAccessibilityButtons(in: overviewWindow).filter { actions.contains($0.name) }
            let frames = buttons.map { $0.accessibilityFrame() }
            return Set(buttons.map(\.name)) == actions && frames.allSatisfy { !$0.isEmpty && overviewWindow.frame.contains($0) }
                && frames.enumerated().allSatisfy { index, frame in frames.dropFirst(index + 1).allSatisfy { !frame.intersects($0) } }
        }
        let privateStorageButton = UIVerification.ownedAccessibilityButtons(in: overviewWindow)
            .first { $0.name == "Private Copy Storage…" }
        try require(overview.canReviewPrivateCopyStorage && privateStorageButton?.accessibilityPerformPress() == true)
        try await wait("reject an ordinary generated folder presented as a mount root") {
            !overview.isPreparingPrivateCopyStorage && overview.diskUtilityNotice.contains("couldn’t verify private copy storage")
                && overviewWindow.attachedSheet == nil
        }
        overviewWindow.setContentSize(contentSize)
        if overviewWindow.occlusionState.contains(.visible), CGPreflightScreenCaptureAccess() {
            try await GlassVerification.captureOwnedWindow(overviewWindow, to: root.appendingPathComponent("evidence/drive-browse-mount.png"))
        }
        try require(openButton()?.accessibilityPerformPress() == true)
        try await wait("browse-mounted-volume-navigation") { browser.location.directoryURL?.path == mount.path && window.isKeyWindow }
        browser.goBack(nil)
        try require(browser.location.directoryURL?.path == root.path && browser.activeID == prior.id)
        guard let leaf = snapshot.node(7) else { throw Failure.scope }
        let moved = DriveTopologyNode(id: leaf.id, parentID: 3, kind: leaf.kind, name: leaf.name,
            deviceName: leaf.deviceName, capacity: leaf.capacity, fields: leaf.fields,
            volume: leaf.volume, relationshipVerified: true)
        let withoutLeaf = snapshot.nodes.filter { $0.id != leaf.id }
        topology.replace(try .init(nodes: withoutLeaf + [moved]))
        overview.refresh(); await overview.drain()
        try require(overview.selectedRootID == 6 && overview.selectedNodeID == 6 && overview.selectedMountedVolume == nil)
        try await wait("reparented-volume-action-retired") { openButton() == nil }

        topology.replace(try .init(nodes: withoutLeaf))
        overview.refresh(); await overview.drain()
        overview.selectVolume(target)
        overview.selectRoot(1)
        topology.replace(snapshot)
        overview.refresh(); await overview.drain()
        try require(overview.selectedRootID == 1 && overview.selectedNodeID == 1)

        topology.replace(try .init(nodes: withoutLeaf))
        overview.refresh(); await overview.drain()
        overview.selectVolume(target)
        topology.replace(snapshot)
        overview.refresh(); await overview.drain()
        try require(overview.selectedRootID == 6 && overview.selectedNodeID == 7)
        let replacement = ManagedVolume(id: UUID(), name: target.name, url: target.url, isInternal: false,
            canMount: false, canUnmount: true, canEject: true, fileSystemID: 91, group: 6, mediaID: 7)
        backend.emit([replacement])
        try await wait("browse-replaced-mount-discovery") { drives.volumes == [replacement] && !overview.isReading }
        overview.openMountedVolume(target)
        try require(browser.location.directoryURL?.path == root.path && overview.notice.contains("mount may have changed")
            && backend.performed == 0)
        overview.selectPage(.health)
        overview.openDiskUtility()
        overview.showVolumeCreation()
        try require(utilityRequests == 1 && !overview.showsVolumeCreation)
        overview.selectPage(.volumes)
        overviewWindow.makeKeyAndOrderFront(nil)
        try await wait("volumes-manual-disk-utility") {
            overviewWindow.isKeyWindow && formatButton() != nil && overview.canReviewFormat
        }
        if overviewWindow.occlusionState.contains(.visible), CGPreflightScreenCaptureAccess() {
            try await GlassVerification.captureOwnedWindow(overviewWindow, to: root.appendingPathComponent("evidence/drive-volumes-utility.png"))
        }
        try require(formatButton()?.accessibilityPerformPress() == true)
        try await wait("volumes-format-selection") { reviewedHandoffButton() != nil && overview.formatReview?.node.id == 7 }
        try require(overview.formatReview?.fileSystem == "APFS" && overview.formatReview?.scope == "Volume"
            && overview.formatReview?.partitionScheme == "GUID Partition Map")
        try require(reviewedHandoffButton()?.accessibilityPerformPress() == true)
        try await wait("volumes-disk-utility-result") { utilityRequests == 2 && overview.diskUtilityNotice == "Disk Utility could not be opened." }
        try require(overview.formatReview != nil && !overview.showsVolumeFormat && backend.performed == 0)
        overview.formatReview = nil
        await overview.closeAndDrain()
    }

    private static func volume(_ name: String, mounted: Bool = true, internalDisk: Bool = false) -> ManagedVolume {
        .init(id: UUID(), name: name, url: mounted ? URL(fileURLWithPath: "/Generated/StorageStatus/" + name) : nil,
              isInternal: internalDisk, canMount: !mounted, canUnmount: mounted, canEject: !internalDisk, fileSystemID: 42, group: 43, mediaID: 44)
    }
    private final class Reader: VolumeInspecting, @unchecked Sendable {
        private let queue = DispatchQueue(label: "local.traverse.generated-status-reader")
        private let condition = NSCondition()
        private var armed = false, held = false, released = false
        private var error: VolumeLifecycleFailure?, writeCapability: Bool? = true, wrong: ManagedVolume?
        private var concurrent = 0, maximum = 0
        var maximumConcurrent: Int { condition.withLock { maximum } }
        var isHeld: Bool { condition.withLock { held } }
        var writable: Bool? { get { condition.withLock { writeCapability } } set { condition.withLock { writeCapability = newValue } } }
        var wrongTarget: ManagedVolume? { get { condition.withLock { wrong } } set { condition.withLock { wrong = newValue } } }
        func arm(_ failure: VolumeLifecycleFailure?) { condition.withLock { armed = true; held = false; released = false; error = failure } }
        func release() { condition.withLock { released = true; condition.broadcast() } }
        func inspect(_ target: ManagedVolume) async throws -> VolumeInspection {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    condition.lock(); concurrent += 1; maximum = max(maximum, concurrent)
                    if armed { armed = false; held = true; condition.broadcast(); while !released { condition.wait() } }
                    let failure = error, writable = writeCapability, actual = wrong ?? target; error = nil; concurrent -= 1; condition.unlock()
                    if let failure { continuation.resume(throwing: failure) }
                    else { continuation.resume(returning: .init(volume: actual, deviceName: "generated-disk",
                        fields: .init(fileSystem: "apfs", model: "Generated device", vendor: "Fixture", transport: "USB",
                            mediaBytes: 256 << 30, outerDeviceBytes: 512 << 30, blockBytes: 4096, writable: writable, removable: true))) }
                }
            }
        }
    }
    private static func visibleTexts(_ window: NSWindow) -> [String] {
        guard let content = window.contentView else { return [] }
        func value(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector), let method = class_getInstanceMethod(type(of: object), selector), method_getNumberOfArguments(method) == 2 else { return nil }
            let encoding = method_copyReturnType(method); defer { free(encoding) }
            guard String(cString: encoding).hasPrefix("@") else { return nil }
            return object.perform(selector)?.takeUnretainedValue()
        }
        var seen = Set<ObjectIdentifier>(), count = 0
        func walk(_ item: Any, _ depth: Int) -> [String] {
            guard depth < 24, count < 4096, let object = item as? NSObject, seen.insert(ObjectIdentifier(object)).inserted else { return [] }
            count += 1
            let role = value(object, "accessibilityRole") as? String
            let own = role == NSAccessibility.Role.staticText.rawValue || role == "AXHeading"
                ? [value(object, "accessibilityLabel"), value(object, "accessibilityValue")].compactMap { $0 as? String } : []
            var children = value(object, "accessibilityChildren") as? [Any] ?? []
            if let view = item as? NSView { children += view.subviews }
            return own + children.flatMap { walk($0, depth + 1) }
        }
        return walk(content, 0)
    }
}
#endif
