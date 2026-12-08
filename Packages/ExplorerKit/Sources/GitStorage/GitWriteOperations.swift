import Foundation

public struct GitBranchSummary: Identifiable, Equatable, Sendable {
    public let name: String
    public let isCurrent: Bool
    public let isRemote: Bool
    public var id: String { name }
    public init(name: String, isCurrent: Bool, isRemote: Bool = false) {
        self.name = name
        self.isCurrent = isCurrent
        self.isRemote = isRemote
    }
}

public struct GitFileStatusEntry: Identifiable, Equatable, Hashable, Sendable {
    public let path: String
    public let originalPath: String?
    public let indexStatus: Character
    public let worktreeStatus: Character

    public var id: String { "\(indexStatus)\(worktreeStatus):\(path)" }
    public var isUntracked: Bool { indexStatus == "?" && worktreeStatus == "?" }
    public var isStaged: Bool { !isUntracked && indexStatus != " " && indexStatus != "!" }
    public var isUnstaged: Bool { isUntracked || (worktreeStatus != " " && worktreeStatus != "!") }

    public var stagedBadge: String {
        switch indexStatus {
        case "A": "A"
        case "M": "M"
        case "D": "D"
        case "R": "R"
        case "C": "C"
        case "U": "U"
        default: String(indexStatus)
        }
    }

    public var unstagedBadge: String {
        if isUntracked { return "?" }
        switch worktreeStatus {
        case "M": return "M"
        case "D": return "D"
        case "U": return "U"
        default: return String(worktreeStatus)
        }
    }

    public init(path: String, originalPath: String? = nil, indexStatus: Character, worktreeStatus: Character) {
        self.path = path
        self.originalPath = originalPath
        self.indexStatus = indexStatus
        self.worktreeStatus = worktreeStatus
    }
}

public struct GitWriteResult: Equatable, Sendable {
    public let summary: String
    public init(summary: String) { self.summary = summary }
}

public enum GitWriteFailure: Error, LocalizedError, Sendable {
    case gitUnavailable
    case invalidRepository
    case emptyMessage
    case invalidBranchName
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .gitUnavailable: return "Git command-line tools are not available on this Mac."
        case .invalidRepository: return "This folder is not inside a Git working tree."
        case .emptyMessage: return "Enter a commit message before committing."
        case .invalidBranchName: return "Enter a valid branch name without spaces or control characters."
        case .commandFailed(let detail): return detail.isEmpty ? "Git declined the requested operation." : detail
        }
    }
}

/// Explicit, user-initiated Git write operations using non-shell `Process` argument arrays.
public enum GitWriteOperations {
    private static let gitExecutable = URL(fileURLWithPath: "/usr/bin/git")

    public static func stageAll(in repositoryRoot: URL) async throws -> GitWriteResult {
        _ = try await run(["add", "-A"], in: repositoryRoot)
        return GitWriteResult(summary: "Staged all working tree changes.")
    }

    public static func stage(paths: [String], in repositoryRoot: URL) async throws -> GitWriteResult {
        let valid = paths.filter { !$0.isEmpty && !$0.contains("\0") }
        guard !valid.isEmpty else { throw GitWriteFailure.commandFailed("Select at least one file to stage.") }
        _ = try await run(["add", "--"] + valid, in: repositoryRoot)
        return GitWriteResult(summary: valid.count == 1 ? "Staged \(valid[0])." : "Staged \(valid.count) files.")
    }

    public static func unstageAll(in repositoryRoot: URL) async throws -> GitWriteResult {
        do {
            _ = try await run(["reset", "HEAD", "--"], in: repositoryRoot)
        } catch {
            // Unborn HEAD (no commits yet) rejects `reset HEAD`; fall back to clearing index.
            _ = try await run(["rm", "-r", "--cached", "--", "."], in: repositoryRoot)
        }
        return GitWriteResult(summary: "Unstaged all changes.")
    }

    public static func unstage(paths: [String], in repositoryRoot: URL) async throws -> GitWriteResult {
        let valid = paths.filter { !$0.isEmpty && !$0.contains("\0") }
        guard !valid.isEmpty else { throw GitWriteFailure.commandFailed("Select at least one file to unstage.") }
        do {
            _ = try await run(["reset", "HEAD", "--"] + valid, in: repositoryRoot)
        } catch {
            _ = try await run(["rm", "--cached", "--"] + valid, in: repositoryRoot)
        }
        return GitWriteResult(summary: valid.count == 1 ? "Unstaged \(valid[0])." : "Unstaged \(valid.count) files.")
    }

    public static func discardChanges(relativePath: String, untracked: Bool = false, in repositoryRoot: URL) async throws -> GitWriteResult {
        guard !relativePath.isEmpty, !relativePath.contains("\0") else {
            throw GitWriteFailure.commandFailed("Invalid file path.")
        }
        if untracked {
            let flags = relativePath.hasSuffix("/") ? "-fd" : "-f"
            _ = try await run(["clean", flags, "--", relativePath], in: repositoryRoot)
        } else {
            _ = try await run(["checkout", "--", relativePath], in: repositoryRoot)
        }
        return GitWriteResult(summary: "Discarded changes in \(relativePath).")
    }

    public static func diff(for relativePath: String, staged: Bool, untracked: Bool, in repositoryRoot: URL) async throws -> String {
        guard !relativePath.isEmpty, !relativePath.contains("\0") else { return "" }
        if untracked && !staged {
            let fileURL = repositoryRoot.appendingPathComponent(relativePath)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), isDir.boolValue {
                return "Untracked directory: \(relativePath)"
            }
            guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return "" }
            defer { try? handle.close() }
            let data = (try? handle.read(upToCount: 64 * 1024)) ?? Data()
            if data.contains(0) { return "Binary untracked file (\(data.count) bytes sampled)." }
            let text = String(decoding: data, as: UTF8.self)
            let lines = text.components(separatedBy: "\n").map { "+\($0)" }.joined(separator: "\n")
            return "--- /dev/null\n+++ b/\(relativePath)\n@@ -0,0 +1 @@\n\(lines)"
        }
        var args = ["diff", "--no-color"]
        if staged { args.append("--cached") }
        args += ["--", relativePath]
        return try await runRaw(args, in: repositoryRoot)
    }

    public static func commit(message: String, amend: Bool = false, in repositoryRoot: URL) async throws -> GitWriteResult {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw GitWriteFailure.emptyMessage }
        var args = ["commit"]
        if amend { args.append("--amend") }
        args += ["-m", trimmed]
        let output = try await run(args, in: repositoryRoot)
        let firstLine = output.split(separator: "\n").first.map(String.init) ?? (amend ? "Amended previous commit." : "Committed staged changes.")
        return GitWriteResult(summary: firstLine)
    }

    public static func lastCommitMessage(in repositoryRoot: URL) async -> String? {
        try? await run(["log", "-1", "--pretty=%B"], in: repositoryRoot)
    }

    public static func listBranches(in repositoryRoot: URL) async throws -> [GitBranchSummary] {
        let output = try await run(["branch", "--format=%(HEAD)|%(refname:short)"], in: repositoryRoot)
        return output.split(separator: "\n").compactMap { rawLine in
            let parts = rawLine.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let name = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            return GitBranchSummary(name: name, isCurrent: parts[0] == "*")
        }
    }

    public static func checkoutBranch(_ branch: String, in repositoryRoot: URL) async throws -> GitWriteResult {
        let trimmed = try validateBranchName(branch)
        _ = try await run(["checkout", trimmed], in: repositoryRoot)
        return GitWriteResult(summary: "Switched to branch “\(trimmed)”.")
    }

    public static func createBranch(_ branch: String, in repositoryRoot: URL) async throws -> GitWriteResult {
        let trimmed = try validateBranchName(branch)
        _ = try await run(["checkout", "-b", trimmed], in: repositoryRoot)
        return GitWriteResult(summary: "Created and switched to branch “\(trimmed)”.")
    }

    public static func stashPush(message: String? = nil, in repositoryRoot: URL) async throws -> GitWriteResult {
        var args = ["stash", "push"]
        if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args += ["-m", message.trimmingCharacters(in: .whitespacesAndNewlines)]
        }
        let out = try await run(args, in: repositoryRoot)
        return GitWriteResult(summary: out.split(separator: "\n").first.map(String.init) ?? "Stashed working changes.")
    }

    public static func stashPop(in repositoryRoot: URL) async throws -> GitWriteResult {
        let out = try await run(["stash", "pop"], in: repositoryRoot)
        return GitWriteResult(summary: out.split(separator: "\n").first.map(String.init) ?? "Popped latest stash.")
    }

    public static func pull(in repositoryRoot: URL) async throws -> GitWriteResult {
        let out = try await run(["pull", "--ff-only"], in: repositoryRoot)
        return GitWriteResult(summary: out.split(separator: "\n").first.map(String.init) ?? "Pulled latest changes.")
    }

    public static func push(in repositoryRoot: URL) async throws -> GitWriteResult {
        let out = try await run(["push"], in: repositoryRoot)
        return GitWriteResult(summary: out.split(separator: "\n").first.map(String.init) ?? "Pushed commits to remote.")
    }

    public static func statusSummary(in repositoryRoot: URL) async throws -> [String] {
        let raw = try await runRaw(["status", "--short"], in: repositoryRoot)
        return raw
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }
    }

    /// Parses `git status --porcelain=v1 -z` without trimming leading status spaces
    /// so `" M file"` (unstaged) is never corrupted into `"M file"` (staged).
    public static func structuredStatus(in repositoryRoot: URL) async throws -> [GitFileStatusEntry] {
        let raw = try await runRaw(["status", "--porcelain=v1", "-z", "-uall"], in: repositoryRoot)
        let records = raw.split(separator: "\0", omittingEmptySubsequences: false)
        var entries: [GitFileStatusEntry] = []
        var idx = 0
        while idx < records.count {
            let rec = records[idx]
            idx += 1
            guard rec.count >= 4 else { continue }
            let chars = Array(rec)
            let x = chars[0]
            let y = chars[1]
            guard chars[2] == " " else { continue }
            let path = String(chars[3...])
            var origPath: String?
            if (x == "R" || x == "C" || y == "R" || y == "C"), idx < records.count {
                let next = String(records[idx])
                if !next.isEmpty { origPath = next }
                idx += 1
            }
            entries.append(GitFileStatusEntry(path: path, originalPath: origPath, indexStatus: x, worktreeStatus: y))
        }
        return entries
    }

    private static func validateBranchName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              !trimmed.contains(".."),
              !trimmed.contains("\0"),
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw GitWriteFailure.invalidBranchName
        }
        return trimmed
    }

    private static func run(_ arguments: [String], in directory: URL) async throws -> String {
        let raw = try await runRaw(arguments, in: directory)
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func runRaw(_ arguments: [String], in directory: URL) async throws -> String {
        guard FileManager.default.isExecutableFile(atPath: gitExecutable.path) else {
            throw GitWriteFailure.gitUnavailable
        }
        guard FileManager.default.fileExists(atPath: directory.path) else {
            throw GitWriteFailure.invalidRepository
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = gitExecutable
                process.arguments = arguments
                process.currentDirectoryURL = directory
                var env = ProcessInfo.processInfo.environment
                env["GIT_TERMINAL_PROMPT"] = "0"
                process.environment = env
                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe

                final class PipeBox: @unchecked Sendable {
                    var data = Data()
                }
                let outBox = PipeBox()
                let errBox = PipeBox()
                let group = DispatchGroup()

                do {
                    try process.run()
                    // Drain stdout and stderr concurrently so >64 KiB outputs never deadlock.
                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }
                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }
                    process.waitUntilExit()
                    group.wait()

                    let outText = String(decoding: outBox.data, as: UTF8.self)
                    let errText = String(decoding: errBox.data, as: UTF8.self)
                    if process.terminationStatus == 0 {
                        let outTrimmed = outText.trimmingCharacters(in: .whitespacesAndNewlines)
                        continuation.resume(returning: outTrimmed.isEmpty ? errText : outText)
                    } else {
                        let detail = errText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? outText.trimmingCharacters(in: .whitespacesAndNewlines)
                            : errText.trimmingCharacters(in: .whitespacesAndNewlines)
                        continuation.resume(throwing: GitWriteFailure.commandFailed(String(detail.prefix(400))))
                    }
                } catch {
                    continuation.resume(throwing: GitWriteFailure.commandFailed(error.localizedDescription))
                }
            }
        }
    }
}
