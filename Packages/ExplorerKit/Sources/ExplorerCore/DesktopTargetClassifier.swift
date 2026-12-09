import CoreGraphics
import Foundation
import UniformTypeIdentifiers

/// Pure, fail-open allowlist for Desktop double-click targets.
/// Returns a resolved local URL ONLY for genuine non-package directories and
/// mounted volumes; returns `nil` for everything else so Finder / macOS handles
/// the double-click natively.
public enum DesktopTargetClassifier {
    public static let excludedExtensions: Set<String> = [
        "app", "appex", "pkg", "mpkg", "dmg", "sparseimage", "sparsebundle", "iso", "img", "cdr",
        "fpbf", "savedsearch", "webloc", "inetloc", "fileloc", "terminal", "command",
        "scpt", "scptd", "workflow", "action", "prefpane", "qlgenerator", "mdimporter",
        "plugin", "bundle", "framework", "kext", "xpc",
        "xcodeproj", "xcworkspace", "playground",
        "rtfd", "pages", "numbers", "key", "band", "logicx", "fcpbundle",
        "photoslibrary", "tvlibrary", "musiclibrary", "localized",
    ]

    public static func classify(_ rawURL: URL, desktopURL: URL?) -> URL? {
        guard (try? IncomingFolderURLs.admit([rawURL])) != nil else { return nil }
        let desktopPath = desktopURL?.standardizedFileURL.path
        if let desktopPath, rawURL.standardizedFileURL.path == desktopPath {
            return nil
        }

        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isPackageKey,
            .isVolumeKey,
            .isAliasFileKey,
            .isSymbolicLinkKey,
            .isApplicationKey,
            .contentTypeKey,
        ]
        guard let initialValues = try? rawURL.resourceValues(forKeys: keys) else {
            return nil
        }

        let targetURL: URL
        let values: URLResourceValues

        if initialValues.isAliasFile == true || initialValues.isSymbolicLink == true {
            guard let resolved = try? URL(
                resolvingAliasFileAt: rawURL,
                options: [.withoutUI, .withoutMounting]
            ) else {
                return nil
            }
            if let desktopPath, resolved.standardizedFileURL.path == desktopPath {
                return nil
            }
            guard (try? IncomingFolderURLs.admit([resolved])) != nil,
                  let resolvedValues = try? resolved.resourceValues(forKeys: keys) else {
                return nil
            }
            targetURL = resolved
            values = resolvedValues
        } else {
            targetURL = rawURL
            values = initialValues
        }

        let ext = targetURL.pathExtension.lowercased()
        if excludedExtensions.contains(ext) {
            return nil
        }

        if values.isPackage == true || values.isApplication == true {
            return nil
        }

        if let utType = values.contentType {
            if utType.conforms(to: .package)
                || utType.conforms(to: .bundle)
                || utType.conforms(to: .application)
                || utType.conforms(to: .diskImage)
                || utType.conforms(to: .archive)
                || utType.conforms(to: .aliasFile) {
                return nil
            }
        }

        let isTrueFolder = values.isDirectory == true
        let isMountedVolume = values.isVolume == true
        return (isTrueFolder || isMountedVolume) ? targetURL : nil
    }
}

/// Pure representation of an Accessibility ancestor node sampled from a click.
public struct DesktopAccessibilityNode: Sendable, Equatable {
    public let role: String?
    public let subrole: String?
    public let roleDescription: String?
    public let description: String?
    public let url: URL?
    public let frame: CGRect?

    public init(
        role: String? = nil,
        subrole: String? = nil,
        roleDescription: String? = nil,
        description: String? = nil,
        url: URL? = nil,
        frame: CGRect? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.roleDescription = roleDescription
        self.description = description
        self.url = url
        self.frame = frame
    }
}

/// Pure, testable Accessibility tree filter for Finder's Desktop plane.
public enum DesktopAccessibilityFilter {
    public static let disallowedHitRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox",
        "AXMenu", "AXMenuItem", "AXMenuBar",
        "AXSheet", "AXPopover", "AXButton", "AXCheckBox", "AXPopUpButton",
    ]

    public static let containerRoles: Set<String> = [
        "AXScrollArea", "AXList", "AXTable", "AXOutline", "AXWindow", "AXApplication",
    ]

    private static let nonDesktopWindowSubroles: Set<String> = [
        "AXStandardWindow", "AXDialog", "AXFloatingWindow", "AXSystemDialog",
    ]

    public static func isInsideDesktop(chain: [DesktopAccessibilityNode]) -> Bool {
        for node in chain {
            if let subrole = node.subrole, nonDesktopWindowSubroles.contains(subrole) {
                return false
            }
        }
        for node in chain {
            if node.subrole == "AXDesktop" {
                return true
            }
            if node.role == "AXScrollArea",
               node.roleDescription?.lowercased() == "desktop"
                || node.description?.lowercased() == "desktop" {
                return true
            }
        }
        return false
    }

    public static func extractIconURL(chain: [DesktopAccessibilityNode], clickPoint: CGPoint) -> URL? {
        guard let hit = chain.first else { return nil }
        if let hitRole = hit.role, disallowedHitRoles.contains(hitRole) {
            return nil
        }
        guard isInsideDesktop(chain: chain) else { return nil }

        for node in chain.prefix(3) {
            if let role = node.role, disallowedHitRoles.contains(role) || containerRoles.contains(role) {
                break
            }
            if node.subrole == "AXDesktop" {
                break
            }
            if let url = node.url {
                if let frame = node.frame, !frame.insetBy(dx: -4, dy: -4).contains(clickPoint) {
                    return nil
                }
                return url
            }
        }
        return nil
    }
}

/// Modifier & click-count filter for Desktop double-click interception.
/// Ignores Caps Lock and Fn; Option+double-click passes through to Finder.
public enum DesktopClickModifierPolicy {
    public static func shouldInspect(
        clickState: Int64,
        command: Bool,
        option: Bool,
        control: Bool,
        shift: Bool
    ) -> Bool {
        clickState == 2 && !command && !option && !control && !shift
    }
}
