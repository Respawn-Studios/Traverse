import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Synchronization
import Testing

#if DEBUG
@Suite struct KDriveRESTRenameTests {
    enum Reply: CaseIterable, Sendable {
        case verified, occupied, denied, changedTag, conflict, lost, malformed, reedited, oldNameReused, unknown
        case stopPreparing, stopBefore, stopAfter, stopReadback
    }

    @Test(arguments: Reply.allCases)
    func checksTheSameFileAndNeverReplaysAnUnconfirmedRename(_ reply: Reply) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = KDriveRESTRenameHistory(stateDirectory: root)
        let wire = Wire(reply, state: root)
        let (session, page) = try await open(wire, granting: true)
        #expect(page.canOfferFileRename && !page.canOfferOriginalTextDraft && !page.canOfferNewFiles)
        #expect(page.items.first?.canOfferRename == true && page.items.first?.canDownload == false)
        switch reply {
        case .denied:
            await #expect(throws: KDriveRESTRenameFailure.unavailable) {
                try await session.renameFile(id: 51, to: Wire.requested, in: page, history: history) { true }
            }
        case .changedTag:
            await #expect(throws: KDriveRESTRenameFailure.changed) {
                try await session.renameFile(id: 51, to: Wire.requested, in: page, history: history) { true }
            }
        default:
            let work = Task {
                try await session.renameFile(id: 51, to: Wire.requested, in: page, history: history) { true }
            }
            if [.stopPreparing, .stopBefore, .stopAfter, .stopReadback].contains(reply) {
                do { try await wire.waitUntilHolding() }
                catch { work.cancel(); _ = await work.result; throw error }
                work.cancel()
            }
            let outcome = try await work.value
            switch reply {
            case .verified: #expect(outcome == .verified(localRecordRetained: false))
            case .occupied, .conflict: #expect(outcome == .nameInUse(localRecordRetained: false))
            case .stopPreparing, .stopBefore: #expect(outcome == .notSubmitted(localRecordRetained: false))
            default: #expect(outcome == .needsReview)
            }
        }
        let expectedPosts = [.occupied, .denied, .changedTag, .stopPreparing, .stopBefore].contains(reply) ? 0 : 1
        #expect(await wire.posts == expectedPosts)
        #expect(await wire.downloads == 0)
        let pending = try await session.pendingRenames(in: page, history: history)
        guard [.lost, .malformed, .reedited, .oldNameReused, .unknown, .stopAfter, .stopReadback].contains(reply) else {
            #expect(pending.isEmpty)
            return
        }
        let record = try #require(pending.first)
        #expect(pending.count == 1 && record.oldName == Wire.original && record.newName == Wire.requested)
        let (reader, checked) = try await open(wire)
        #expect(!checked.canOfferFileRename)
        #expect(try await reader.pendingRenames(in: checked, history: history).map(\.id) == [record.id])
        let result = try await reader.checkRename(record, in: checked, history: history) { true }
        let expected: KDriveRESTRenameState = switch reply {
        case .reedited, .oldNameReused: .different
        case .unknown: .originalName
        default: .requestedName
        }
        #expect(result == expected)
        let (other, otherPage) = try await open(wire, token: Wire.otherToken)
        #expect(try await other.pendingRenames(in: otherPage, history: history).isEmpty)
        await #expect(throws: KDriveRESTRenameFailure.changed) {
            try await other.clearRename(record, in: otherPage, history: history) { true }
        }
        if reply == .unknown {
            await #expect(throws: KDriveRESTRenameFailure.awaitingReview) {
                try await session.renameFile(id: 51, to: "Other Name.bin", in: page, history: history) { true }
            }
            let (creator, copyPage) = try await open(wire, creating: true)
            await #expect(throws: KDriveRESTRenameFailure.awaitingReview) {
                try await creator.createEmptyFile(named: Wire.requested, in: copyPage, history: .init(stateDirectory: root)) { true }
            }
            #expect(try await creator.pendingFileCopies(in: copyPage, history: .init(stateDirectory: root)).isEmpty)
        }
        let beforeClear = await wire.requests
        try await reader.clearRename(record, in: checked, history: history) { true }
        #expect(await wire.requests == beforeClear)
        #expect(try await reader.pendingRenames(in: checked, history: history).isEmpty)
        #expect(await wire.posts == 1)
        #expect(await wire.downloads == 0)
    }

    enum FocusChange: CaseIterable, Sendable { case beforeRequest, afterAcknowledgement, changedContent }

    @Test(arguments: FocusChange.allCases)
    func checksAnAcknowledgedRenameAfterThePaneLosesFocus(_ change: FocusChange) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = KDriveRESTRenameHistory(stateDirectory: state)
        let focused = LockedBox(change != .beforeRequest)
        let wire = Wire(change == .changedContent ? .reedited : .verified, state: state) {
            focused.withLock { $0 = false }
        }
        let (session, page) = try await open(wire, granting: true)
        let outcome = try await session.renameFile(id: 51, to: Wire.requested, in: page, history: history) {
            focused.withLock { $0 }
        }
        let records = try await session.pendingRenames(in: page, history: history)
        #expect(await wire.posts == (change == .beforeRequest ? 0 : 1))
        #expect(await wire.heads == (change == .beforeRequest ? 0 : 3))
        #expect(await wire.downloads == 0)
        switch change {
        case .beforeRequest: #expect(outcome == .notSubmitted(localRecordRetained: false) && records.isEmpty)
        case .afterAcknowledgement: #expect(outcome == .verified(localRecordRetained: false) && records.isEmpty)
        case .changedContent: #expect(outcome == .needsReview && records.count == 1)
        }
    }

    @Test func inFlightCopyPreventsRenameFromTakingItsName() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let wire = Wire(.verified, state: root)
        let (session, page) = try await open(wire, granting: true)
        let history = KDriveRESTRenameHistory(stateDirectory: root)
        let copies = KDriveRESTFileCopyHistory(stateDirectory: root)
        let activeCopy = try await copies.add(.init(account: page.account, trail: page.trail, name: Wire.requested,
                                                   contents: Data(), creatingFolder: false))
        await #expect(throws: KDriveRESTRenameFailure.awaitingReview) {
            try await session.renameFile(id: 51, to: Wire.requested, in: page, history: history) { true }
        }
        #expect(await wire.posts == 0)
        #expect(try await session.pendingRenames(in: page, history: history).isEmpty)
        try await copies.revalidate(activeCopy)
        try await copies.retire(activeCopy)
    }

    @Test func remembersOnlyTheExplicitRenameGrant() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let wire = Wire(.verified, state: root)
        let vault = KDriveSavedConnection(backend: GeneratedLoginKeychain())
        let (browse, restricted) = try await open(wire)
        await #expect(throws: KDriveRESTFailure.changed) {
            try await browse.rememberConnection(in: vault, from: restricted, permittingFileRenames: true)
        }
        let (writer, page) = try await open(wire, granting: true, creating: true)
        await #expect(throws: KDriveRESTFailure.changed) {
            try await writer.rememberConnection(in: vault, from: page, permittingFileRenames: true, permittingEmptyFolderRenames: true)
        }
        let saved = try await writer.rememberConnection(in: vault, from: page, permittingFileRenames: true)
        let session = makeSession(wire)
        let connection = try await session.connectSaved(saved, from: vault)
        let checked = try await session.openFolder(40, in: connection)
        #expect(checked.canOfferFileRename && !checked.canOfferEmptyFolderRename
            && !checked.canOfferNewFiles && !checked.canOfferOriginalTextDraft)
        #expect(await wire.posts == 0)
    }

    enum FolderReply: CaseIterable, Sendable {
        case verified, omittedTag, opaqueTag, occupiedFile, occupiedFolder, conflict, notEmpty, lateChildBefore, lateChildAfter
        case incomplete, foreignCreator, changed, lost, unknown, replacedAfter, stopBefore, stopAfter
    }

    @Test(arguments: FolderReply.allCases)
    func renamesOnlyTheCheckedEmptyFolderAndKeepsUnconfirmedResults(_ reply: FolderReply) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let wire = FolderWire(reply, state: root)
        let history = KDriveRESTRenameHistory(stateDirectory: root)
        let (session, page) = try await openFolderWire(wire, permittingRename: true)
        #expect(page.canOfferEmptyFolderRename && page.canOfferFileRename && !page.canOfferNewFiles)
        let refusal: KDriveRESTRenameFailure? = switch reply {
        case .notEmpty, .lateChildBefore: .folderNotEmpty
        case .incomplete, .foreignCreator: .folderUnavailable
        case .changed: .changed
        default: nil
        }
        if let refusal {
            await #expect(throws: refusal) {
                try await session.renameEmptyFolder(id: 60, to: FolderWire.requested, in: page, history: history) { true }
            }
        } else {
            let task = Task {
                try await session.renameEmptyFolder(id: 60, to: FolderWire.requested, in: page, history: history) { true }
            }
            if reply == .stopBefore || reply == .stopAfter {
                do { try await wire.waitForStop() }
                catch { task.cancel(); _ = await task.result; throw error }
                task.cancel()
            }
            let result = try await task.value
            let expected: KDriveRESTRenameOutcome = switch reply {
            case .verified, .omittedTag, .opaqueTag: .verified(localRecordRetained: false)
            case .occupiedFile, .occupiedFolder, .conflict: .nameInUse(localRecordRetained: false)
            case .stopBefore: .notSubmitted(localRecordRetained: false)
            default: .needsReview
            }
            #expect(result == expected)
        }
        let reachedSubmission = [.verified, .omittedTag, .opaqueTag, .conflict, .lateChildAfter, .lost, .unknown, .replacedAfter,
                                 .stopAfter].contains(reply)
        #expect(await wire.renamePosts == (reachedSubmission ? 1 : 0))
        #expect(await wire.creationPosts == 0)
        let pending = try await session.pendingRenames(in: page, history: history)
        guard [.lateChildAfter, .lost, .unknown, .replacedAfter, .stopAfter].contains(reply) else {
            #expect(pending.isEmpty)
            return
        }
        let record = try #require(pending.first)
        #expect(pending.count == 1 && record.isFolder && record.intent.revision == nil)
        let (reader, checked) = try await openFolderWire(wire)
        #expect(!checked.canOfferEmptyFolderRename)
        #expect(try await reader.pendingRenames(in: checked, history: history).map(\.id) == [record.id])
        let initialChildReads = await wire.childReads
        let location = try await reader.checkRename(record, in: checked, history: history) { true }
        #expect(location == (reply == .unknown ? .originalName : (reply == .replacedAfter ? .different : .requestedName)))
        #expect(await wire.childReads == initialChildReads)
        #expect(await wire.renamePosts == 1)
        if reply == .lateChildAfter { #expect(await wire.hasChild) }
        let beforeClear = await wire.requests
        try await reader.clearRename(record, in: checked, history: history) { true }
        #expect(await wire.requests == beforeClear)
        #expect(try await reader.pendingRenames(in: checked, history: history).isEmpty)
    }

    @Test func protectsTheFolderAgainstPendingAndNewDescendantWrites() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let wire = FolderWire(.unknown, state: root)
        let history = KDriveRESTRenameHistory(stateDirectory: root)
        let copies = KDriveRESTFileCopyHistory(stateDirectory: root)
        let (session, page) = try await openFolderWire(wire, permittingRename: true)
        let (creator, creatorPage) = try await openFolderWire(wire, permittingCreation: true)
        let child = try await creator.openFolder(60, in: creatorPage)
        let held = try await copies.add(.init(account: child.account, trail: child.trail, name: "Pending.txt",
            contents: Data(), creatingFolder: false))
        await #expect(throws: KDriveRESTRenameFailure.awaitingReview) {
            try await session.renameEmptyFolder(id: 60, to: FolderWire.requested, in: page, history: history) { true }
        }
        #expect(await wire.renamePosts == 0)
        try await copies.revalidate(held)
        try await copies.retire(held)
        #expect(try await session.renameEmptyFolder(id: 60, to: FolderWire.requested, in: page, history: history) { true } == .needsReview)
        await #expect(throws: KDriveRESTRenameFailure.awaitingReview) {
            try await creator.createEmptyFile(named: "Blocked.txt", in: child, history: copies) { true }
        }
        #expect(await wire.renamePosts == 1)
        #expect(await wire.creationPosts == 0)
        #expect(try await creator.pendingFileCopies(in: child, history: copies).isEmpty)
    }

    @Test func remembersEmptyFolderRenameOnlyFromItsFreshExplicitGrant() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let wire = FolderWire(.verified, state: root)
        let vault = KDriveSavedConnection(backend: GeneratedLoginKeychain())
        let (session, page) = try await openFolderWire(wire, permittingRename: true, permittingCreation: true)
        let deep = try await session.openFolder(60, in: page)
        #expect(!deep.canOfferEmptyFolderRename && deep.canOfferFileRename)
        let saved = try await session.rememberConnection(in: vault, from: deep, permittingFileRenames: true,
            permittingEmptyFolderRenames: true)
        let cold = folderSession(wire)
        let top = try await cold.connectSaved(saved, from: vault)
        #expect(!top.canOfferEmptyFolderRename)
        let privatePage = try await cold.openFolder(40, in: top)
        #expect(privatePage.canOfferEmptyFolderRename && privatePage.canOfferFileRename && !privatePage.canOfferNewFiles)
        #expect(await wire.renamePosts == 0)
    }

    private func folderSession(_ wire: FolderWire) -> KDriveRESTSession {
        .init(generatedRequest: { try await wire.send($0, limit: $1) })
    }

    private func openFolderWire(_ wire: FolderWire, permittingRename: Bool = false, permittingCreation: Bool = false)
        async throws -> (KDriveRESTSession, KDriveRESTPage) {
        let session = folderSession(wire)
        let top = try await session.connect(token: Wire.token, driveID: 88, permittingFileCopies: permittingCreation,
            permittingFileRenames: permittingRename, permittingEmptyFolderRenames: permittingRename)
        return (session, try await session.openFolder(40, in: top))
    }

    private func makeSession(_ wire: Wire) -> KDriveRESTSession {
        .init(generatedRequest: { try await wire.send($0, limit: $1) })
    }

    private func open(_ wire: Wire, token: String = Wire.token, granting: Bool = false, creating: Bool = false) async throws
        -> (KDriveRESTSession, KDriveRESTPage) {
        let session = makeSession(wire)
        let root = try await session.connect(token: token, driveID: 88, permittingFileCopies: creating, permittingFileRenames: granting)
        return (session, try await session.openFolder(40, in: root))
    }

    private actor Wire {
        static let token = "generated-kdrive-rename-token"
        static let otherToken = "generated-kdrive-rename-other"
        static let original = "Original.bin"
        static let requested = "Reviewed.bin"
        private let reply: Reply
        private let state: URL
        private let loseFocusAfterSubmission: (@Sendable () -> Void)?
        private var renamed = false
        private(set) var heads = 0
        private var holding = false
        private(set) var requests = 0
        private(set) var posts = 0
        private(set) var downloads = 0

        init(_ reply: Reply, state: URL, loseFocusAfterSubmission: (@Sendable () -> Void)? = nil) {
            self.reply = reply
            self.state = state
            self.loseFocusAfterSubmission = loseFocusAfterSubmission
        }

        func waitUntilHolding() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !holding {
                guard ContinuousClock.now < deadline else { throw KDriveRESTFailure.unexpectedReply }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data) {
            let url = try #require(request.url)
            let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
            #expect(url.scheme == "https" && url.host == "api.infomaniak.com")
            #expect(auth == "Bearer " + Self.token || auth == "Bearer " + Self.otherToken)
            requests += 1
            if url.path.hasSuffix("/download") { downloads += 1; throw KDriveRESTFailure.unexpectedReply }
            if request.httpMethod == "POST" { return try await submit(request, url: url) }
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            let root = #"{"id":1,"drive_id":88,"parent_id":0,"name":"Root","type":"dir","status":null,"visibility":"is_root","capabilities":{"can_read":true}}"#
            let folder = #"{"id":40,"drive_id":88,"parent_id":1,"name":"Personal","type":"dir","status":"ok","visibility":"is_private_space","capabilities":{"can_read":true,"can_create_file":true,"can_upload":true}}"#
            let path = url.path
            let body: String
            switch path {
            case "/2/profile": body = packet(#"{"id":\#(auth == "Bearer " + Self.token ? 17 : 19)}"#)
            case "/2/drive/88": body = packet(#"{"id":88,"name":"Generated kDrive","account_id":27,"in_maintenance":false,"is_locked":false}"#)
            case "/3/drive/88/files/1": body = packet(root)
            case "/3/drive/88/files/40": body = packet(folder)
            case "/3/drive/88/files/1/files": body = listing([folder])
            case "/3/drive/88/files/40/files":
                let occupied = reply == .occupied || (reply == .conflict && posts > 0)
                let oldNameReused = reply == .oldNameReused && renamed && heads > 2
                let sibling: [String] = if occupied { [file(id: 71, name: Self.requested.uppercased())] }
                    else if oldNameReused { [file(id: 72, name: Self.original)] } else { [] }
                body = listing([file()] + sibling)
            case "/3/drive/88/files/51":
                #expect(url.query == "with=capabilities,etag,lock,hash")
                heads += 1
                if (reply == .stopPreparing && heads == 1) || (reply == .stopBefore && heads == 2)
                    || (reply == .stopReadback && heads == 3) {
                    holding = true
                    try await Task.sleep(for: .seconds(10))
                }
                body = packet(file())
            default: throw KDriveRESTFailure.unexpectedReply
            }
            let bytes = Data(body.utf8)
            #expect(bytes.count <= limit)
            return (200, bytes)
        }

        private func submit(_ request: URLRequest, url: URL) async throws -> (Int, Data) {
            guard url.path == "/2/drive/88/files/51/rename", url.query == nil, let bytes = request.httpBody else {
                throw KDriveRESTFailure.unexpectedReply
            }
            #expect(request.value(forHTTPHeaderField: "If-Match") == nil)
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            #expect(try JSONDecoder().decode([String: String].self, from: bytes) == ["name": Self.requested])
            let custody = state.appendingPathComponent("kdrive-file-renames", isDirectory: true)
            let files = try FileManager.default.contentsOfDirectory(at: custody, includingPropertiesForKeys: nil)
            let record = try #require(files.first { $0.pathExtension == "json" })
            let intent = try JSONDecoder().decode(KDriveRESTRenameIntent.self, from: Data(contentsOf: record))
            #expect(intent.fileID == 51 && intent.oldName == Self.original && intent.newName == Self.requested)
            posts += 1
            if reply == .conflict { return (409, Data(#"{"result":"error","error":{"code":"conflict_error"}}"#.utf8)) }
            if reply == .unknown { throw KDriveRESTFailure.unavailable }
            renamed = true
            if reply == .stopAfter {
                holding = true
                try await Task.sleep(for: .seconds(10))
            }
            if reply == .lost { throw KDriveRESTFailure.unavailable }
            if reply == .malformed { return (200, Data(packet("{}").utf8)) }
            let receipt = #"{"cancel_id":"opaque-rename-receipt","valid_until":1795000000}"#
            loseFocusAfterSubmission?()
            return (200, Data(packet(receipt).utf8))
        }

        private func packet(_ value: String) -> String { #"{"result":"success","data":\#(value)}"# }
        private func listing(_ items: [String]) -> String {
            #"{"result":"success","data":[\#(items.joined(separator: ","))],"cursor":null,"has_more":false,"response_at":1795000000}"#
        }

        private func file(id: Int = 51, name: String? = nil) -> String {
            let name = name ?? (renamed ? Self.requested : Self.original)
            let updated = reply == .reedited && renamed
            let tag = renamed || (reply == .changedTag && heads > 1) ? "23456789abcdef01" : "0123456789abcdef"
            let hash = updated ? "xxh3:1d2e3f4012345678" : "xxh3:0d2e3f4012345678"
            return #"{"id":\#(id),"drive_id":88,"parent_id":40,"name":"\#(name)","type":"file","status":"ok","visibility":"is_in_private_space","size":5242880,"revised_at":\#(updated ? 1794000001 : 1794000000),"lock":null,"etag":"\#(tag)","hash":"\#(hash)","capabilities":{"can_read":true,"can_rename":\#(reply != .denied)}}"#
        }
    }

    private actor FolderWire {
        static let requested = "Reviewed Folder"
        private let reply: FolderReply
        private let state: URL
        private var renamed = false
        private var heads = 0
        private var holding = false
        private(set) var childReads = 0
        private(set) var renamePosts = 0
        private(set) var creationPosts = 0
        private(set) var requests = 0

        init(_ reply: FolderReply, state: URL) { self.reply = reply; self.state = state }

        var hasChild: Bool {
            reply == .notEmpty || (reply == .lateChildBefore && childReads > 1) || (reply == .lateChildAfter && renamed)
        }

        func waitForStop() async throws {
            let limit = ContinuousClock.now + .seconds(5)
            while !holding {
                guard ContinuousClock.now < limit else { throw KDriveRESTFailure.unexpectedReply }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data) {
            let url = try #require(request.url)
            #expect(url.scheme == "https" && url.host == "api.infomaniak.com")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + Wire.token)
            requests += 1
            if request.httpMethod == "POST" { return try await submit(request, path: url.path, query: url.query) }
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            let root = #"{"id":1,"drive_id":88,"parent_id":0,"name":"Root","type":"dir","status":null,"visibility":"is_root","capabilities":{"can_read":true}}"#
            let personal = #"{"id":40,"drive_id":88,"parent_id":1,"name":"Personal","type":"dir","status":"ok","visibility":"is_private_space","capabilities":{"can_read":true}}"#
            let answer: String
            switch url.path {
            case "/2/profile": answer = packet(#"{"id":17}"#)
            case "/2/drive/88": answer = packet(#"{"id":88,"name":"Generated kDrive","account_id":27,"in_maintenance":false,"is_locked":false}"#)
            case "/3/drive/88/files/1": answer = packet(root)
            case "/3/drive/88/files/40": answer = packet(personal)
            case "/3/drive/88/files/1/files": answer = listing([personal])
            case "/3/drive/88/files/40/files":
                let occupied = reply == .occupiedFile || reply == .occupiedFolder || (reply == .conflict && renamePosts > 0)
                let sibling = #"{"id":61,"drive_id":88,"parent_id":40,"name":"REVIEWED FOLDER","type":"\#(reply == .occupiedFile ? "file" : "dir")","size":0,"status":"ok","visibility":"is_in_private_space"}"#
                answer = listing(occupied ? [folder(), sibling] : [folder()])
            case "/3/drive/88/files/60":
                if url.query == "with=capabilities,etag,lock,hash" { heads += 1 }
                answer = packet(folder())
            case "/3/drive/88/files/60/files":
                childReads += 1
                if reply == .stopBefore && childReads == 2 {
                    holding = true
                    try await Task.sleep(for: .seconds(10))
                }
                let child = #"{"id":62,"drive_id":88,"parent_id":60,"name":"New Child.txt","type":"file","size":1,"status":"ok","visibility":"is_in_private_space"}"#
                answer = listing(hasChild ? [child] : [], more: reply == .incomplete)
            default: throw KDriveRESTFailure.unexpectedReply
            }
            let bytes = Data(answer.utf8)
            #expect(bytes.count <= limit)
            return (200, bytes)
        }

        private func submit(_ request: URLRequest, path: String, query: String?) async throws -> (Int, Data) {
            guard path == "/2/drive/88/files/60/rename" else {
                creationPosts += 1
                throw KDriveRESTFailure.unexpectedReply
            }
            #expect(query == nil && request.value(forHTTPHeaderField: "If-Match") == nil)
            let requestBody = try #require(request.httpBody)
            #expect(try JSONDecoder().decode([String: String].self, from: requestBody) == ["name": Self.requested])
            let directory = state.appendingPathComponent("kdrive-file-renames", isDirectory: true)
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let record = try #require(files.first { $0.pathExtension == "json" })
            let intent = try JSONDecoder().decode(KDriveRESTRenameIntent.self, from: Data(contentsOf: record))
            #expect(intent.isFolder && intent.fileID == 60 && intent.parentID == 40 && intent.revision == nil)
            #expect(intent.emptyFolder?.createdBy == 17 && intent.newName == Self.requested)
            renamePosts += 1
            if reply == .conflict { return (409, Data(#"{"result":"error","error":{"code":"conflict_error"}}"#.utf8)) }
            if reply == .unknown { throw KDriveRESTFailure.unavailable }
            renamed = true
            if reply == .stopAfter {
                holding = true
                try await Task.sleep(for: .seconds(10))
            }
            if reply == .lost { throw KDriveRESTFailure.unavailable }
            return (200, Data(packet(#"{"cancel_id":"generated-folder-rename-token","valid_until":1795000000}"#).utf8))
        }

        private func folder() -> String {
            let createdAt = reply == .replacedAfter && renamed ? 1794000100 : 1794000000
            let tag = renamed || (reply == .changed && heads > 2) ? "23456789abcdef01" : "0123456789abcdef"
            let projection = switch reply {
            case .omittedTag: ""
            case .opaqueTag: #""etag":"opaque-folder-state","#
            default: #""etag":"\#(tag)","#
            }
            return #"{"id":60,"drive_id":88,"parent_id":40,"name":"\#(renamed ? Self.requested : "Empty Folder")","type":"dir","status":"ok","visibility":"is_in_private_space","created_by":\#(reply == .foreignCreator ? 19 : 17),"created_at":\#(createdAt),"lock":null,\#(projection)"capabilities":{"can_read":true,"can_rename":true,"can_create_file":true,"can_upload":true}}"#
        }

        private func packet(_ value: String) -> String { #"{"result":"success","data":\#(value)}"# }
        private func listing(_ items: [String], more: Bool = false) -> String {
            #"{"result":"success","data":[\#(items.joined(separator: ","))],"cursor":\#(more ? "\"page-2\"" : "null"),"has_more":\#(more),"response_at":1795000000}"#
        }
    }
}
#endif
