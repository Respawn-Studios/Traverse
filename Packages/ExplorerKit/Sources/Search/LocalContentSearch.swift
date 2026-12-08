import Darwin
import ExplorerCore
import Foundation

public struct ContentSearchMatch: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let url: URL
    public let relativePath: String
    public let lineNumber: Int
    public let lineText: String

    public init(url: URL, relativePath: String, lineNumber: Int, lineText: String) {
        self.url = url
        self.relativePath = relativePath
        self.lineNumber = lineNumber
        self.lineText = lineText
    }
}

public struct ContentSearchOptions: Sendable {
    public var caseSensitive: Bool
    public var useRegex: Bool
    public var maxFileBytes: Int
    public var maxMatches: Int
    public var maxScannedFiles: Int
    public var maxDurationSeconds: TimeInterval
    public var skipHiddenAndBuildDirs: Bool

    public init(
        caseSensitive: Bool = false,
        useRegex: Bool = false,
        maxFileBytes: Int = 2 * 1024 * 1024,
        maxMatches: Int = 500,
        maxScannedFiles: Int = 20_000,
        maxDurationSeconds: TimeInterval = 15,
        skipHiddenAndBuildDirs: Bool = true
    ) {
        self.caseSensitive = caseSensitive
        self.useRegex = useRegex
        self.maxFileBytes = maxFileBytes
        self.maxMatches = maxMatches
        self.maxScannedFiles = maxScannedFiles
        self.maxDurationSeconds = maxDurationSeconds
        self.skipHiddenAndBuildDirs = skipHiddenAndBuildDirs
    }
}

public struct ContentSearchReport: Sendable {
    public let matches: [ContentSearchMatch]
    public let scannedFiles: Int
    public let truncated: Bool
}

/// Explicit user-initiated, zero-indexing streaming UTF-8 content search over a local directory.
/// Skips symlinks, binaries (NUL bytes), dataless cloud stubs, credential/privacy files,
/// cross-volume mounts, and files exceeding `maxFileBytes`.
public enum LocalContentSearch {
    private static let skippedDirectoryNames: Set<String> = [
        ".git", ".build", "node_modules", ".swiftpm", "DerivedData", "target", "__pycache__", ".venv"
    ]
    private static let privacyDirectoryNamesLowercased: Set<String> = [
        "keychains", "cloudstorage", "mobile documents", ".ssh", ".gnupg", ".aws", ".kube", ".azure", ".trash"
    ]
    private static let privacyFileNamesLowercased: Set<String> = [
        ".env", ".netrc", ".npmrc", ".pypirc", ".gitconfig", "credentials", "secrets"
    ]

    public static func search(
        query: String,
        in root: URL,
        options: ContentSearchOptions = .init()
    ) async throws -> ContentSearchReport {
        let trimmed = query.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else {
            return ContentSearchReport(matches: [], scannedFiles: 0, truncated: false)
        }
        let regex: NSRegularExpression?
        if options.useRegex {
            var rxOptions: NSRegularExpression.Options = []
            if !options.caseSensitive { rxOptions.insert(.caseInsensitive) }
            regex = try NSRegularExpression(pattern: trimmed, options: rxOptions)
        } else {
            regex = nil
        }

        let stdRoot = root.standardizedFileURL
        guard !MetadataObservation.isCredentialLocation(stdRoot) else {
            return ContentSearchReport(matches: [], scannedFiles: 0, truncated: false)
        }
        return try await Task.detached(priority: .userInitiated) {
            let previousIOPolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
            _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            defer {
                if previousIOPolicy >= 0 {
                    _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previousIOPolicy)
                }
            }
            let fm = FileManager.default
                var rootStat = stat()
                guard lstat(stdRoot.path, &rootStat) == 0 else {
                    return ContentSearchReport(matches: [], scannedFiles: 0, truncated: false)
                }
                let rootDevice = rootStat.st_dev
                let startUptime = ProcessInfo.processInfo.systemUptime
                var matches: [ContentSearchMatch] = []
                var scannedFiles = 0
                var truncated = false
                let keys: [URLResourceKey] = [
                    .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
                    .ubiquitousItemDownloadingStatusKey
                ]
                var enumOptions: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
                if options.skipHiddenAndBuildDirs { enumOptions.insert(.skipsHiddenFiles) }

                guard let enumerator = fm.enumerator(at: stdRoot, includingPropertiesForKeys: keys, options: enumOptions) else {
                    return ContentSearchReport(matches: [], scannedFiles: 0, truncated: false)
                }

                let rootPrefix = stdRoot.path.hasSuffix("/") ? stdRoot.path : stdRoot.path + "/"

                while let next = enumerator.nextObject() as? URL {
                    try Task.checkCancellation()
                    if scannedFiles >= options.maxScannedFiles
                        || ProcessInfo.processInfo.systemUptime - startUptime >= options.maxDurationSeconds {
                        truncated = true
                        break
                    }
                    let name = next.lastPathComponent
                    let lowerName = name.lowercased()
                    if MetadataObservation.isCredentialLocation(next)
                        || lowerName.hasPrefix(".mac-explorer-recovery-")
                        || lowerName.hasPrefix(".traverse-copy-storage-") {
                        enumerator.skipDescendants()
                        continue
                    }
                    guard let vals = try? next.resourceValues(forKeys: Set(keys)) else { continue }
                    if vals.isSymbolicLink == true {
                        if vals.isDirectory == true { enumerator.skipDescendants() }
                        continue
                    }
                    if vals.isDirectory == true {
                        var dirStat = stat()
                        if lstat(next.path, &dirStat) != 0 || dirStat.st_dev != rootDevice {
                            enumerator.skipDescendants()
                            continue
                        }
                        if privacyDirectoryNamesLowercased.contains(lowerName)
                            || lowerName.hasSuffix(".photoslibrary")
                            || (options.skipHiddenAndBuildDirs && skippedDirectoryNames.contains(name)) {
                            enumerator.skipDescendants()
                        }
                        continue
                    }
                    guard vals.isRegularFile == true else { continue }
                    if privacyFileNamesLowercased.contains(lowerName) || lowerName.hasPrefix(".env.") { continue }
                    if vals.ubiquitousItemDownloadingStatus == .notDownloaded { continue }
                    let size = vals.fileSize ?? 0
                    guard size > 0, size <= options.maxFileBytes else { continue }

                    // Open with O_NOFOLLOW and sniff the first 4 KiB before reading the entire file.
                    let fd = open(next.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                    guard fd >= 0 else { continue }
                    defer { close(fd) }
                    var st = stat()
                    guard fstat(fd, &st) == 0,
                          st.st_dev == rootDevice,
                          (st.st_mode & S_IFMT) == S_IFREG,
                          (st.st_flags & UInt32(SF_DATALESS)) == 0,
                          st.st_size > 0, Int(st.st_size) <= options.maxFileBytes else { continue }

                    var probe = [UInt8](repeating: 0, count: min(Int(st.st_size), 4096))
                    let probeRead = probe.withUnsafeMutableBytes { buf in
                        guard let base = buf.baseAddress else { return -1 }
                        return read(fd, base, buf.count)
                    }
                    guard probeRead > 0 else { continue }
                    if probe.prefix(probeRead).contains(0) { continue }

                    var fileBytes = Data(capacity: Int(st.st_size))
                    fileBytes.append(contentsOf: probe.prefix(probeRead))
                    if Int(st.st_size) > probeRead {
                        var chunk = [UInt8](repeating: 0, count: 65_536)
                        while fileBytes.count < Int(st.st_size) {
                            let n = chunk.withUnsafeMutableBytes { buf in
                                guard let base = buf.baseAddress else { return -1 }
                                return read(fd, base, buf.count)
                            }
                            if n <= 0 { break }
                            fileBytes.append(contentsOf: chunk.prefix(n))
                        }
                    }
                    guard let text = String(data: fileBytes, encoding: .utf8) else { continue }

                    scannedFiles += 1
                    let relPath = next.path.hasPrefix(rootPrefix) ? String(next.path.dropFirst(rootPrefix.count)) : name

                    var lineNumber = 0
                    text.enumerateLines { line, stop in
                        if Task.isCancelled {
                            stop = true
                            return
                        }
                        lineNumber += 1
                        let matched: Bool
                        if let regex {
                            let bounded = line.count > 4096 ? String(line.prefix(4096)) : line
                            let range = NSRange(bounded.startIndex..<bounded.endIndex, in: bounded)
                            matched = regex.firstMatch(in: bounded, options: [], range: range) != nil
                        } else if options.caseSensitive {
                            matched = line.contains(trimmed)
                        } else {
                            matched = line.range(of: trimmed, options: .caseInsensitive) != nil
                        }
                        if matched {
                            let snippet = String(line.trimmingCharacters(in: .whitespaces).prefix(220))
                            matches.append(ContentSearchMatch(url: next, relativePath: relPath, lineNumber: lineNumber, lineText: snippet))
                            if matches.count >= options.maxMatches {
                                truncated = true
                                stop = true
                            }
                        }
                    }
                if truncated { break }
            }
            return ContentSearchReport(matches: matches, scannedFiles: scannedFiles, truncated: truncated)
        }.value
    }
}
