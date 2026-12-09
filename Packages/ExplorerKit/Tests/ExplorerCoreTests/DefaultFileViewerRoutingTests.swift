import CoreGraphics
import ExplorerCore
import Foundation
import Testing

@Suite struct DefaultFileViewerRoutingTests {
    private func makeFixtureRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("traverse-default-viewer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func desktopTargetClassifierAllowsOnlyFoldersAndMountedVolumes() throws {
        let root = try makeFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let desktop = root.appendingPathComponent("Desktop", isDirectory: true)
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)

        let realFolder = desktop.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)

        let textFile = desktop.appendingPathComponent("notes.txt")
        let zipFile = desktop.appendingPathComponent("release.zip")
        let dmgFile = desktop.appendingPathComponent("Traverse.dmg")
        let pkgFile = desktop.appendingPathComponent("Installer.pkg")
        let savedSearch = desktop.appendingPathComponent("Recent.savedSearch")
        let webloc = desktop.appendingPathComponent("Site.webloc")
        for file in [textFile, zipFile, dmgFile, pkgFile, savedSearch, webloc] {
            try Data("fixture".utf8).write(to: file)
        }

        // Disguised directory bundles & Finder virtual folders
        let appBundle = desktop.appendingPathComponent("Sample.app", isDirectory: true)
        let xcodeproj = desktop.appendingPathComponent("Demo.xcodeproj", isDirectory: true)
        let rtfdPkg = desktop.appendingPathComponent("Rich.rtfd", isDirectory: true)
        let burnFolder = desktop.appendingPathComponent("Disc.fpbf", isDirectory: true)
        for bundle in [appBundle, xcodeproj, rtfdPkg, burnFolder] {
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        }

        // Symlinks
        let folderLink = desktop.appendingPathComponent("Projects Link")
        let fileLink = desktop.appendingPathComponent("Notes Link")
        let appLink = desktop.appendingPathComponent("Sample App Link")
        let brokenLink = desktop.appendingPathComponent("Broken Link")
        try FileManager.default.createSymbolicLink(at: folderLink, withDestinationURL: realFolder)
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: textFile)
        try FileManager.default.createSymbolicLink(at: appLink, withDestinationURL: appBundle)
        try FileManager.default.createSymbolicLink(
            at: brokenLink,
            withDestinationURL: root.appendingPathComponent("DoesNotExist")
        )

        // Finder alias (bookmark file) to folder and to file
        let folderAlias = desktop.appendingPathComponent("Projects Alias")
        let fileAlias = desktop.appendingPathComponent("Notes Alias")
        let folderBookmark = try realFolder.bookmarkData(
            options: .suitableForBookmarkFile,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let fileBookmark = try textFile.bookmarkData(
            options: .suitableForBookmarkFile,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        try URL.writeBookmarkData(folderBookmark, to: folderAlias)
        try URL.writeBookmarkData(fileBookmark, to: fileAlias)

        // Allowed: real folder, mounted volume (/), symlink to folder, Finder alias to folder
        #expect(DesktopTargetClassifier.classify(realFolder, desktopURL: desktop)?.standardizedFileURL.path == realFolder.standardizedFileURL.path)
        #expect(DesktopTargetClassifier.classify(URL(fileURLWithPath: "/", isDirectory: true), desktopURL: desktop)?.path == "/")
        #expect(DesktopTargetClassifier.classify(folderLink, desktopURL: desktop)?.resolvingSymlinksInPath().path == realFolder.resolvingSymlinksInPath().path)
        #expect(DesktopTargetClassifier.classify(folderAlias, desktopURL: desktop)?.resolvingSymlinksInPath().path == realFolder.resolvingSymlinksInPath().path)

        // Rejected: Desktop wallpaper itself
        #expect(DesktopTargetClassifier.classify(desktop, desktopURL: desktop) == nil)

        // Rejected: files, archives, disk images, installers, smart/burn folders, packages, bundles
        for rejected in [textFile, zipFile, dmgFile, pkgFile, savedSearch, webloc, appBundle, xcodeproj, rtfdPkg, burnFolder] {
            #expect(DesktopTargetClassifier.classify(rejected, desktopURL: desktop) == nil, "Expected \(rejected.lastPathComponent) to be rejected")
        }

        // Rejected: symlinks/aliases to non-folders or broken targets
        for rejected in [fileLink, appLink, brokenLink, fileAlias] {
            #expect(DesktopTargetClassifier.classify(rejected, desktopURL: desktop) == nil, "Expected \(rejected.lastPathComponent) to be rejected")
        }

        // Rejected: remote URLs
        #expect(DesktopTargetClassifier.classify(URL(string: "smb://server/share")!, desktopURL: desktop) == nil)
        #expect(DesktopTargetClassifier.classify(URL(string: "https://example.com")!, desktopURL: desktop) == nil)
    }

    @Test func accessibilityFilterEnforcesDesktopContextFrameAndInlineRenameGuards() {
        let targetURL = URL(fileURLWithPath: "/Users/test/Desktop/Work", isDirectory: true)
        let iconFrame = CGRect(x: 100, y: 200, width: 80, height: 90)
        let insidePoint = CGPoint(x: 140, y: 245)
        let outsidePoint = CGPoint(x: 400, y: 400)

        let validDesktopChain: [DesktopAccessibilityNode] = [
            .init(role: "AXImage"),
            .init(role: "AXGroup", url: targetURL, frame: iconFrame),
            .init(role: "AXGroup", subrole: "AXDesktop"),
            .init(role: "AXScrollArea", roleDescription: "desktop"),
            .init(role: "AXApplication"),
        ]
        #expect(DesktopAccessibilityFilter.extractIconURL(chain: validDesktopChain, clickPoint: insidePoint) == targetURL)
        #expect(DesktopAccessibilityFilter.extractIconURL(chain: validDesktopChain, clickPoint: outsidePoint) == nil)

        // Inline rename text field must NEVER be hijacked
        let renameChain: [DesktopAccessibilityNode] = [
            .init(role: "AXTextField"),
            .init(role: "AXGroup", url: targetURL, frame: iconFrame),
            .init(role: "AXGroup", subrole: "AXDesktop"),
        ]
        #expect(DesktopAccessibilityFilter.extractIconURL(chain: renameChain, clickPoint: insidePoint) == nil)

        // Regular Finder window must NEVER be hijacked
        let finderWindowChain: [DesktopAccessibilityNode] = [
            .init(role: "AXGroup", url: targetURL, frame: iconFrame),
            .init(role: "AXScrollArea"),
            .init(role: "AXWindow", subrole: "AXStandardWindow"),
            .init(role: "AXApplication"),
        ]
        #expect(DesktopAccessibilityFilter.extractIconURL(chain: finderWindowChain, clickPoint: insidePoint) == nil)

        // Empty Desktop wallpaper container must NEVER be hijacked
        let wallpaperChain: [DesktopAccessibilityNode] = [
            .init(role: "AXScrollArea", subrole: "AXDesktop", roleDescription: "desktop", url: URL(fileURLWithPath: "/Users/test/Desktop")),
            .init(role: "AXApplication"),
        ]
        #expect(DesktopAccessibilityFilter.extractIconURL(chain: wallpaperChain, clickPoint: insidePoint) == nil)

        // Modifier policy: only unmodified double-click (Caps Lock ignored, Option/Cmd/Ctrl/Shift pass through)
        #expect(DesktopClickModifierPolicy.shouldInspect(clickState: 2, command: false, option: false, control: false, shift: false))
        #expect(!DesktopClickModifierPolicy.shouldInspect(clickState: 1, command: false, option: false, control: false, shift: false))
        #expect(!DesktopClickModifierPolicy.shouldInspect(clickState: 3, command: false, option: false, control: false, shift: false))
        #expect(!DesktopClickModifierPolicy.shouldInspect(clickState: 2, command: false, option: true, control: false, shift: false))
        #expect(!DesktopClickModifierPolicy.shouldInspect(clickState: 2, command: true, option: false, control: false, shift: false))
        #expect(!DesktopClickModifierPolicy.shouldInspect(clickState: 2, command: false, option: false, control: true, shift: false))
        #expect(!DesktopClickModifierPolicy.shouldInspect(clickState: 2, command: false, option: false, control: false, shift: true))
    }

    @Test func externalFileViewerRoutingSeparatesRevealAndOpenWithoutLaunchingEditorOrArchives() throws {
        let root = try makeFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let subfolder = downloads.appendingPathComponent("Extracted", isDirectory: true)
        let appBundle = downloads.appendingPathComponent("Slack.app", isDirectory: true)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appBundle, withIntermediateDirectories: true)

        let zipFile = downloads.appendingPathComponent("Traverse.zip")
        let jsonFile = downloads.appendingPathComponent("config.json")
        try Data("zip".utf8).write(to: zipFile)
        try Data("{}".utf8).write(to: jsonFile)

        let folderLink = root.appendingPathComponent("Extracted Link")
        let fileLink = root.appendingPathComponent("Config Link")
        try FileManager.default.createSymbolicLink(at: folderLink, withDestinationURL: subfolder)
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: jsonFile)

        // Reveal intent (Chrome "Show in Finder", open -R): groups sibling files into one parent reveal
        let revealGrouped = ExternalFileViewerRouting.plan(urls: [zipFile, jsonFile, appBundle], intent: .reveal)
        #expect(revealGrouped == [.revealItems(folder: downloads, items: [zipFile, jsonFile, appBundle])])

        // Reveal intent on subfolder reveals subfolder inside parent Downloads
        let revealSubfolder = ExternalFileViewerRouting.plan(urls: [subfolder], intent: .reveal)
        #expect(revealSubfolder == [.revealItems(folder: downloads, items: [subfolder])])

        // Reveal intent on root volume opens root directly
        let revealRoot = ExternalFileViewerRouting.plan(urls: [URL(fileURLWithPath: "/", isDirectory: true)], intent: .reveal)
        #expect(revealRoot == [.openFolder(URL(fileURLWithPath: "/", isDirectory: true))])

        // openOrReveal (application(_:open:)): folder opens directly, file/package reveals in parent
        #expect(ExternalFileViewerRouting.plan(urls: [subfolder], intent: .openOrReveal) == [.openFolder(subfolder)])
        #expect(ExternalFileViewerRouting.plan(urls: [zipFile], intent: .openOrReveal) == [.revealItems(folder: downloads, items: [zipFile])])
        #expect(ExternalFileViewerRouting.plan(urls: [appBundle], intent: .openOrReveal) == [.revealItems(folder: downloads, items: [appBundle])])

        // openOrReveal on symlink to folder opens resolved folder; symlink to file reveals symlink in its own parent
        let openFolderLink = ExternalFileViewerRouting.plan(urls: [folderLink], intent: .openOrReveal)
        #expect(openFolderLink.count == 1)
        if case .openFolder(let target) = openFolderLink.first {
            #expect(target.resolvingSymlinksInPath().path == subfolder.resolvingSymlinksInPath().path)
        } else {
            Issue.record("Expected symlink to folder to open resolved folder")
        }
        #expect(ExternalFileViewerRouting.plan(urls: [fileLink], intent: .openOrReveal) == [.revealItems(folder: root, items: [fileLink])])
    }
}
