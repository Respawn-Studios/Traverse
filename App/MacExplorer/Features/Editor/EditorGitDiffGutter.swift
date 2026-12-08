import AppKit
import Foundation
import os

enum EditorGitLineChange: Sendable, Equatable {
    case added, modified, deleted

    var color: NSColor {
        switch self {
        case .added: return NSColor.systemGreen.withAlphaComponent(0.82)
        case .modified: return NSColor.systemBlue.withAlphaComponent(0.82)
        case .deleted: return NSColor.systemRed.withAlphaComponent(0.82)
        }
    }
}

/// Computes line-level diff markers between the current editor buffer and `git HEAD`
/// strictly off the main actor with concurrent pipe draining, bounded output,
/// symlink canonicalization, and lightweight `HEAD` text caching.
enum EditorGitDiffGutter {
    private static let maximumHeadBytes = 2 * 1024 * 1024
    private static let maximumDiffLines = 8_000

    private struct CacheKey: Hashable, Sendable {
        let resolvedPath: String
        let headToken: String
    }

    private actor HeadCache {
        static let shared = HeadCache()
        private var entries: [CacheKey: String?] = [:]
        private var order: [CacheKey] = []
        private let limit = 64

        func cached(for key: CacheKey) -> (hit: Bool, value: String?) {
            if let value = entries[key] {
                return (true, value)
            }
            return (false, nil)
        }

        func store(_ value: String?, for key: CacheKey) {
            if entries[key] == nil {
                order.append(key)
                if order.count > limit, let oldest = order.first {
                    order.removeFirst()
                    entries.removeValue(forKey: oldest)
                }
            }
            entries[key] = value
        }

        func invalidate(resolvedPath: String) {
            let matching = order.filter { $0.resolvedPath == resolvedPath }
            for key in matching {
                entries.removeValue(forKey: key)
            }
            order.removeAll { $0.resolvedPath == resolvedPath }
        }
    }

    static func invalidateCache(for fileURL: URL) async {
        guard fileURL.isFileURL else { return }
        let resolved = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
        await HeadCache.shared.invalidate(resolvedPath: resolved)
    }

    static func compute(for fileURL: URL, currentText: String, forceRefresh: Bool = false) async -> [Int: EditorGitLineChange] {
        guard fileURL.isFileURL else { return [:] }
        let resolvedURL = fileURL.resolvingSymlinksInPath().standardizedFileURL
        if forceRefresh {
            await HeadCache.shared.invalidate(resolvedPath: resolvedURL.path)
        }
        return await Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return [:] }
            guard let headText = await readGitHeadVersionCached(of: resolvedURL), !Task.isCancelled else { return [:] }
            return diffLines(baseline: headText, current: currentText)
        }.value
    }

    private static func readGitHeadVersionCached(of resolvedFileURL: URL) async -> String? {
        let dir = resolvedFileURL.deletingLastPathComponent()
        let token = gitHeadStamp(near: dir)
        let key = CacheKey(resolvedPath: resolvedFileURL.path, headToken: token)
        if !token.isEmpty {
            let lookup = await HeadCache.shared.cached(for: key)
            if lookup.hit { return lookup.value }
        }
        let fetched = readGitHeadVersion(of: resolvedFileURL)
        if !Task.isCancelled, !token.isEmpty {
            await HeadCache.shared.store(fetched, for: key)
        }
        return fetched
    }

    /// Walks upward for `.git` to build a cheap cache-invalidation stamp from `HEAD` and its target ref.
    private static func gitHeadStamp(near directory: URL) -> String {
        let fm = FileManager.default
        var cursor = directory
        for _ in 0..<24 {
            let dotGit = cursor.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
                let gitDir: URL
                if isDir.boolValue {
                    gitDir = dotGit
                } else if let text = try? String(contentsOf: dotGit, encoding: .utf8),
                          text.hasPrefix("gitdir:") {
                    let raw = text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                    gitDir = URL(fileURLWithPath: raw, relativeTo: cursor).standardizedFileURL
                } else {
                    return ""
                }
                let commonDir: URL
                let commonDirFile = gitDir.appendingPathComponent("commondir")
                if let relCommon = try? String(contentsOf: commonDirFile, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines), !relCommon.isEmpty {
                    commonDir = URL(fileURLWithPath: relCommon, relativeTo: gitDir).standardizedFileURL
                } else {
                    commonDir = gitDir
                }
                let headFile = gitDir.appendingPathComponent("HEAD")
                guard let headContent = try? String(contentsOf: headFile, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines) else { return "" }
                if headContent.hasPrefix("ref:") {
                    let refRel = headContent.dropFirst("ref:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                    let refFile = commonDir.appendingPathComponent(refRel)
                    if let refHash = try? String(contentsOf: refFile, encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines), !refHash.isEmpty {
                        return refHash
                    }
                    let packed = commonDir.appendingPathComponent("packed-refs")
                    let mtime = (try? fm.attributesOfItem(atPath: packed.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                    return "\(headContent)#\(Int(mtime))"
                }
                return headContent
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        return ""
    }

    private static func readGitHeadVersion(of resolvedFileURL: URL) -> String? {
        let dir = resolvedFileURL.deletingLastPathComponent()
        guard let topLevel = runGit(["rev-parse", "--show-toplevel"], in: dir)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !topLevel.isEmpty else { return nil }
        let rootURL = URL(fileURLWithPath: topLevel).resolvingSymlinksInPath().standardizedFileURL
        let prefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard resolvedFileURL.path.hasPrefix(prefix) else { return nil }
        let relPath = String(resolvedFileURL.path.dropFirst(prefix.count))
        return runGit(["show", "HEAD:\(relPath)"], in: rootURL)
    }

    private static func runGit(_ args: [String], in directory: URL) -> String? {
        guard !Task.isCancelled else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = args
        process.currentDirectoryURL = directory
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice

        final class PipeState: @unchecked Sendable {
            let lock = OSAllocatedUnfairLock()
            var data = Data()
            var overflowed = false
        }
        let state = PipeState()
        let readGroup = DispatchGroup()
        let doneSemaphore = DispatchSemaphore(value: 0)

        process.terminationHandler = { _ in
            doneSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            return nil
        }

        // Drain stdout concurrently on a background queue so >64 KiB outputs never deadlock.
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { readGroup.leave() }
            let handle = outPipe.fileHandleForReading
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                let shouldTerminate: Bool = state.lock.withLock {
                    if state.overflowed { return false }
                    if state.data.count + chunk.count > maximumHeadBytes {
                        state.overflowed = true
                        state.data.removeAll(keepingCapacity: false)
                        return true
                    }
                    state.data.append(chunk)
                    return false
                }
                if shouldTerminate, process.isRunning {
                    process.terminate()
                    break
                }
            }
        }

        // Wait with bounded timeout and periodic cancellation checks (no busy-spin).
        let deadline = DispatchTime.now() + .seconds(2)
        var timedOutOrCancelled = false
        while true {
            if Task.isCancelled {
                timedOutOrCancelled = true
                break
            }
            let step = min(deadline, DispatchTime.now() + .milliseconds(50))
            if doneSemaphore.wait(timeout: step) == .success {
                break
            }
            if DispatchTime.now() >= deadline {
                timedOutOrCancelled = true
                break
            }
        }

        if timedOutOrCancelled {
            if process.isRunning { process.terminate() }
            _ = doneSemaphore.wait(timeout: .now() + .milliseconds(250))
            _ = readGroup.wait(timeout: .now() + .milliseconds(250))
            return nil
        }

        _ = readGroup.wait(timeout: .now() + .milliseconds(500))
        guard process.terminationStatus == 0 else { return nil }
        return state.lock.withLock {
            guard !state.overflowed else { return nil }
            return String(data: state.data, encoding: .utf8)
        }
    }

    /// Fast bounded line diff returning 0-based line indices in `current` mapped to change kind.
    /// Synchronizes `oldLines` removals and `newLines` insertions by hunk coordinates so
    /// multi-line insertions/deletions never shift or misclassify subsequent lines.
    static func diffLines(baseline: String, current: String) -> [Int: EditorGitLineChange] {
        var normalizedBaseline = baseline.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if normalizedBaseline.hasPrefix("\u{FEFF}") {
            normalizedBaseline.removeFirst()
        }
        let oldLines = normalizedBaseline.components(separatedBy: "\n")
        let newLines = current.components(separatedBy: "\n")
        if oldLines == newLines { return [:] }
        guard oldLines.count <= maximumDiffLines, newLines.count <= maximumDiffLines else { return [:] }

        let diff = newLines.difference(from: oldLines)
        var removedOld = Set<Int>()
        var insertedNew = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let offset, _, _): removedOld.insert(offset)
            case .insert(let offset, _, _): insertedNew.insert(offset)
            }
        }

        var marks: [Int: EditorGitLineChange] = [:]
        var oldIdx = 0
        var newIdx = 0
        while oldIdx < oldLines.count || newIdx < newLines.count {
            let isRemoved = oldIdx < oldLines.count && removedOld.contains(oldIdx)
            let isInserted = newIdx < newLines.count && insertedNew.contains(newIdx)
            if !isRemoved && !isInserted {
                oldIdx += 1
                newIdx += 1
                continue
            }
            var remCount = 0
            while oldIdx < oldLines.count && removedOld.contains(oldIdx) {
                oldIdx += 1
                remCount += 1
            }
            let insStart = newIdx
            var insCount = 0
            while newIdx < newLines.count && insertedNew.contains(newIdx) {
                newIdx += 1
                insCount += 1
            }
            if remCount > 0 && insCount > 0 {
                for line in insStart..<(insStart + insCount) {
                    marks[line] = .modified
                }
            } else if insCount > 0 {
                for line in insStart..<(insStart + insCount) {
                    marks[line] = .added
                }
            } else if remCount > 0 {
                let anchor = min(max(0, insStart), max(0, newLines.count - 1))
                if marks[anchor] == nil {
                    marks[anchor] = .deleted
                }
            }
        }
        return marks
    }
}
