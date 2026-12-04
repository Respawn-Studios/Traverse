import AppKit
import Combine
@_spi(ApplicationOwnership) import LocalStorage
import SwiftUI

struct TrashIndicatorPreferences: Codable, Equatable {
    enum Metric: String, CaseIterable, Codable {
        case off = "Off", items = "Item count", files = "File count", size = "File size"

        var measure: NativeTrashMeasure? {
            switch self {
            case .off: nil
            case .items: .items
            case .files: .files
            case .size: .bytes
            }
        }
    }

    private enum CodingKeys: String, CodingKey { case metric, items, files, megabytes }

    var metric: Metric = .items
    var items = [1, 10, 50]
    var files = [1, 10, 50]
    var megabytes = [1, 100, 1_024]

    init() {}

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        metric = try values.decode(Metric.self, forKey: .metric)
        items = try values.decode([Int].self, forKey: .items)
        if let saved = try values.decodeIfPresent([Int].self, forKey: .files) { files = saved }
        megabytes = try values.decode([Int].self, forKey: .megabytes)
    }

    var isValid: Bool {
        Self.valid(items, maximum: NativeTrashFill.maximumItemCount)
            && Self.valid(files, maximum: NativeTrashFill.maximumItemCount)
            && Self.valid(megabytes, maximum: 100_000)
    }

    private static func valid(_ values: [Int], maximum: Int) -> Bool {
        guard values.count == 3, values[0] > 0, values[2] <= maximum else { return false }
        return values[0] < values[1] && values[1] < values[2]
    }

    var thresholds: [Int64] {
        switch metric {
        case .off: []
        case .items: items.map(Int64.init)
        case .files: files.map(Int64.init)
        case .size: megabytes.map { Int64($0) * 1_000_000 }
        }
    }
}

@MainActor
final class TrashIndicator: ObservableObject {
    static var isAvailable: Bool { !TraverseAccessPolicy.requiresFolderSelection && OwnedTrashFeature.browseAvailable }

    enum Status: Equatable {
        case off, checking, unavailable, observed(NativeTrashFill, level: Int, metric: TrashIndicatorPreferences.Metric)

        var level: Int {
            if case .observed(_, let level, _) = self { return level }
            return 0
        }

        var detail: String? {
            switch self {
            case .off: return nil
            case .checking: return "Checking Home Trash…"
            case .unavailable: return "Home Trash is unavailable to Traverse."
            case .observed(let fill, _, let metric):
                let quantity: String
                switch metric {
                case .off: return nil
                case .items: quantity = "\(fill.amount.formatted()) " + (fill.amount == 1 ? "item" : "items")
                case .files: quantity = "\(fill.amount.formatted()) " + (fill.amount == 1 ? "file" : "files")
                case .size: quantity = ByteCountFormatter.string(fromByteCount: fill.amount, countStyle: .file)
                }
                return "Home Trash · " + quantity + (fill.isComplete ? "" : " observed · limited check")
            }
        }
    }

    @Published private(set) var status: Status = .off
    private let changes = PassthroughSubject<Void, Never>()
    var contentsChanges: AnyPublisher<Void, Never> { changes.eraseToAnyPublisher() }
    private let fileSystem = LocalFileSystem(maximumConcurrentReads: 1)
    private let monitor = DirectoryMonitor(maximumConcurrentStarts: 1)
    private var preferences = TrashIndicatorPreferences()
    private var generation = UUID()
    private var worker: Task<Void, Never>?
    private var refreshAfterDrain = false
    private var nextCheck = ContinuousClock.now
    private var openHomeListings: Set<UUID> = []
    private var observation: (id: UUID, owner: DirectoryObservation)?
    private var monitorDrain: Task<Void, Never>?
    private var pendingChange: Task<Void, Never>?
    private var pendingWatchRestart: Task<Void, Never>?
    private var restartAfterInvalidation = false
    private var nextWatch = ContinuousClock.now
    private var closing = false

    #if DEBUG
    var homeMonitorDirectoryForVerification: URL?
    var homeObservationForVerification: DirectoryObservation? { observation?.owner }
    #endif

    func setHomeListingVisible(_ visible: Bool, owner: UUID) {
        guard !closing else { return }
        if visible { openHomeListings.insert(owner) }
        else if openHomeListings.remove(owner) == nil { return }
        updateMonitor()
    }

    func noteContentsChanged(_ next: TrashIndicatorPreferences) {
        if next != preferences { refresh(next) }
        scheduleContentsChanged()
    }

    func refresh(_ next: TrashIndicatorPreferences, afterChange: Bool = false) {
        guard !closing, next.isValid else { return }
        let changed = preferences != next
        if changed {
            preferences = next
            generation = UUID()
            worker?.cancel()
            status = next.metric == .off ? .off : .checking
        }
        let thresholds = next.thresholds
        updateMonitor()
        guard let measure = next.metric.measure, let stopAt = thresholds.last else { return }
        if worker != nil {
            refreshAfterDrain = refreshAfterDrain || changed || afterChange
            return
        }
        guard changed || afterChange || ContinuousClock.now >= nextCheck else { return }
        if status == .off { status = .checking }
        let expected = generation
        worker = Task { [weak self, fileSystem] in
            let result = try? await fileSystem.inspectHomeTrash(measuring: measure, stopAt: stopAt)
            guard let self else { return }
            worker = nil
            if generation == expected, !Task.isCancelled {
                nextCheck = .now + .seconds(4)
                if let result {
                    let level = thresholds.filter { result.amount >= $0 }.count
                    status = .observed(result, level: level, metric: next.metric)
                } else { status = .unavailable }
            }
            if refreshAfterDrain {
                refreshAfterDrain = false
                refresh(preferences, afterChange: true)
            }
        }
    }

    private func updateMonitor() {
        guard !closing, preferences.metric != .off || !openHomeListings.isEmpty else {
            pendingWatchRestart?.cancel(); pendingWatchRestart = nil
            retireMonitor()
            return
        }
        guard observation == nil, monitorDrain == nil else { return }
        guard ContinuousClock.now >= nextWatch else {
            if restartAfterInvalidation { scheduleWatchRestart() }
            return
        }
        if restartAfterInvalidation {
            // Refresh when a replacement watch starts, even if the old one
            // took longer than the backoff to drain.
            restartAfterInvalidation = false
            scheduleContentsChanged()
        }
        let id = UUID()
        let receive: @Sendable (DirectoryMonitorEvent) -> Void = { [weak self] event in
            Task { @MainActor [weak self] in self?.receive(event, from: id) }
        }
        #if DEBUG
        if let directory = homeMonitorDirectoryForVerification {
            observation = (id, monitor.observe(directory, onEvent: receive))
            return
        }
        #endif
        observation = (id, monitor.observeHomeTrash(onEvent: receive))
    }

    private func receive(_ event: DirectoryMonitorEvent, from id: UUID) {
        guard !closing, observation?.id == id else { return }
        switch event {
        case .changed:
            scheduleContentsChanged()
        case .invalidated, .unavailable:
            nextWatch = .now + .seconds(4)
            retireMonitor()
            if case .invalidated = event {
                // Keep the restart request if the last listing closes in the backoff.
                restartAfterInvalidation = true
                scheduleContentsChanged()
                scheduleWatchRestart()
            } else {
                // An unavailable directory waits for explicit activity.
                restartAfterInvalidation = false
            }
        }
    }

    private func scheduleWatchRestart() {
        guard pendingWatchRestart == nil else { return }
        let deadline = nextWatch
        pendingWatchRestart = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            guard let self, !Task.isCancelled, !closing else { return }
            pendingWatchRestart = nil
            updateMonitor()
        }
    }

    private func scheduleContentsChanged() {
        guard !closing, pendingChange == nil else { return }
        pendingChange = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) }
            catch { return }
            guard let self, !Task.isCancelled, !closing else { return }
            pendingChange = nil
            changes.send(())
            refresh(preferences, afterChange: true)
        }
    }

    private func retireMonitor() {
        guard let current = observation else { return }
        observation = nil
        current.owner.cancel()
        monitorDrain = Task { [weak self, owner = current.owner] in
            await owner.waitUntilStopped()
            self?.monitorDrain = nil
            self?.updateMonitor()
        }
    }

    func closeAndDrain() async {
        closing = true
        openHomeListings.removeAll()
        let change = pendingChange
        change?.cancel(); pendingChange = nil
        let restart = pendingWatchRestart
        restart?.cancel(); pendingWatchRestart = nil
        retireMonitor()
        worker?.cancel()
        refreshAfterDrain = false
        await change?.value
        await restart?.value
        await monitorDrain?.value
        await worker?.value
    }

    static let images: [NSImage] = (0...3).map { level in
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.set()
            let outline = NSBezierPath()
            outline.lineWidth = 1.22
            outline.lineJoinStyle = .round
            outline.lineCapStyle = .round
            outline.move(to: NSPoint(x: 4, y: 11.5))
            outline.line(to: NSPoint(x: 5.15, y: 2.5))
            outline.line(to: NSPoint(x: 12.85, y: 2.5))
            outline.line(to: NSPoint(x: 14, y: 11.5))
            outline.move(to: NSPoint(x: 2.65, y: 13.25))
            outline.line(to: NSPoint(x: 15.35, y: 13.25))
            outline.move(to: NSPoint(x: 6.7, y: 13.25))
            outline.line(to: NSPoint(x: 7.35, y: 15.6))
            outline.line(to: NSPoint(x: 10.65, y: 15.6))
            outline.line(to: NSPoint(x: 11.3, y: 13.25))
            outline.stroke()

            let scraps: [[NSPoint]] = [
                [.init(x: 6.0, y: 3.7), .init(x: 5.7, y: 5.35), .init(x: 7.7, y: 6.0), .init(x: 8.9, y: 3.7)],
                [.init(x: 9.9, y: 3.7), .init(x: 9.05, y: 5.4), .init(x: 10.15, y: 7.6), .init(x: 12.5, y: 6.65), .init(x: 12.0, y: 3.7)],
                [.init(x: 5.75, y: 6.65), .init(x: 5.5, y: 8.8), .init(x: 7.8, y: 10.55), .init(x: 9.9, y: 9.05), .init(x: 8.35, y: 6.15)],
                [.init(x: 10.6, y: 8.65), .init(x: 11.15, y: 11.25), .init(x: 13.05, y: 10.35), .init(x: 12.75, y: 7.65)]
            ]
            let shown = level == 3 ? scraps.count : level
            for scrap in scraps.prefix(shown) {
                let path = NSBezierPath()
                path.move(to: scrap[0])
                for point in scrap.dropFirst() { path.line(to: point) }
                path.close()
                path.fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

struct TrashIndicatorSettings: View {
    let value: TrashIndicatorPreferences
    let apply: (TrashIndicatorPreferences) -> Void
    @State private var draft: TrashIndicatorPreferences

    init(value: TrashIndicatorPreferences, apply: @escaping (TrashIndicatorPreferences) -> Void) {
        self.value = value
        self.apply = apply
        _draft = State(initialValue: value)
    }

    var body: some View {
        Picker("Sidebar Trash indicator", selection: $draft.metric) {
            ForEach(TrashIndicatorPreferences.Metric.allCases, id: \.self) { metric in
                Text(metric.rawValue).tag(metric)
            }
        }
        switch draft.metric {
        case .off: EmptyView()
        case .items: thresholdFields($draft.items, unit: "items")
        case .files: thresholdFields($draft.files, unit: "files")
        case .size: thresholdFields($draft.megabytes, unit: "MB")
        }
        if draft.metric != .off {
            Text(draft.isValid
                 ? "Home Trash only. Item count checks what’s at the top level. File count and File size include files inside folders. Checks can be partial."
                 : "Enter three increasing numbers from 1 to 100,000.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
        }
        Button("Apply Trash Indicator") { apply(draft) }
            .disabled(!draft.isValid || draft == value)
    }

    private func thresholdFields(_ values: Binding<[Int]>, unit: String) -> some View {
        ForEach(Array(["Low", "Medium", "High"].enumerated()), id: \.offset) { index, title in
            HStack(spacing: 8) {
                Image(nsImage: TrashIndicator.images[index + 1])
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("\(title) (\(unit))", value: values[index], format: .number)
                    .monospacedDigit()
            }
        }
    }
}
