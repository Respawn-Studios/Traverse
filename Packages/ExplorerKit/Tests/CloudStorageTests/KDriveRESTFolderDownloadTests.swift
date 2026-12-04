@_spi(ApplicationOwnership) @testable import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

#if DEBUG
@Suite struct KDriveRESTFolderDownloadTests {
    enum Mode: Sendable, CaseIterable {
        case verified, empty, occupied, incomplete, denied, oversized, ambiguousNames
        case retiredPage, changedRevision, movedNestedBeforeRead, changedAfterBody, stoppedBetweenFiles
    }

    @MainActor
    @Test(arguments: Mode.allCases)
    func publishesOnlyTheCompleteCheckedFolderAndRetainsColdUndo(_ mode: Mode) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let wire = Wire(mode)
        let session = KDriveRESTSession(generatedHTTPReply: { try await wire.send($0, limit: $1) })
        let drive = try await session.connect(token: Wire.token, driveID: 88)
        let page = try await session.openFolder(40, in: drive)
        let row = try #require(page.items.first { $0.id == 60 })
        #expect(page.canOfferFolderDownload(row))
        let failure: KDriveRESTFailure? = switch mode {
        case .incomplete, .oversized, .ambiguousNames: .folderDownloadUnavailable
        case .denied: .accessDenied
        default: nil
        }
        if let failure {
            await #expect(throws: failure) { try await session.inspectFolderDownload(row.id, in: page) { true } }
            #expect(await wire.bodyReads.isEmpty)
            return
        }
        let folder = try await session.inspectFolderDownload(row.id, in: page) { true }
        #expect(folder.name == "Review Folder")
        #expect(folder.fileCount == (mode == .empty ? 0 : 2))
        #expect(folder.folderCount == (mode == .empty ? 0 : 1))
        #expect(folder.logicalBytes == (mode == .empty ? 0 : Int64(Wire.first.count + Wire.second.count)))
        #expect(await wire.bodyReads.isEmpty)
        let output = root.appendingPathComponent("A Local Copy", isDirectory: true)
        let journal = root.appendingPathComponent("history", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: journal, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        if mode == .occupied {
            try FileManager().createDirectory(at: output, withIntermediateDirectories: false)
            let occupant = output.appendingPathComponent("Existing")
            try Wire.first.write(to: occupant, options: .withoutOverwriting)
            await #expect(throws: FileOperationFailure.conflict) {
                try await session.prepareFolderDownload(folder, in: page, to: output,
                    using: operations, chosenCloudRoots: [], retaining: true) { true }
            }
            #expect(try Data(contentsOf: occupant) == Wire.first)
            #expect(try FileManager().contentsOfDirectory(atPath: output.path) == ["Existing"])
            #expect(await wire.bodyReads.isEmpty)
            return
        }
        if mode == .retiredPage { _ = try await session.refresh(page) }
        if mode == .changedRevision { await wire.changeFirstRevision() }
        var progress: [Int] = []
        func preparing() async throws -> ReceivedDirectoryPlan {
            try await session.prepareFolderDownload(folder, in: page, to: output,
                using: operations, chosenCloudRoots: [], retaining: true, progress: { progress.append($0) },
                confirming: { mode != .stoppedBetweenFiles || progress.isEmpty })
        }
        if [.retiredPage, .changedRevision, .movedNestedBeforeRead, .changedAfterBody, .stoppedBetweenFiles].contains(mode) {
            await #expect(throws: KDriveRESTFailure.changed) { try await preparing() }
            let expected: [Int] = switch mode {
            case .changedAfterBody: [61, 63]
            case .movedNestedBeforeRead, .stoppedBetweenFiles: [61]
            default: []
            }
            #expect(await wire.bodyReads == expected)
            #expect(!FileManager().fileExists(atPath: output.path))
            #expect(try await operations.inspectExistingHistory().records.isEmpty)
            return
        }
        let plan = try await preparing()
        let result = await operations.performReceivedDirectory(plan)
        #expect(result.result.disposition == .succeeded)
        let nested = output.appendingPathComponent("Nested", isDirectory: true)
        let first = output.appendingPathComponent("First.bin"), second = nested.appendingPathComponent("Second.txt")
        if mode == .empty {
            #expect(try FileManager().contentsOfDirectory(atPath: output.path).isEmpty)
            #expect(progress.isEmpty)
        } else {
            #expect(try Data(contentsOf: first) == Wire.first)
            #expect(try Data(contentsOf: second) == Wire.second)
            #expect(progress == [1, 2])
        }
        for node in mode == .empty ? [output] : [output, first, nested, second] {
            let mark = try node.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
            #expect(mark?.isEmpty == false)
        }
        let beforeUndo = await wire.bodyReads
        #expect(beforeUndo == (mode == .empty ? [] : [61, 63]))
        let record = try #require(result.recordID)
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let undo = await cold.undo(recordID: record)
        #expect(undo.result.disposition == .succeeded)
        #expect(!FileManager().fileExists(atPath: output.path))
        #expect(await wire.bodyReads == beforeUndo)
    }

    private actor Wire {
        static let token = "generated-kdrive-folder-download"
        static let first = Data([0x50, 0x4b, 0x00, 0xff])
        static let second = Data("Generated folder download.\n".utf8)
        private let mode: Mode
        private var revised = false
        private(set) var bodyReads: [Int] = []

        init(_ mode: Mode) { self.mode = mode }
        func changeFirstRevision() { revised = true }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            guard let url = request.url, url.scheme == "https", url.host == "api.infomaniak.com",
                  request.httpMethod == "GET", request.httpBody == nil,
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer " + Self.token
            else { throw KDriveRESTFailure.unexpectedReply }
            func directory(_ id: Int, _ parent: Int, _ name: String, _ visibility: String) -> String {
                #"{"id":\#(id),"drive_id":88,"parent_id":\#(parent),"name":"\#(name)","type":"dir","status":"ok","visibility":"\#(visibility)","capabilities":{"can_read":true}}"#
            }
            func file(_ id: Int, _ parent: Int, _ name: String, _ size: Int, _ etag: String, canDownload: Bool = true) -> String {
                #"{"id":\#(id),"drive_id":88,"parent_id":\#(parent),"name":"\#(name)","size":\#(size),"type":"file","status":"ok","visibility":"is_in_private_space","mime_type":"application/octet-stream","etag":"\#(etag)","capabilities":{"can_read":true,"can_download":\#(canDownload)}}"#
            }
            func single(_ json: String) -> String { #"{"result":"success","data":\#(json)}"# }
            func children(_ entries: [String], incomplete: Bool = false) -> String {
                let cursor = incomplete ? #""unread-folder-cursor""# : "null"
                return #"{"result":"success","data":[\#(entries.joined(separator: ","))],"cursor":\#(cursor),"has_more":\#(incomplete),"response_at":1795000000}"#
            }
            let root = directory(1, 0, "Root", "is_root")
            let personal = directory(40, 1, "Personal", "is_private_space")
            let folder = directory(60, 40, "Review Folder", "is_in_private_space")
            let nestedParent = mode == .movedNestedBeforeRead && !bodyReads.isEmpty ? 70 : 60
            let nested = directory(62, nestedParent, "Nested", "is_in_private_space")
            let later = directory(64, 60, "Appeared Later", "is_in_private_space")
            let first = file(61, 60, "First.bin", mode == .oversized ? (4 << 20) + 1 : Self.first.count,
                revised ? "fedcba9876543210" : "0123456789abcdef", canDownload: mode != .denied)
            let second = file(63, 62, "Second.txt", Self.second.count, "aa0123456789abcd")
            let conflicting = file(65, 60, "FIRST.BIN", 5, "bb0123456789abcd")
            let json: String
            switch url.path {
            case "/2/profile": json = single(#"{"id":17}"#)
            case "/2/drive/88":
                json = single(#"{"id":88,"name":"Generated Drive","account_id":27,"in_maintenance":false,"is_locked":false}"#)
            case "/3/drive/88/files/1": json = single(root)
            case "/3/drive/88/files/40": json = single(personal)
            case "/3/drive/88/files/60": json = single(folder)
            case "/3/drive/88/files/61": json = single(first)
            case "/3/drive/88/files/62": json = single(nested)
            case "/3/drive/88/files/63": json = single(second)
            case "/3/drive/88/files/64": json = single(later)
            case "/3/drive/88/files/65": json = single(conflicting)
            case "/3/drive/88/files/1/files": json = children([personal])
            case "/3/drive/88/files/40/files": json = children([folder])
            case "/3/drive/88/files/60/files":
                var entries = mode == .empty ? [] : [nested, first]
                if mode == .ambiguousNames { entries.append(conflicting) }
                if mode == .changedAfterBody && bodyReads == [61, 63] { entries.append(later) }
                json = children(entries, incomplete: mode == .incomplete)
            case "/3/drive/88/files/62/files": json = children([second])
            case "/3/drive/88/files/64/files": json = children([])
            case "/2/drive/88/files/61/download", "/2/drive/88/files/63/download":
                let id = url.path.contains("/61/") ? 61 : 63
                let body = id == 61 ? Self.first : Self.second
                guard limit == body.count, url.query == nil, request.value(forHTTPHeaderField: "Accept-Encoding") == "identity"
                else { throw KDriveRESTFailure.unexpectedReply }
                bodyReads.append(id)
                return (200, body, ["Content-Type": "application/octet-stream"])
            default: throw KDriveRESTFailure.unexpectedReply
            }
            let data = Data(json.utf8)
            guard data.count <= limit else { throw KDriveRESTFailure.responseLimit }
            return (200, data, [:])
        }
    }
}
#endif
