import AppKit
import Combine
@_spi(ApplicationOwnership) import LocalStorage
import SwiftUI

/// Reports what this process could list after an explicit check. macOS owns
/// permission grants. No path or directory contents are stored in the report.
@MainActor final class StandardFolderAccess: ObservableObject {
    static let shared = StandardFolderAccess()
    enum Folder: String, CaseIterable { case desktop = "Desktop", documents = "Documents", downloads = "Downloads" }
    struct Observation: Equatable {
        let results: [Folder: LocalFileSystem.DirectoryListingAccess]
        let checkedAt: Date
    }
    @Published private(set) var observation: Observation?
    @Published private(set) var isChecking = false
    private let fileSystem = LocalFileSystem(activityGate: ApplicationFileActivity.gate)
    private var owner: UUID?

    func status(for folder: Folder) -> String { observation?.results[folder]?.rawValue ?? "Not checked" }

    func statusIcon(for folder: Folder) -> String {
        switch observation?.results[folder] {
        case .available: "checkmark.circle"
        case .denied: "lock"
        case .unavailable: "exclamationmark.circle"
        case nil: "circle.dotted"
        }
    }

    func check(in window: NSWindow?, owner: UUID) {
        guard !isChecking, TraverseAccessPolicy.current == .localUser, let home = BrowsingHome.url,
              let window, window.isKeyWindow, window.attachedSheet == nil else { return }
        isChecking = true
        self.owner = owner
        Task { [weak window] in
            defer { isChecking = false; self.owner = nil }
            var results: [Folder: LocalFileSystem.DirectoryListingAccess] = [:]
            for folder in Folder.allCases {
                guard self.owner == owner, let window, window.isVisible, window.isKeyWindow,
                      !ApplicationFileActivity.gate.isClosed else { return }
                let url = home.appendingPathComponent(folder.rawValue, isDirectory: true)
                let access = (try? await fileSystem.checkDirectoryListingAccess(url)) ?? .unavailable
                guard self.owner == owner, window.isVisible, !ApplicationFileActivity.gate.isClosed else { return }
                results[folder] = access
            }
            observation = .init(results: results, checkedAt: Date())
        }
    }
    func stop(owner: UUID) { if self.owner == owner { self.owner = nil } }
}

struct StandardFolderAccessView: View {
    @ObservedObject private var access = StandardFolderAccess.shared
    @State private var window: NSWindow?
    @State private var owner = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(StandardFolderAccess.Folder.allCases, id: \.self) { folder in
                HStack(spacing: 8) {
                    Text(folder.rawValue)
                    Spacer()
                    Label(access.status(for: folder), systemImage: access.statusIcon(for: folder)).foregroundStyle(.secondary)
                }.interfaceFont(.callout).accessibilityElement(children: .combine)
            }
            if let observation = access.observation {
                Text("Last checked \(observation.checkedAt.formatted(date: .abbreviated, time: .shortened))")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("standard-folder-access-observed-at")
            }
            let button = access.isChecking ? "Checking…" : access.observation == nil ? "Check Folder Access" : "Check Folder Access Again"
            Button(button) { access.check(in: window, owner: owner) }
                .disabled(access.isChecking || window == nil).accessibilityIdentifier("check-standard-folder-access")
            Text("macOS may ask about these folders. Folders you can open don’t need to be added to Traverse.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
        }
        .background(FolderDefaultSettingsWindowReader(changed: { window = $0 }).frame(width: 0, height: 0))
        .onDisappear { access.stop(owner: owner) }
    }
}
