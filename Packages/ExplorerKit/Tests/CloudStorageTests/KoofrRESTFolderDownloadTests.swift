#if DEBUG
import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @testable import FileOperations
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

@Suite struct KoofrRESTFolderDownloadTests {
    enum Mode: CaseIterable, Sendable {
        case verified, empty, occupied, missingChecksum, ambiguousNames, oversized, unboundDirectory
        case retiredPage, changedRevision, movedNestedFolder, changedAfterRead, wrongBytes, stoppedAfterFirst
    }

    @MainActor @Test(arguments: Mode.allCases)
    func preparesOneCheckedFolderWithMarksAndColdUndo(_ mode: Mode) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let wire = Wire(mode: mode)
        let session = try KoofrRESTSession(email: Wire.email, appPassword: Wire.password,
            generatedDownloadRequest: { try await wire.send($0, limit: $1) })
        let initial = try await session.openRoot()
        let parent = try #require(initial.items.first)
        let page = try await session.openFolder(parent.id, in: initial)
        let row = try #require(page.items.first)
        #expect(page.canDownloadFolder(row.id))
        let expectedFailure: KoofrRESTFailure? = switch mode {
        case .missingChecksum, .oversized: .folderDownloadUnavailable
        case .ambiguousNames: .unexpectedReply
        case .unboundDirectory: .changed
        default: nil
        }
        if let expectedFailure {
            await #expect(throws: expectedFailure) { try await session.inspectFolderDownload(row.id, in: page) { true } }
            #expect(await wire.contentReads.isEmpty)
            return
        }
        let folder = try await session.inspectFolderDownload(row.id, in: page) { true }
        #expect(folder.name == "Review Folder")
        #expect(folder.fileCount == (mode == .empty ? 0 : 2) && folder.folderCount == (mode == .empty ? 0 : 1))
        #expect(folder.logicalBytes == (mode == .empty ? 0 : Int64(Wire.first.count + Wire.second.count)))
        #expect(await wire.contentReads.isEmpty)

        let target = root.appendingPathComponent("Local Folder", isDirectory: true)
        let history = root.appendingPathComponent("history", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        var progress: [Int] = []
        func prepare() async throws -> ReceivedDirectoryPlan {
            try await session.prepareFolderDownload(folder, in: page, to: target, using: operations, chosenCloudRoots: [],
                retaining: true, progress: { progress.append($0) }, confirming: { mode != .stoppedAfterFirst || progress.isEmpty })
        }
        if mode == .occupied {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            let occupant = target.appendingPathComponent("Occupant.txt")
            try Wire.first.write(to: occupant)
            await #expect(throws: FileOperationFailure.conflict) { try await prepare() }
            #expect(try Data(contentsOf: occupant) == Wire.first)
            #expect(try FileManager.default.contentsOfDirectory(atPath: target.path) == ["Occupant.txt"])
            #expect(await wire.contentReads.isEmpty)
            return
        }
        if mode == .retiredPage { _ = try await session.refresh(page) }
        if mode == .changedRevision { await wire.reviseFirst() }
        switch mode {
        case .retiredPage, .changedRevision, .movedNestedFolder, .changedAfterRead, .wrongBytes, .stoppedAfterFirst:
            let failure: KoofrRESTFailure = mode == .wrongBytes ? .unexpectedReply : .changed
            await #expect(throws: failure) { try await prepare() }
            let requested: [String] = switch mode {
            case .changedAfterRead: [Wire.firstPath, Wire.secondPath]
            case .movedNestedFolder, .wrongBytes, .stoppedAfterFirst: [Wire.firstPath]
            default: []
            }
            #expect(await wire.contentReads == requested)
            #expect(!FileManager.default.fileExists(atPath: target.path))
            #expect(try await operations.inspectExistingHistory().records.isEmpty)
        default:
            let plan = try await prepare()
            #expect(!FileManager.default.fileExists(atPath: target.path))
            let result = await operations.performReceivedDirectory(plan)
            #expect(result.result.disposition == .succeeded)
            let first = target.appendingPathComponent("First.txt")
            let nested = target.appendingPathComponent("Nested", isDirectory: true)
            let second = nested.appendingPathComponent("Second.bin")
            if mode == .empty {
                #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty && progress.isEmpty)
            } else {
                #expect(try Data(contentsOf: first) == Wire.first && Data(contentsOf: second) == Wire.second)
                #expect(progress == [1, 2])
            }
            for node in mode == .empty ? [target] : [target, first, nested, second] {
                #expect(try node.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
            }
            let beforeUndo = await wire.contentReads
            #expect(beforeUndo == (mode == .empty ? [] : [Wire.firstPath, Wire.secondPath]))
            let record = try #require(result.recordID)
            let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
            #expect(await cold.undo(recordID: record).result.disposition == .succeeded)
            #expect(!FileManager.default.fileExists(atPath: target.path))
            #expect(await wire.contentReads == beforeUndo)
        }
    }

    private actor Wire {
        static let email = "generated-folder@koofr.example", password = "generated-folder-password"
        static let first = Data("First fixture\n".utf8), second = Data([0x50, 0x4b, 0x00, 0xff])
        static let projectPath = "/Projects", rootPath = projectPath + "/Review Folder", branchPath = rootPath + "/Nested"
        static let firstPath = rootPath + "/First.txt", secondPath = branchPath + "/Second.bin"
        private static let origin = "/api/v2/mounts/mount-folder"
        private let mode: Mode
        private var revised = false
        private(set) var contentReads: [String] = []

        init(mode: Mode) { self.mode = mode }
        func reviseFirst() { revised = true }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, [String: String], Data) {
            guard let url = request.url, url.scheme == "https", url.host == "app.koofr.net", request.httpMethod == "GET",
                  request.httpBody == nil, request.value(forHTTPHeaderField: "Authorization") == "Basic "
                    + Data("\(Self.email):\(Self.password)".utf8).base64EncodedString() else { throw KoofrRESTFailure.unexpectedReply }
            let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value
            let mount: [String: Any] = ["id": "mount-folder", "type": "device", "origin": "origin-folder", "online": true,
                "owner": ["id": "fixture-user"], "permissions": ["READ": true, "OWNER": true], "isPrimary": true, "isShared": false]
            let response: [String: Any]
            switch (url.path, path) {
            case ("/api/v2/user", nil): response = ["id": "fixture-user", "email": Self.email]
            case ("/api/v2/mounts", nil): response = ["mounts": [mount]]
            case (Self.origin, nil): response = mount
            case (Self.origin + "/files/list", "/"): response = ["files": [Self.folder(Self.projectPath)]]
            case (Self.origin + "/files/list", Self.projectPath): response = ["files": [Self.folder(Self.rootPath)]]
            case (Self.origin + "/files/list", Self.rootPath):
                var children = mode == .empty ? [] : [file(Self.firstPath), Self.folder(Self.branchPath)]
                if mode == .ambiguousNames { children.append(file(Self.rootPath + "/FIRST.TXT")) }
                response = ["files": children]
            case (Self.origin + "/files/list", Self.branchPath): response = ["files": [file(Self.secondPath)]]
            case (Self.origin + "/files/info", Self.projectPath): response = Self.folder(Self.projectPath)
            case (Self.origin + "/files/info", Self.rootPath): response = Self.folder(Self.rootPath, exact: mode != .unboundDirectory)
            case (Self.origin + "/files/info", Self.branchPath):
                let stamp: Int64 = mode == .movedNestedFolder && !contentReads.isEmpty ? 1700000000002 : 1700000000001
                response = Self.folder(Self.branchPath, stamp: stamp)
            case (Self.origin + "/files/info", Self.firstPath): response = file(Self.firstPath)
            case (Self.origin + "/files/info", Self.secondPath): response = file(Self.secondPath)
            case ("/content" + Self.origin + "/files/get", Self.firstPath), ("/content" + Self.origin + "/files/get", Self.secondPath):
                guard let path, request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else { throw KoofrRESTFailure.unexpectedReply }
                let data = path == Self.firstPath ? Self.first : Self.second
                #expect(limit == data.count)
                contentReads.append(path)
                let body = mode == .wrongBytes ? Data(repeating: 0x99, count: data.count) : data
                return (200, ["Content-Length": String(data.count)], body)
            default: throw KoofrRESTFailure.unexpectedReply
            }
            let result = try JSONSerialization.data(withJSONObject: response)
            #expect(result.count <= limit)
            return (200, [:], result)
        }

        private static func folder(_ path: String, stamp: Int64 = 1700000000001, exact: Bool = true) -> [String: Any] {
            var value: [String: Any] = ["name": (path as NSString).lastPathComponent, "type": "dir", "modified": stamp]
            if exact { value["path"] = path }
            return value
        }

        private func file(_ path: String) -> [String: Any] {
            let first = path != Self.secondPath
            let bytes = first ? Self.first : Self.second
            let changed = first && (revised || (mode == .changedAfterRead && contentReads.count >= 2))
            let size = mode == .oversized ? 3 << 20 : bytes.count
            var row: [String: Any] = ["name": (path as NSString).lastPathComponent, "type": "file", "size": size, "path": path,
                "modified": changed ? 1700000000003 : 1700000000001]
            if mode != .missingChecksum {
                row["hash"] = Insecure.MD5.hash(data: bytes).map { String(format: "%02x", Int($0)) }.joined()
            }
            return row
        }
    }
}
#endif
