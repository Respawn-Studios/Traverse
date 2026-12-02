import AppKit
import ExplorerCore
import LocalStorage

@MainActor
final class FileIconThumbnails {
    struct Scope: Equatable {
        let folder: URL
        let visit: UUID
    }

    private enum Preview { case image(NSImage), unavailable }
    private static let visibleLimit = 48
    private var scope: Scope?
    private var paused = false
    private var demand: [FileEntry] = []
    private var previews: [FileEntry: Preview] = [:]
    private var previousImages: [FileEntry: NSImage] = [:]
    private var current: FileEntry?
    private var worker: Task<CGImage?, Error>?
    private var pipeline: Task<Void, Never>?

    var load: ((FileEntry, URL) async throws -> CGImage?)?
    var onImage: ((FileEntry, NSImage?) -> Void)?

    @discardableResult
    func use(_ next: Scope?, retainingImages: Bool = false) -> Bool {
        guard scope != next || paused else { return false }
        if retainingImages, let next, scope?.folder == next.folder {
            for (entry, preview) in previews {
                if case .image(let image) = preview { previousImages[entry] = image }
            }
        } else { previousImages = [:] }
        scope = next
        paused = false
        demand = []
        previews = [:]
        worker?.cancel()
        return true
    }

    /// The old rows can remain visible. Their cancelled workers never publish
    /// into the replacement listing.
    func pause() {
        guard !paused else { return }
        paused = true
        worker?.cancel()
    }

    func update(visible: [FileEntry]) {
        guard !paused else { return }
        let next = scope == nil ? [] : Array(visible.lazy.filter(LocalFileThumbnail.supports).prefix(Self.visibleLimit))
        guard demand != next || next.isEmpty && !previousImages.isEmpty else { return }
        demand = next
        let retained = Set(next)
        previews = previews.filter { retained.contains($0.key) }
        previousImages = previousImages.filter { retained.contains($0.key) }
        if let current, !retained.contains(current) { worker?.cancel() }
        if pipeline == nil, !next.isEmpty { pipeline = Task { [self] in await readVisible() } }
    }

    func image(for entry: FileEntry) -> NSImage? {
        if case .image(let image) = previews[entry] { return image }
        return previousImages[entry]
    }

    private func readVisible() async {
        defer { pipeline = nil }
        while !paused, let scope, let entry = demand.first(where: { previews[$0] == nil }), let load {
            current = entry
            let task = Task { try await load(entry, scope.folder) }
            worker = task
            let image = try? await task.value
            worker = nil; current = nil
            guard !paused, scope == self.scope, demand.contains(entry) else { continue }
            // A cancelled request may be visible again by the time it drains.
            // Retry that visible request without keeping a failure placeholder.
            guard !task.isCancelled else { continue }
            let previous = previousImages.removeValue(forKey: entry)
            if let image {
                let thumbnail = NSImage(cgImage: image, size: .zero)
                previews[entry] = .image(thumbnail)
                onImage?(entry, thumbnail)
            } else {
                previews[entry] = .unavailable
                if previous != nil { onImage?(entry, nil) }
            }
        }
    }
}
