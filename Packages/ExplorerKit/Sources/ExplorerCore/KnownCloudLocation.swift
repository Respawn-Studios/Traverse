import Foundation

/// A conservative path hint shared by preview and local text copy. A folder
/// outside these locations can still be synchronized by another application.
public enum KnownCloudLocation {
    private static let components: Set<String> = ["cloudstorage", "mobile documents", "fileprovider"]

    public static func contains(_ url: URL) -> Bool {
        url.isFileURL && url.pathComponents.contains { components.contains($0.lowercased()) }
    }

    /// A chosen root extends the path hint for this action. Match whole
    /// components so a nearby local folder with a similar name stays eligible.
    public static func contains(_ url: URL, including chosenRoots: [URL]) -> Bool {
        if contains(url) { return true }
        guard url.isFileURL else { return false }
        let path = url.pathComponents
        return chosenRoots.contains { root in
            root.isFileURL && path.starts(with: root.pathComponents) {
                $0.caseInsensitiveCompare($1) == .orderedSame
            }
        }
    }
}
