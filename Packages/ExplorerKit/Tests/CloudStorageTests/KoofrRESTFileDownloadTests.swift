import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @testable import FileOperations
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

#if DEBUG
@Suite struct KoofrRESTFileDownloadTests {
    @Test(arguments: [false, true])
    func publishesMarkedLocalBytesAndUndoSurvivesReopen(empty: Bool) async throws {
        let fixture = try Fixture(variant: empty ? .empty : .ordinary)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.openFileFolder()
        let item = try #require(page.items.first)
        #expect(item.canOfferDownload)
        let plan = try await fixture.prepare(item.id, in: page)
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        let outcome = await fixture.operations.performReceivedFile(plan)
        #expect(outcome.result.disposition == .succeeded)
        #expect(try Data(contentsOf: fixture.output) == (empty ? Data() : Wire.document))
        #expect(try fixture.output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
        let record = try #require(outcome.recordID)
        let cold = RecoverableFileOperations(journalDirectory: fixture.journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        #expect(await cold.undo(recordID: record).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        let receipt = await fixture.wire.receipt
        #expect(receipt.contentReads == 1 && receipt.fileInfoReads == 2 && !receipt.unexpectedRequest)
    }

    @Test(arguments: [Wire.Variant.missingChecksum, .overLimit, .changedBefore, .changedAfter, .changedParent, .changedAccount])
    func refusesAnUnprovenOrChangedRemoteSelection(_ variant: Wire.Variant) async throws {
        let fixture = try Fixture(variant: variant)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.openFileFolder()
        let item = try #require(page.items.first)
        #expect(item.canOfferDownload == (variant != .missingChecksum && variant != .overLimit))
        await #expect(throws: KoofrRESTFailure.changed) { try await fixture.prepare(item.id, in: page) }
        let receipt = await fixture.wire.receipt
        let expectedReads = variant == .missingChecksum || variant == .overLimit || variant == .changedBefore ? 0 : 1
        #expect(receipt.contentReads == expectedReads && !receipt.unexpectedRequest)
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
    }

    @Test(arguments: [Wire.Variant.wrongBytes, .shortBody, .noContentLength, .transformed, .withContentRange, .partial, .redirect])
    func rejectsAnUnexpectedContentResponseWithoutPublication(_ variant: Wire.Variant) async throws {
        let fixture = try Fixture(variant: variant)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.openFileFolder()
        let item = try #require(page.items.first)
        await #expect(throws: KoofrRESTFailure.unexpectedReply) { try await fixture.prepare(item.id, in: page) }
        let receipt = await fixture.wire.receipt
        #expect(receipt.contentReads == 1 && receipt.fileInfoReads == 1 && !receipt.unexpectedRequest)
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
    }

    @Test func staleSelectionAndInitialConflictMakeNoProviderContentRequest() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.openFileFolder()
        let item = try #require(page.items.first)
        await #expect(throws: KoofrRESTFailure.changed) { try await fixture.prepare(item.id, in: page, current: { false }) }
        let refreshed = try await fixture.session.refresh(page)
        await #expect(throws: KoofrRESTFailure.changed) { try await fixture.prepare(item.id, in: page) }
        let fresh = try #require(refreshed.items.first)
        let occupant = Data("Existing local file".utf8)
        try occupant.write(to: fixture.output, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) { try await fixture.prepare(fresh.id, in: refreshed) }
        let receipt = await fixture.wire.receipt
        #expect(receipt.contentReads == 0 && receipt.fileInfoReads == 0 && !receipt.unexpectedRequest)
        #expect(try Data(contentsOf: fixture.output) == occupant)
    }

    @Test func preservesAnOccupantCreatedAfterPreparation() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.openFileFolder()
        let item = try #require(page.items.first)
        let plan = try await fixture.prepare(item.id, in: page)
        let occupant = Data("New occupant".utf8)
        try occupant.write(to: fixture.output, options: .withoutOverwriting)
        let result = await fixture.operations.performReceivedFile(plan)
        #expect(result.result.disposition != .succeeded)
        #expect(try Data(contentsOf: fixture.output) == occupant)
    }

    @Test func disconnectCancelsAndDrainsTheSingleContentRequest() async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let fixture = try Fixture(variant: .stalled, started: { signal.yield(()); signal.finish() })
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.openFileFolder()
        let item = try #require(page.items.first)
        let task = Task {
            defer { signal.finish() }
            return try await fixture.prepare(item.id, in: page)
        }
        var signals = started.makeAsyncIterator()
        let entered: Void? = await signals.next()
        #expect(entered != nil)
        await #expect(throws: KoofrRESTFailure.busy) { try await fixture.session.refresh(page) }
        await fixture.session.disconnect()
        await #expect(throws: CancellationError.self) { try await task.value }
        let receipt = await fixture.wire.receipt
        #expect(receipt.contentReads == 1 && receipt.fileInfoReads == 1 && !receipt.unexpectedRequest)
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
    }

    @Test @MainActor func streamsLargeFileWithExactBytesProgressAndColdUndo() async throws {
        let fixture = try Fixture(staged: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.openFileFolder()
        let item = try #require(page.items.first)
        #expect(page.canDownloadLocalFile(item.id))
        #expect(!item.canOfferDownload && !page.canDuplicateFile(item.id) && !page.canReadEditorDraft(item.id))
        await #expect(throws: KoofrRESTFailure.downloadStagingUnavailable) {
            try await fixture.prepare(item.id, in: page, usingStaging: false)
        }
        #expect(await fixture.wire.receipt.contentReads == 0)

        var progress: [Int] = []
        let plan = try await fixture.prepare(item.id, in: page, progress: { received, total in
            #expect(total == Wire.largeDocument.count)
            progress.append(received)
        })
        #expect(progress == [1 << 20, 2 << 20, 3 << 20, 4 << 20, Wire.largeDocument.count])
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        try fixture.expectSpoolInfrastructureOnly()
        let outcome = await fixture.operations.performReceivedFile(plan)
        #expect(outcome.result.disposition == .succeeded)
        #expect(try Data(contentsOf: fixture.output) == Wire.largeDocument)
        #expect(try fixture.output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
        let record = try #require(outcome.recordID)
        let cold = RecoverableFileOperations(journalDirectory: fixture.journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        #expect(await cold.undo(recordID: record).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        let receipt = await fixture.wire.receipt
        #expect(receipt.contentReads == 1 && receipt.fileInfoReads == 2 && !receipt.unexpectedRequest)
    }

    @Test(arguments: [Wire.Variant.wrongBytes, .shortBody, .noContentLength, .transformed, .withContentRange,
                      .changedAfter, .changedParent, .changedAccount, .missingExactPath])
    func rejectsUnprovenStreamAndLeavesNoLocalOutput(_ variant: Wire.Variant) async throws {
        let fixture = try Fixture(variant: variant, staged: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.openFileFolder()
        let item = try #require(page.items.first)
        #expect(page.canDownloadLocalFile(item.id))
        let changed = [.changedAfter, .changedParent, .changedAccount, .missingExactPath].contains(variant)
        await #expect(throws: changed ? KoofrRESTFailure.changed : KoofrRESTFailure.unexpectedReply) {
            try await fixture.prepare(item.id, in: page)
        }
        let receipt = await fixture.wire.receipt
        #expect(receipt.contentReads == (variant == .missingExactPath ? 0 : 1) && !receipt.unexpectedRequest)
        try fixture.expectSpoolInfrastructureOnly()
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        #expect(try await fixture.operations.inspectExistingHistory().records.isEmpty)
    }

    @Test @MainActor func streamedSelectionRetirementStopsDuringDelivery() async throws {
        let fixture = try Fixture(staged: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.openFileFolder()
        let item = try #require(page.items.first)
        var isCurrent = true
        var lastProgress = 0
        await #expect(throws: KoofrRESTFailure.changed) {
            try await fixture.prepare(item.id, in: page, progress: { received, _ in
                lastProgress = received
                isCurrent = false
            }, current: { isCurrent })
        }
        #expect(lastProgress == 1 << 20)
        let receipt = await fixture.wire.receipt
        #expect(receipt.contentReads == 1 && receipt.fileInfoReads == 1 && !receipt.unexpectedRequest)
        try fixture.expectSpoolInfrastructureOnly()
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
    }

    struct Fixture: Sendable {
        let root: URL
        let journal: URL
        let output: URL
        let operations: RecoverableFileOperations
        let session: KoofrRESTSession
        let wire: Wire
        let staged: Bool

        init(variant: Wire.Variant = .ordinary, staged: Bool = false, started: (@Sendable () -> Void)? = nil) throws {
            root = try LocalStorageTestFixtures.directory()
            journal = root.appendingPathComponent("history", isDirectory: true)
            output = root.appendingPathComponent("Checked Koofr File")
            operations = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            self.staged = staged
            let wire = Wire(variant: variant, staged: staged, started: started)
            self.wire = wire
            session = try KoofrRESTSession(email: Wire.email, appPassword: Wire.password,
                generatedDownloadRequest: { try await wire.send($0, limit: $1) })
        }

        func openFileFolder() async throws -> KoofrRESTFolderPage {
            let root = try await session.openRoot()
            let folder = try #require(root.items.first)
            return try await session.openFolder(folder.id, in: root)
        }

        func prepare(_ id: UUID, in page: KoofrRESTFolderPage, usingStaging: Bool = true,
                     progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
                     current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
            try await session.prepareFileDownload(id: id, in: page, to: output, using: operations,
                chosenCloudRoots: [], retaining: true, stagingIn: staged && usingStaging ? root : nil,
                receivedBytes: progress, confirming: current)
        }

        func expectSpoolInfrastructureOnly() throws {
            let spool = root.appendingPathComponent("koofr-download-staging", isDirectory: true)
            let names = try FileManager.default.contentsOfDirectory(atPath: spool.path)
            #expect(Set(names) == [".record-lock", ".traverse-koofr-download-v1"])
        }
    }

    actor Wire {
        enum Variant: Sendable {
            case ordinary, empty, missingChecksum, overLimit, changedBefore, changedAfter, changedParent, changedAccount
            case wrongBytes, shortBody, noContentLength, transformed, withContentRange, partial, redirect, stalled, missingExactPath
        }
        struct Receipt: Sendable {
            var contentReads = 0
            var fileInfoReads = 0
            var unexpectedRequest = false
        }

        static let email = "generated@example.test"
        static let password = "generated-koofr-app-password"
        static let document = Data("Checked Koofr contents.\n".utf8)
        static let largeDocument = Data(repeating: 0x32, count: KoofrRESTSession.maximumDownloadBytes + 7)
        static let mount = #"{"id":"owned-mount","type":"device","origin":"generated","owner":{"id":"user-a"},"isPrimary":true,"online":true,"isShared":false,"permissions":{"READ":true,"OWNER":true}}"#
        static let route = "/api/v2/mounts/owned-mount"
        static let parent = "path=%2FWork%20%2B%20100%25"
        static let item = parent + "%2FNote%20%23.txt"

        private let variant: Variant
        private let started: (@Sendable () -> Void)?
        private let staged: Bool
        private(set) var receipt = Receipt()

        init(variant: Variant, staged: Bool, started: (@Sendable () -> Void)?) {
            self.variant = variant
            self.started = started
            self.staged = staged
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, [String: String], Data) {
            let auth = "Basic " + Data((Self.email + ":" + Self.password).utf8).base64EncodedString()
            guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.scheme == "https", parts.host == "app.koofr.net",
                  parts.port == nil, parts.user == nil, parts.password == nil, parts.fragment == nil,
                  request.httpMethod == "GET", request.httpBody == nil,
                  request.value(forHTTPHeaderField: "Authorization") == auth else { throw unexpected() }
            let payload = variant == .empty ? Data() : (staged ? Self.largeDocument : Self.document)
            func file(checked: Bool) -> String {
                let changed = checked && (variant == .changedBefore || (variant == .changedAfter && receipt.contentReads > 0))
                let observedHash = changed ? String(repeating: "0", count: 32) : Insecure.MD5.hash(data: payload)
                    .map { String(format: "%02x", Int($0)) }.joined()
                let field = variant == .missingChecksum ? "" : #","hash":"\#(observedHash)""#
                let path = staged && variant != .missingExactPath ? #","path":"/Work + 100%/Note #.txt""# : ""
                let size = variant == .overLimit ? KoofrRESTSession.maximumSingleDownloadBytes + 1 : payload.count
                return #"{"name":"Note #.txt","type":"file","modified":8,"size":\#(size)\#(field)\#(path)}"#
            }

            let body: String
            switch (parts.path, parts.percentEncodedQuery) {
            case ("/api/v2/user", nil):
                let id = variant == .changedAccount && receipt.contentReads > 0 ? "user-b" : "user-a"
                body = #"{"id":"\#(id)","email":"\#(Self.email)"}"#
            case ("/api/v2/mounts", nil):
                body = #"{"mounts":[\#(Self.mount)]}"#
            case (Self.route, nil):
                body = Self.mount
            case (Self.route + "/files/list", "path=%2F"):
                body = #"{"files":[{"name":"Work + 100%","type":"dir","modified":1}]}"#
            case (Self.route + "/files/info", Self.parent):
                let modified = variant == .changedParent && receipt.contentReads > 0 ? 2 : 1
                let path = staged ? #","path":"/Work + 100%""# : ""
                body = #"{"name":"Work + 100%","type":"dir","modified":\#(modified)\#(path)}"#
            case (Self.route + "/files/list", Self.parent):
                body = #"{"files":[\#(file(checked: false))]}"#
            case (Self.route + "/files/info", Self.item):
                receipt.fileInfoReads += 1
                body = file(checked: true)
            case ("/content" + Self.route + "/files/get", Self.item):
                guard limit == payload.count, request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                      request.value(forHTTPHeaderField: "Range") == nil else { throw unexpected() }
                receipt.contentReads += 1
                if variant == .stalled {
                    started?()
                    try await Task.sleep(for: .seconds(5))
                }
                var headers = ["Content-Length": String(payload.count)]
                if variant == .noContentLength { headers.removeAll() }
                if variant == .transformed { headers["Content-Encoding"] = "gzip" }
                if variant == .withContentRange { headers["Content-Range"] = "bytes 0-0/\(payload.count)" }
                let status = variant == .partial ? 206 : (variant == .redirect ? 302 : 200)
                let data: Data
                switch variant {
                case .wrongBytes: data = Data(repeating: 1, count: payload.count)
                case .shortBody: data = Data(payload.dropLast())
                default: data = payload
                }
                return (status, headers, data)
            default:
                throw unexpected()
            }
            let data = Data(body.utf8)
            guard data.count <= limit else { throw unexpected() }
            return (200, [:], data)
        }

        private func unexpected() -> KoofrRESTFailure {
            receipt.unexpectedRequest = true
            return .unexpectedReply
        }
    }
}
#endif
