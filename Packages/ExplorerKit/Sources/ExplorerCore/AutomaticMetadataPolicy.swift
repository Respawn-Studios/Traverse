import Foundation

/// A shared boundary for automatic search/completion. This does not change
/// explicit ordinary browsing or grant access to any filesystem location.
public enum AutomaticMetadataPolicy {
    private static let credentialComponents: Set<String> = [
        ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".netrc", ".npmrc", ".pypirc",
        "keychains", "credentials", "secrets"
    ]
    public static func excludes(_ url: URL) -> Bool {
        url.standardizedFileURL.pathComponents.contains(where: excludesComponent)
    }
    public static func excludesComponent(_ component: String) -> Bool {
        let folded = component.lowercased(with: Locale(identifier: "en_US_POSIX"))
        return credentialComponents.contains(folded)
            || isRecoveryArea(folded)
            || ExternalCopyStorageNames.containsComponent(component)
    }

    private static func isRecoveryArea(_ name: String) -> Bool {
        let prefix = ".mac-explorer-recovery-"
        guard name.hasPrefix(prefix) else { return false }
        let suffix = name.dropFirst(prefix.count)
        return suffix.utf8.count == 36 && UUID(uuidString: String(suffix)) != nil
    }

    public static func excludesProjectText(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased(with: Locale(identifier: "en_US_POSIX"))
        return excludes(url) || isEnvironmentFile(name) || name == ".gitconfig"
            || url.pathComponents.contains { $0.caseInsensitiveCompare(".git") == .orderedSame }
    }

    public static func isEnvironmentFile(_ filename: String) -> Bool {
        let name = filename.lowercased(with: Locale(identifier: "en_US_POSIX"))
        return name.hasSuffix(".env") || name.hasPrefix(".env.")
    }
}

/// These exact prefixes and UUIDs identify names reserved by the external APFS
/// Copy worker. The name alone never establishes ownership of the directory.
package enum ExternalCopyStorageNames {
    package static let rootPrefix = ".traverse-copy-storage-"
    package static let reservationPrefix = ".traverse-copy-setup-"

    package static func isReservedPath(_ url: URL) -> Bool {
        url.pathComponents.contains(where: containsComponent)
    }

    package static func containsComponent(_ component: String) -> Bool {
        guard component.first == "." else { return false }
        let name = component.lowercased(with: Locale(identifier: "en_US_POSIX"))
        for prefix in [rootPrefix, reservationPrefix] where name.hasPrefix(prefix) {
            let suffix = name.dropFirst(prefix.count)
            return suffix.utf8.count == 36 && UUID(uuidString: String(suffix)) != nil
        }
        return false
    }
}
