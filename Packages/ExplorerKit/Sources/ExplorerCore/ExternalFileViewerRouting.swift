import Foundation

/// Distinguishes general open handoffs (`application(_:open:)`, Desktop clicks)
/// from explicit reveal requests (`'misc'/'mvis'`, `activateFileViewerSelecting`, `open -R`).
public enum ExternalFileViewerIntent: Sendable {
    case openOrReveal
    case reveal
}

public enum ExternalFileViewerAction: Equatable, Sendable {
    case openFolder(URL)
    case revealItems(folder: URL, items: [URL])
}

/// Pure planner for external file-viewer requests. Never launches Traverse's
/// editor, opens archives, or descends into `.app` / package bundles.
public enum ExternalFileViewerRouting {
    public static func plan(
        urls: [URL],
        intent: ExternalFileViewerIntent,
        trashURL: URL? = nil
    ) -> [ExternalFileViewerAction] {
        guard let admitted = try? IncomingFolderURLs.admit(urls), !admitted.isEmpty else {
            return []
        }

        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isPackageKey,
            .isVolumeKey,
            .isAliasFileKey,
            .isSymbolicLinkKey,
            .isApplicationKey,
        ]
        let normalizedTrashPath = trashURL?.standardizedFileURL.path

        enum Draft {
            case open(URL)
            case reveal(folder: URL, items: [URL])
        }

        var drafts: [Draft] = []
        var openedFolderPaths: Set<String> = []
        var revealGroupIndexByFolderPath: [String: Int] = [:]

        func appendOpen(_ folder: URL) {
            let key = folder.standardizedFileURL.path
            guard openedFolderPaths.insert(key).inserted else { return }
            drafts.append(.open(folder))
        }

        func appendReveal(folder: URL, item: URL) {
            let folderKey = folder.standardizedFileURL.path
            if let existingIndex = revealGroupIndexByFolderPath[folderKey],
               case .reveal(let existingFolder, var existingItems) = drafts[existingIndex] {
                let itemPath = item.standardizedFileURL.path
                if !existingItems.contains(where: { $0.standardizedFileURL.path == itemPath }) {
                    existingItems.append(item)
                    drafts[existingIndex] = .reveal(folder: existingFolder, items: existingItems)
                }
            } else {
                revealGroupIndexByFolderPath[folderKey] = drafts.count
                drafts.append(.reveal(folder: folder, items: [item]))
            }
        }

        for raw in admitted {
            let standardizedPath = raw.standardizedFileURL.path
            let initialValues = try? raw.resourceValues(forKeys: keys)

            switch intent {
            case .openOrReveal:
                if initialValues?.isAliasFile == true || initialValues?.isSymbolicLink == true {
                    if let resolved = try? URL(resolvingAliasFileAt: raw, options: [.withoutUI, .withoutMounting]),
                       (try? IncomingFolderURLs.admit([resolved])) != nil,
                       let resolvedValues = try? resolved.resourceValues(forKeys: keys),
                       isBrowsableFolderOrVolume(resolvedValues) {
                        appendOpen(resolved)
                    } else if standardizedPath != "/" {
                        appendReveal(folder: raw.deletingLastPathComponent(), item: raw)
                    }
                    continue
                }

                if let values = initialValues, isBrowsableFolderOrVolume(values) {
                    appendOpen(raw)
                } else if standardizedPath == "/" {
                    appendOpen(raw)
                } else {
                    appendReveal(folder: raw.deletingLastPathComponent(), item: raw)
                }

            case .reveal:
                if standardizedPath == "/"
                    || (normalizedTrashPath != nil && standardizedPath == normalizedTrashPath) {
                    appendOpen(raw)
                    continue
                }
                if initialValues?.isVolume == true {
                    let parentPath = raw.deletingLastPathComponent().standardizedFileURL.path
                    if parentPath == "/Volumes" || parentPath == "/" {
                        appendOpen(raw)
                        continue
                    }
                }
                appendReveal(folder: raw.deletingLastPathComponent(), item: raw)
            }
        }

        return drafts.map { draft in
            switch draft {
            case .open(let folder):
                return .openFolder(folder)
            case .reveal(let folder, let items):
                return .revealItems(folder: folder, items: items)
            }
        }
    }

    private static func isBrowsableFolderOrVolume(_ values: URLResourceValues) -> Bool {
        if values.isPackage == true || values.isApplication == true {
            return false
        }
        return values.isDirectory == true || values.isVolume == true
    }
}
