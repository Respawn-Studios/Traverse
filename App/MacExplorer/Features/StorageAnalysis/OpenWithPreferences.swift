import AppKit
import Foundation
import UniformTypeIdentifiers

/// Manages per-file "Open With" overrides (taking priority over global filetype defaults
/// when opening files in Traverse) as well as macOS global filetype default changes.
@MainActor final class OpenWithPreferences {
    static let shared = OpenWithPreferences()

    private let defaultsKey = "TraversePerFileOpenWithV1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func loadMap() -> [String: String] {
        defaults.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
    }

    private func saveMap(_ map: [String: String]) {
        defaults.set(map, forKey: defaultsKey)
    }

    func perFileApp(for url: URL) -> URL? {
        let key = url.standardizedFileURL.path
        guard let appPath = loadMap()[key] else { return nil }
        let appURL = URL(fileURLWithPath: appPath)
        guard FileManager.default.fileExists(atPath: appURL.path) else { return nil }
        return appURL
    }

    func setPerFileApp(_ appURL: URL?, for url: URL) {
        let key = url.standardizedFileURL.path
        var map = loadMap()
        if let appURL {
            map[key] = appURL.standardizedFileURL.path
        } else {
            map.removeValue(forKey: key)
        }
        saveMap(map)
    }

    func systemDefaultApp(for url: URL) -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: url)
    }

    func effectiveApp(for url: URL) -> URL? {
        perFileApp(for: url) ?? systemDefaultApp(for: url)
    }

    func availableApps(for url: URL) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        let candidates = (perFileApp(for: url).map { [$0] } ?? [])
            + (systemDefaultApp(for: url).map { [$0] } ?? [])
            + NSWorkspace.shared.urlsForApplications(toOpen: url)
        for app in candidates {
            let path = app.standardizedFileURL.path
            if seen.insert(path).inserted {
                result.append(app)
            }
        }
        return result.sorted { displayName(for: $0).localizedCaseInsensitiveCompare(displayName(for: $1)) == .orderedAscending }
    }

    func displayName(for appURL: URL) -> String {
        FileManager.default.displayName(atPath: appURL.path)
            .replacingOccurrences(of: ".app", with: "")
    }

    func setGlobalDefaultApp(_ appURL: URL, for url: URL) async throws {
        let values = try url.resourceValues(forKeys: [.contentTypeKey])
        guard let type = values.contentType else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                          userInfo: [NSLocalizedDescriptionKey: "Could not determine the file type for this item."])
        }
        do {
            try await NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: type)
            setPerFileApp(nil, for: url)
        } catch {
            // Fall back to CoreServices bundle-ID binding for apps that don't declare the exact UTType.
            if let bundleID = Bundle(url: appURL)?.bundleIdentifier {
                let status = LSSetDefaultRoleHandlerForContentType(type.identifier as CFString, .all, bundleID as CFString)
                if status == noErr {
                    setPerFileApp(nil, for: url)
                    return
                }
            }
            throw error
        }
    }

    /// Opens a local file using its per-file override if configured, otherwise falls back to macOS default.
    func openFile(_ url: URL) -> Bool {
        if let customApp = perFileApp(for: url) {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([url], withApplicationAt: customApp, configuration: config)
            return true
        }
        return NSWorkspace.shared.open(url)
    }
}
