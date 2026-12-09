import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @testable import FileOperations
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Synchronization
import Testing

#if DEBUG
@Suite struct KDriveRESTDownloadTests {
    @Test func copiesCheckedBinaryBytesWithALocalMarkAndReopenedUndo() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let page = try await fixture.privateFolder()
        #expect(page.canOfferFileDownload && !page.permitsOriginalTextSave)
        let plan = try await fixture.prepare(page)
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        let result = await fixture.engine.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded)
        #expect(try Data(contentsOf: fixture.output) == Wire.body)
        #expect(try fixture.output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
        let record = try #require(result.recordID)
        let reopened = RecoverableFileOperations(journalDirectory: fixture.journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        #expect(await reopened.undo(recordID: record).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        let reads = await (fixture.wire.accountReads, fixture.wire.metadataReads, fixture.wire.bodyReads)
        #expect(reads == (3, 2, 1))
    }

    @Test func refusesOccupiedDestinationAndRetiredPageWithoutBodyReads() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let page = try await fixture.privateFolder()
        await #expect(throws: KDriveRESTFailure.changed) {
            try await fixture.prepare(page, current: { false })
        }
        let fresh = try await fixture.session.refresh(page)
        await #expect(throws: KDriveRESTFailure.changed) { try await fixture.prepare(page) }
        try Wire.body.write(to: fixture.output, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) { try await fixture.prepare(fresh) }
        let counts = await (fixture.wire.metadataReads, fixture.wire.bodyReads)
        #expect(counts == (0, 0))
        #expect(try Data(contentsOf: fixture.output) == Wire.body)
    }

    @Test func downloadsFromTheProviderHandoffWithoutForwardingBearerCredentials() async throws {
        let fixture = try Fixture(.providerHandoff)
        defer { fixture.remove() }
        let page = try await fixture.privateFolder()
        let plan = try await fixture.prepare(page)
        #expect(await fixture.engine.performReceivedFile(plan).result.disposition == .succeeded)
        #expect(try Data(contentsOf: fixture.output) == Wire.body)
        #expect(await fixture.wire.bodyReads == 1)
        #expect(await fixture.wire.deliveryReads == 1)
    }

    @Test(arguments: [
        "http://node-01.download.kdrive.infomaniakusercontent.com/file",
        "https://node-01.download.kdrive.infomaniakusercontent.com.example.test/file",
        "https://node-01.download.kdrive.infomaniakusercontent.com:444/file",
        "https://user@node-01.download.kdrive.infomaniakusercontent.com/file"
    ])
    func refusesUnqualifiedDownloadHandoffsBeforeRequestingTheirURL(_ location: String) async throws {
        let fixture = try Fixture(.redirect, redirectLocation: location)
        defer { fixture.remove() }
        let page = try await fixture.privateFolder()
        await #expect(throws: KDriveRESTFailure.unexpectedReply) { try await fixture.prepare(page) }
        #expect(await fixture.wire.bodyReads == 1)
        #expect(await fixture.wire.otherHostRequests == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
    }

    enum LargerDownload: CaseIterable, Sendable {
        case direct, handoff, changedBeforeRead, changedAfterRead, short, wrongLength, secondHandoff, retiredBeforeBody, retired
    }

    @Test(arguments: LargerDownload.allCases) @MainActor
    func stagesOneLargerCurrentRevisionAndPreservesLocalUndo(_ mode: LargerDownload) async throws {
        let fixture = try Fixture(largerDownload: mode)
        defer { fixture.remove() }
        let page = try await fixture.privateFolder()
        let item = try #require(page.items.first { $0.id == 51 })
        #expect(item.canDownloadToMac && !item.canDownload)
        await #expect(throws: KDriveRESTFailure.downloadStagingUnavailable) { try await fixture.prepare(page) }
        let bytes = Wire.largeBody
        if mode == .direct {
            let occupant = Data([9, 7])
            try occupant.write(to: fixture.output, options: .withoutOverwriting)
            await #expect(throws: FileOperationFailure.conflict) { try await fixture.prepare(page, staging: true) }
            #expect(try Data(contentsOf: fixture.output) == occupant)
            #expect(await fixture.wire.bodyReads == 0)
            try FileManager.default.removeItem(at: fixture.output)
        }

        var current = true
        var progress: [Int] = []
        let prepare = {
            try await fixture.prepare(page, staging: true, progress: { completed, total in
                #expect(total == bytes.count)
                progress.append(completed)
                if mode == .retiredBeforeBody || (mode == .retired && completed > 0) { current = false }
            }, current: { current })
        }
        if mode == .direct || mode == .handoff {
            let plan = try await prepare()
            #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
            #expect(progress.first == 0 && progress.last == bytes.count && progress.count > 2)
            let result = await fixture.engine.performReceivedFile(plan)
            #expect(result.result.disposition == .succeeded)
            #expect(try Data(contentsOf: fixture.output) == bytes)
            #expect(try fixture.output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
            let record = try #require(result.recordID)
            let reopened = RecoverableFileOperations(journalDirectory: fixture.journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            #expect(await reopened.undo(recordID: record).result.disposition == .succeeded)
        } else {
            let expected: KDriveRESTFailure = [.short, .wrongLength, .secondHandoff].contains(mode) ? .unexpectedReply : .changed
            await #expect(throws: expected) { try await prepare() }
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        #expect(await fixture.wire.bodyReads == ([.changedBeforeRead, .retiredBeforeBody].contains(mode) ? 0 : 1))
        #expect(await fixture.wire.deliveryReads == ([.handoff, .secondHandoff].contains(mode) ? 1 : 0))
        #expect(await fixture.wire.otherHostRequests == 0)
        let stage = fixture.root.appendingPathComponent("kdrive-download-staging")
        if FileManager.default.fileExists(atPath: stage.path) {
            #expect(Set(try FileManager.default.contentsOfDirectory(atPath: stage.path)) == [".record-lock", ".traverse-kdrive-download-v1"])
        }
    }

    @Test(arguments: [Variant.accountChanged, .parentChanged, .shared, .missingTag, .alias, .downloadDenied,
                      .changedRevision, .redirect, .responseLink, .partialBody, .range])
    func refusesScopeAndUnqualifiedResponsesBeforeLocalPublication(_ variant: Variant) async throws {
        let fixture = try Fixture(variant)
        defer { fixture.remove() }
        let page = try await fixture.privateFolder()
        await #expect(throws: variant.failure) { try await fixture.prepare(page) }
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        #expect(await fixture.wire.bodyReads == (variant.startsBody ? 1 : 0))
    }

    enum VersionMode: Equatable, Sendable {
        case available, duplicateID, expiresBeforeRead, expiresAfterRead, redirect, range
        case copy, copyOccupied, copyExpired
        case compare, compareStaleHead, compareChangedHead, compareRemovedVersion, compareInvalidText, compareLargeHead

        var copiesVersion: Bool { [.copy, .copyOccupied, .copyExpired].contains(self) }
        var comparesText: Bool { [.compare, .compareStaleHead, .compareChangedHead, .compareRemovedVersion, .compareInvalidText, .compareLargeHead].contains(self) }
    }

    @Test(arguments: [VersionMode.available, .duplicateID, .expiresBeforeRead, .expiresAfterRead, .redirect, .range])
    func earlierVersionUsesOnlyTheSelectedVersionAndCheckedLocalPublication(_ mode: VersionMode) async throws {
        let fixture = try Fixture(versionMode: mode)
        defer { fixture.remove() }
        let page = try await fixture.privateFolder()
        let session = fixture.session
        if mode == .duplicateID {
            await #expect(throws: KDriveRESTFailure.unexpectedReply) { try await session.versionHistory(for: 51, in: page) { true } }
            #expect(await fixture.wire.versionReads == 0)
            return
        }
        let history = try await session.versionHistory(for: 51, in: page) { true }
        #expect(history.fileName == "Sample.zip" && history.hasMore)
        #expect(history.versions.map(\.id) == [8, 7])
        #expect(history.versions[1].keepForever && !history.canOpenText(history.versions[1]))
        let prepare: @Sendable () async throws -> ReceivedFilePlan = {
            try await session.prepareVersionDownload(7, from: history, in: page, to: fixture.output, using: fixture.engine,
                chosenCloudRoots: [], retaining: true, confirming: { true })
        }
        if mode == .available {
            let occupant = Data("keep this file".utf8)
            try occupant.write(to: fixture.output, options: .withoutOverwriting)
            await #expect(throws: FileOperationFailure.conflict) { try await prepare() }
            #expect(try Data(contentsOf: fixture.output) == occupant)
            #expect(await fixture.wire.versionReads == 0)
            try FileManager().removeItem(at: fixture.output)
            let plan = try await prepare()
            let result = await fixture.engine.performReceivedFile(plan)
            #expect(result.result.disposition == .succeeded)
            #expect(try Data(contentsOf: fixture.output) == Wire.earlier)
            #expect(try fixture.output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
            let id = try #require(result.recordID)
            let reopened = RecoverableFileOperations(journalDirectory: fixture.journal,
                receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            #expect(await reopened.undo(recordID: id).result.disposition == .succeeded)
            let fresh = try await session.refresh(page)
            await #expect(throws: KDriveRESTFailure.changed) {
                try await session.prepareVersionDownload(7, from: history, in: fresh, to: fixture.output, using: fixture.engine,
                    chosenCloudRoots: [], retaining: true, confirming: { true })
            }
        } else {
            let failure: KDriveRESTFailure = [.expiresBeforeRead, .expiresAfterRead].contains(mode) ? .changed : .unexpectedReply
            await #expect(throws: failure) { try await prepare() }
        }
        #expect(!FileManager().fileExists(atPath: fixture.output.path))
        #expect(await fixture.wire.versionReads == (mode == .expiresBeforeRead ? 0 : 1))
        let unrelated = await (fixture.wire.bodyReads, fixture.wire.posts)
        #expect(unrelated == (0, 0))
    }

    @Test(arguments: [VersionMode.compare, .compareStaleHead, .compareChangedHead, .compareRemovedVersion, .compareInvalidText, .compareLargeHead])
    func comparesEarlierTextOnlyWithTheCurrentRevisionFromThatHistory(_ mode: VersionMode) async throws {
        let fixture = try Fixture(versionMode: mode)
        defer { fixture.remove() }
        let page = try await fixture.privateFolder()
        let session = fixture.session
        let history = try await session.versionHistory(for: 51, in: page) { true }
        let earlier = try #require(history.versions.first { $0.id == 7 })
        #expect(history.canOpenText(earlier) && history.canCompareText(earlier) == (mode != .compareLargeHead))
        #expect(!page.permitsOriginalTextSave)
        await #expect(throws: KDriveRESTFailure.changed) {
            try await session.compareVersionText(earlier.id, from: history, in: page) { false }
        }
        #expect(await (fixture.wire.versionReads, fixture.wire.bodyReads) == (0, 0))
        if mode == .compare {
            let pair = try await session.compareVersionText(earlier.id, from: history, in: page) { true }
            #expect(pair.left.encoded == Wire.earlierText && pair.right.encoded == Wire.currentText)
            let refreshed = try await session.refresh(page)
            await #expect(throws: KDriveRESTFailure.changed) {
                try await session.compareVersionText(earlier.id, from: history, in: refreshed) { true }
            }
        } else if mode == .compareInvalidText {
            await #expect(throws: KDriveRESTTextSaveFailure.invalidText) {
                try await session.compareVersionText(earlier.id, from: history, in: page) { true }
            }
        } else {
            await #expect(throws: KDriveRESTFailure.changed) {
                try await session.compareVersionText(earlier.id, from: history, in: page) { true }
            }
        }
        let earlierReads = mode == .compareStaleHead || mode == .compareLargeHead ? 0 : 1
        let currentReads = [.compare, .compareChangedHead, .compareRemovedVersion].contains(mode) ? 1 : 0
        #expect(await (fixture.wire.versionReads, fixture.wire.bodyReads, fixture.wire.posts) == (earlierReads, currentReads, 0))
    }

    @Test(arguments: [VersionMode.copy, .copyOccupied, .copyExpired])
    func copiesAnEarlierVersionToASeparateNameAndNeverUploadsAnExpiredSelection(_ mode: VersionMode) async throws {
        let fixture = try Fixture(versionMode: mode)
        defer { fixture.remove() }
        let page = try await fixture.privateFolder(allowingCopies: true)
        #expect(page.items.first?.canBrowseVersions == true && page.items.first?.canDownload == false)
        let session = fixture.session
        let versions = try await session.versionHistory(for: 51, in: page) { true }
        let records = KDriveRESTFileCopyHistory(stateDirectory: fixture.root)
        await #expect(throws: KDriveRESTFileCopyFailure.invalidName) {
            try await session.copyVersion(7, from: versions, named: "SAMPLE.ZIP", in: page, history: records) { true }
        }
        let result = try await session.copyVersion(7, from: versions, named: Wire.copyName, in: page, history: records) { true }
        switch mode {
        case .copy:
            #expect(result == .verified(name: Wire.copyName, localRecordRetained: false))
        case .copyOccupied:
            #expect(result == .nameInUse(localRecordRetained: false))
        case .copyExpired:
            #expect(result == .notSubmitted(localRecordRetained: false))
        default: Issue.record("Unexpected test mode")
        }
        let requests = await (fixture.wire.versionReads, fixture.wire.bodyReads, fixture.wire.copyReads, fixture.wire.posts)
        let publication = mode == .copy ? 1 : 0
        #expect(requests == (mode == .copyOccupied ? 0 : 1, 0, publication, publication))
        #expect(try await session.pendingFileCopies(in: page, history: records).isEmpty)
    }

    enum GroupMode: Equatable, Sendable, CaseIterable { case verified, occupied, lostSecond, stopAfterFirst, renamed }

    @MainActor
    @Test(arguments: GroupMode.allCases)
    func batchKeepsVerifiedFilesAndStopsBeforeSubmittingTheNextOne(_ mode: GroupMode) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let wire = GroupWire(mode)
        let session = KDriveRESTSession(generatedHTTPReply: { try await wire.receive($0, limit: $1) })
        let initial = try await session.connect(token: Wire.token, driveID: 88, permittingFileCopies: true)
        let page = try await session.openFolder(40, in: initial)
        var inputs: [KDriveRESTUploadSelection] = []
        for (index, name) in GroupWire.names.enumerated() {
            let url = root.appendingPathComponent(name)
            try GroupWire.bytes[index].write(to: url, options: .withoutOverwriting)
            inputs.append(try await KDriveRESTUploadSelection.observe(url, excluding: [], retaining: true))
        }
        let history = KDriveRESTFileCopyHistory(stateDirectory: root)
        var progress: [Int] = []
        let report = try await session.uploadLocalFiles(inputs, in: page, excluding: [], history: history,
            reporting: { completed, _ in progress.append(completed) }, confirming: {
                mode != .stopAfterFirst || !progress.contains(1)
            })
        let names = await wire.submitted
        let open = try await session.pendingFileCopies(in: page, history: history)
        #expect(report.total == 3)
        switch mode {
        case .verified:
            #expect(report.verified == 3, "Stop \(String(describing: report.stop))")
            #expect(report.stop == nil && names == GroupWire.names && open.isEmpty)
            #expect(progress == [0, 1, 2])
        case .occupied:
            guard case .refused(let name, _) = report.stop else { Issue.record("The occupied name was not refused"); return }
            #expect(name == GroupWire.names[1] && report.verified == 0 && names.isEmpty && open.isEmpty && progress.isEmpty)
        case .lostSecond:
            guard case .unconfirmed(let name) = report.stop else { Issue.record("The unconfirmed upload was hidden"); return }
            #expect(name == GroupWire.names[1] && report.verified == 1 && names == Array(GroupWire.names.prefix(2))
                && open.map(\.name) == [name])
        case .stopAfterFirst:
            guard case .cancelled = report.stop else { Issue.record("The retired upload selection was not stopped"); return }
            #expect(report.verified == 1 && names == [GroupWire.names[0]] && open.isEmpty && progress == [0, 1])
        case .renamed:
            guard case .savedUnderDifferentName(let requested, let actual, let retained) = report.stop else {
                Issue.record("The alternate publication name was lost")
                return
            }
            #expect(requested == GroupWire.names[0] && actual == GroupWire.alternateName && !retained)
            #expect(report.verified == 1 && names == [requested] && open.isEmpty && progress == [0])
        }
        for (index, name) in GroupWire.names.enumerated() {
            #expect(try Data(contentsOf: root.appendingPathComponent(name)) == GroupWire.bytes[index])
        }
    }

    private actor GroupWire {
        static let names = ["Alpha.txt", "Beta.txt", "Gamma.txt"]
        static let bytes = [Data("First".utf8), Data("Secondly".utf8), Data("Last".utf8)]
        static let alternateName = "Alpha (2).txt"
        private let base = Wire(.ordinary, duplicating: nil, versionMode: nil)
        private let mode: GroupMode
        private(set) var submitted: [String] = []

        init(_ mode: GroupMode) { self.mode = mode }

        func receive(_ request: URLRequest, limit: Int) async throws -> (Int, Data, [String: String]) {
            guard let url = request.url, url.scheme == "https", url.host == "api.infomaniak.com",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer " + Wire.token else {
                throw KDriveRESTFailure.unexpectedReply
            }
            if request.httpMethod == "POST" {
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let index = submitted.count
                guard url.path == "/3/drive/88/upload", Self.names.indices.contains(index) else {
                    throw KDriveRESTFailure.unexpectedReply
                }
                try #require(query.contains(.init(name: "directory_id", value: "40")))
                try #require(query.contains(.init(name: "file_name", value: Self.names[index])))
                try #require(query.contains(.init(name: "conflict", value: "error")))
                try #require(request.httpBody == Self.bytes[index])
                submitted.append(Self.names[index])
                if mode == .lostSecond && index == 1 { return (503, Data(), [:]) }
                return (200, Data(#"{"result":"success","data":\#(file(index))}"#.utf8), [:])
            }
            if url.path == "/3/drive/88/files/40/files" {
                let occupied = mode == .occupied ? [file(1, name: "BETA.TXT")] : []
                let populated = (submitted.indices.map { file($0) } + occupied).joined(separator: ",")
                let listing = #"{"result":"success","data":[\#(populated)],"cursor":null,"has_more":false,"response_at":1795000000}"#
                return (200, Data(listing.utf8), [:])
            }
            for index in submitted.indices {
                let id = 81 + index
                if url.path == "/3/drive/88/files/\(id)" {
                    return (200, Data(#"{"result":"success","data":\#(file(index))}"#.utf8), [:])
                }
                if url.path == "/2/drive/88/files/\(id)/download" {
                    return (200, Self.bytes[index], ["Content-Type": "text/plain"])
                }
            }
            return try await base.receive(request, limit: limit)
        }

        private func file(_ index: Int, name: String? = nil) -> String {
            let actual = name ?? (mode == .renamed && index == 0 ? Self.alternateName : Self.names[index])
            return #"{"id":\#(81 + index),"drive_id":88,"parent_id":40,"name":"\#(actual)","type":"file","status":"ok","visibility":"is_in_private_space","size":\#(Self.bytes[index].count),"mime_type":"text/plain","capabilities":{"can_read":true,"can_download":true},"etag":"abcdef9876543210"}"#
        }
    }

    enum Variant: Equatable, Sendable {
        case ordinary, accountChanged, parentChanged, shared, missingTag, alias, downloadDenied
        case changedRevision, redirect, providerHandoff, responseLink, partialBody, range

        var startsBody: Bool { [.changedRevision, .redirect, .responseLink, .partialBody, .range].contains(self) }
        var failure: KDriveRESTFailure {
            if self == .downloadDenied { return .accessDenied }
            return startsBody && self != .changedRevision ? .unexpectedReply : .changed
        }
    }

    enum DuplicateMode: Sendable, CaseIterable { case verified, occupied, changed, noPermission }

    @Test(arguments: DuplicateMode.allCases)
    func duplicatesOneExactRevisionWithoutReplacingAServerItem(_ mode: DuplicateMode) async throws {
        let fixture = try Fixture(duplicating: mode)
        defer { fixture.remove() }
        let page = try await fixture.privateFolder(allowingCopies: true)
        let history = KDriveRESTFileCopyHistory(stateDirectory: fixture.root)
        let session = fixture.session
        #expect(page.canOfferNewFiles)
        await #expect(throws: KDriveRESTFileCopyFailure.invalidName) {
            try await session.duplicateFile(id: 51, named: "SAMPLE.ZIP", in: page, history: history) { true }
        }
        if mode == .noPermission {
            await #expect(throws: KDriveRESTFailure.accessDenied) {
                try await session.duplicateFile(id: 51, named: Wire.copyName, in: page, history: history) { true }
            }
        } else {
            let result = try await session.duplicateFile(id: 51, named: Wire.copyName, in: page, history: history) { true }
            switch mode {
            case .verified: #expect(result == .verified(name: Wire.copyName, localRecordRetained: false))
            case .occupied: #expect(result == .nameInUse(localRecordRetained: false))
            case .changed: #expect(result == .notSubmitted(localRecordRetained: false))
            case .noPermission: break
            }
        }
        let reads = await (fixture.wire.metadataReads, fixture.wire.bodyReads, fixture.wire.copyReads, fixture.wire.posts)
        switch mode {
        case .verified: #expect(reads == (3, 1, 1, 1))
        case .occupied: #expect(reads == (0, 0, 0, 0))
        case .changed: #expect(reads == (3, 1, 0, 0))
        case .noPermission: #expect(reads == (1, 0, 0, 0))
        }
        #expect(try await session.pendingFileCopies(in: page, history: history).isEmpty)
    }

    enum PaneCopyMode: Sendable, CaseIterable {
        case verified, occupied, staleSource, revisedBeforeRead, revisedBeforeSend, deniedDestination, movedDestination
        case uncertain, disconnectedDuringSend
    }

    enum VersionPaneCopyMode: Sendable, CaseIterable { case verified, occupied, expired, changedHead, stalePane, uncertain }

    @Test(arguments: VersionPaneCopyMode.allCases)
    func copiesOnlyTheReviewedEarlierVersionToTheReceivingConnection(_ mode: VersionPaneCopyMode) async throws {
        let versionMode: VersionMode = switch mode {
        case .expired: .copyExpired
        case .changedHead: .compareStaleHead
        default: .available
        }
        let fixture = try Fixture(versionMode: versionMode)
        defer { fixture.remove() }
        let sender = fixture.session
        let source = try await fixture.privateFolder()
        let history = try await sender.versionHistory(for: 51, in: source) { true }
        let offer = try await sender.versionSourceForPaneCopy(7, from: history, in: source)
        #expect(!source.canOfferNewFiles)
        #expect(await fixture.wire.versionReads == 0)

        let receivingMode: PaneCopyMode = switch mode {
        case .occupied: .occupied
        case .uncertain: .uncertain
        default: .verified
        }
        let wire = PaneReceiverWire(receivingMode, contents: Wire.earlier)
        let receiver = KDriveRESTSession(generatedHTTPReply: { try await wire.receive($0, limit: $1) })
        let root = try await receiver.connect(token: PaneReceiverWire.token, driveID: 89, permittingFileCopies: true)
        let target = try await receiver.openFolder(40, in: root)
        let records = KDriveRESTFileCopyHistory(stateDirectory: fixture.root)
        let checkedSource = mode == .stalePane ? try await sender.refresh(source) : source
        if mode == .changedHead || mode == .stalePane {
            await #expect(throws: KDriveRESTFailure.changed) {
                try await receiver.copyFileFromPane(offer, named: Wire.copyName, in: target, history: records) { true }
            }
        } else {
            let result = try await receiver.copyFileFromPane(offer, named: Wire.copyName, in: target, history: records) { true }
            switch mode {
            case .verified: #expect(result == .verified(name: Wire.copyName, localRecordRetained: false))
            case .occupied: #expect(result == .nameInUse(localRecordRetained: false))
            case .expired: #expect(result == .notSubmitted(localRecordRetained: false))
            case .uncertain: #expect(result == .needsReview)
            default: Issue.record("Unexpected version-copy outcome")
            }
        }
        let readEarlier = [.verified, .expired, .uncertain].contains(mode)
        #expect(await (fixture.wire.versionReads, fixture.wire.bodyReads, fixture.wire.posts) == (readEarlier ? 1 : 0, 0, 0))
        #expect(await wire.posts == ([.verified, .uncertain].contains(mode) ? 1 : 0))
        #expect(await wire.bodyReads == (mode == .verified ? 1 : 0))
        #expect(try await sender.pendingFileCopies(in: checkedSource, history: records).isEmpty)
        let pending = try await receiver.pendingFileCopies(in: target, history: records)
        #expect(pending.count == (mode == .uncertain ? 1 : 0))
        if let record = pending.first {
            #expect(try await receiver.checkFileCopy(record, in: target, history: records) { true } == .matchingContents)
            #expect(await wire.posts == 1)
        }
    }

    enum CopySettlementMode: Sendable, CaseIterable {
        case inactiveBeforeSubmission, inactiveAfterSubmission, changedBytes, stopped, stoppedAtReply
    }

    @Test(arguments: CopySettlementMode.allCases)
    func completesAcknowledgedCopyReadbackWithoutRequiringTheSourcePane(_ mode: CopySettlementMode) async throws {
        let active = LockedBox(true)
        let fixture = try Fixture(paneCopy: mode == .inactiveBeforeSubmission ? .movedDestination : .verified, finalPaneObservation: {
            if mode == .inactiveBeforeSubmission { active.withLock { $0 = false } }
        })
        defer { fixture.remove() }
        let sender = fixture.session
        let source = try await fixture.privateFolder()
        let offer = try await sender.observeFileForPaneCopy(51, in: source) { true }
        let wire = PaneReceiverWire(.verified, settlement: mode, afterAccepting: { active.withLock { $0 = false } })
        let receiver = KDriveRESTSession(generatedHTTPReply: { try await wire.receive($0, limit: $1) })
        let root = try await receiver.connect(token: PaneReceiverWire.token, driveID: 89, permittingFileCopies: true)
        let target = try await receiver.openFolder(40, in: root)
        let history = KDriveRESTFileCopyHistory(stateDirectory: fixture.root)
        let task = Task {
            try await receiver.copyFileFromPane(offer, named: Wire.copyName, in: target, history: history) { active.withLock { $0 } }
        }
        if mode == .stopped {
            do { try await wire.waitForReadback() }
            catch { task.cancel(); _ = await task.result; throw error }
            task.cancel()
        }
        if mode == .stoppedAtReply {
            do { try await wire.waitForUploadReply() }
            catch { task.cancel(); await wire.deliverUploadReply(); _ = await task.result; throw error }
            task.cancel()
            await wire.deliverUploadReply()
        }
        let result = try await task.value
        switch mode {
        case .inactiveBeforeSubmission: #expect(result == .notSubmitted(localRecordRetained: false))
        case .inactiveAfterSubmission: #expect(result == .verified(name: Wire.copyName, localRecordRetained: false))
        case .changedBytes, .stopped, .stoppedAtReply: #expect(result == .needsReview)
        }
        let submitted = mode != .inactiveBeforeSubmission
        let warmReads = submitted && mode != .stoppedAtReply ? 1 : 0
        #expect(await (wire.posts, wire.bodyReads) == (submitted ? 1 : 0, warmReads))
        #expect(await fixture.wire.posts == 0)
        #expect(try await sender.pendingFileCopies(in: source, history: history).isEmpty)
        let pending = try await receiver.pendingFileCopies(in: target, history: history)
        #expect(pending.count == ([.changedBytes, .stopped, .stoppedAtReply].contains(mode) ? 1 : 0))
        if let record = pending.first {
            let checked = try await receiver.checkFileCopy(record, in: target, history: history) { true }
            #expect(checked == .acknowledgedFile(name: Wire.copyName, matches: mode != .changedBytes))
            #expect(await (wire.posts, wire.bodyReads) == (1, warmReads + 1))
        }
    }

    @Test(arguments: PaneCopyMode.allCases)
    func checkedPaneCopyUsesTheReceivingAccountAndKeepsUncertainWorkThere(_ mode: PaneCopyMode) async throws {
        let wire = PaneReceiverWire(mode)
        let fixture = try Fixture(paneCopy: mode, finalPaneObservation: { await wire.moveDestination() })
        defer { fixture.remove() }
        let source = try await fixture.privateFolder()
        let observed = try await fixture.session.observeFileForPaneCopy(51, in: source) { true }
        #expect(await fixture.wire.bodyReads == 0)
        let receiver = KDriveRESTSession(generatedHTTPReply: { try await wire.receive($0, limit: $1) })
        let root = try await receiver.connect(token: PaneReceiverWire.token, driveID: 89,
            permittingFileCopies: mode != .deniedDestination)
        let target = try await receiver.openFolder(40, in: root)
        let history = KDriveRESTFileCopyHistory(stateDirectory: fixture.root)
        if mode == .verified {
            let missingState = fixture.root.appendingPathComponent("Uncreated Activity", isDirectory: true)
            #expect(try await receiver.pendingFileCopies(in: target, history: .init(stateDirectory: missingState)).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: missingState.path))
        }
        let currentSource = mode == .staleSource ? try await fixture.session.refresh(source) : source
        if mode == .deniedDestination {
            #expect(!target.canReceiveFileCopy(from: source))
            await #expect(throws: KDriveRESTFileCopyFailure.unavailable) {
                try await receiver.copyFileFromPane(observed, named: Wire.copyName, in: target, history: history) { true }
            }
        } else if mode == .revisedBeforeRead || mode == .staleSource {
            await #expect(throws: KDriveRESTFailure.changed) {
                try await receiver.copyFileFromPane(observed, named: Wire.copyName, in: target, history: history) { true }
            }
        } else if mode == .disconnectedDuringSend {
            let copy = Task { try await receiver.copyFileFromPane(observed, named: Wire.copyName, in: target, history: history) { true } }
            defer { copy.cancel() }
            for _ in 0..<300 {
                if await wire.posts > 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(await wire.posts == 1)
            await receiver.disconnect()
            #expect(try await copy.value == .needsReview)
        } else {
            let result = try await receiver.copyFileFromPane(observed, named: Wire.copyName, in: target, history: history) { true }
            switch mode {
            case .verified: #expect(result == .verified(name: Wire.copyName, localRecordRetained: false))
            case .occupied: #expect(result == .nameInUse(localRecordRetained: false))
            case .revisedBeforeSend, .movedDestination: #expect(result == .notSubmitted(localRecordRetained: false))
            case .uncertain: #expect(result == .needsReview)
            default: Issue.record("Unexpected pane result")
            }
        }
        let expectedSourceReads = [.verified, .revisedBeforeSend, .movedDestination, .uncertain, .disconnectedDuringSend].contains(mode) ? 1 : 0
        #expect(await fixture.wire.bodyReads == expectedSourceReads)
        #expect(await fixture.wire.posts == 0)
        #expect(await wire.posts == ([.verified, .uncertain, .disconnectedDuringSend].contains(mode) ? 1 : 0))
        #expect(await wire.bodyReads == (mode == .verified ? 1 : 0))
        #expect(try await fixture.session.pendingFileCopies(in: currentSource, history: history).isEmpty)
        let reviewingPage: KDriveRESTPage
        if mode == .disconnectedDuringSend {
            let reopened = try await receiver.connect(token: PaneReceiverWire.token, driveID: 89, permittingFileCopies: true)
            reviewingPage = try await receiver.openFolder(40, in: reopened)
        } else { reviewingPage = target }
        let pending = try await receiver.pendingFileCopies(in: reviewingPage, history: history)
        #expect(pending.count == ([.uncertain, .disconnectedDuringSend].contains(mode) ? 1 : 0))
        if let record = pending.first {
            #expect(try await receiver.checkFileCopy(record, in: reviewingPage, history: history) { true } == .matchingContents)
            #expect(await wire.posts == 1)
        }
    }

    private actor PaneReceiverWire {
        static let token = "generated-kdrive-receiver"
        private let mode: PaneCopyMode
        private let contents: Data
        private let settlement: CopySettlementMode?
        private let afterAccepting: @Sendable () -> Void
        private(set) var posts = 0
        private(set) var bodyReads = 0
        private var moved = false
        private var uploadReply: CheckedContinuation<Void, Never>?
        private var mayDeliverUploadReply = false

        init(_ mode: PaneCopyMode, contents: Data = Wire.body, settlement: CopySettlementMode? = nil,
             afterAccepting: @escaping @Sendable () -> Void = {}) {
            self.mode = mode
            self.contents = contents
            self.settlement = settlement
            self.afterAccepting = afterAccepting
        }

        func moveDestination() { moved = true }

        func waitForReadback() async throws {
            for _ in 0..<100 {
                if bodyReads > 0 { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw KDriveRESTFailure.unexpectedReply
        }

        func waitForUploadReply() async throws {
            for _ in 0..<100 {
                if uploadReply != nil { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw KDriveRESTFailure.unexpectedReply
        }

        func deliverUploadReply() {
            mayDeliverUploadReply = true
            let reply = uploadReply
            uploadReply = nil
            reply?.resume()
        }

        func receive(_ request: URLRequest, limit: Int) async throws -> (Int, Data, [String: String]) {
            guard let url = request.url, url.scheme == "https", url.host == "api.infomaniak.com",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer " + Self.token else {
                throw KDriveRESTFailure.unexpectedReply
            }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let root = #"{"id":1,"drive_id":89,"parent_id":0,"name":"Root","type":"dir","visibility":"is_root","capabilities":{"can_read":true}}"#
            let folderName = moved ? "Renamed Receiving" : "Receiving"
            let folder = #"{"id":40,"drive_id":89,"parent_id":1,"name":"\#(folderName)","type":"dir","status":"ok","visibility":"is_private_space","capabilities":{"can_read":true,"can_create_file":true,"can_upload":true}}"#
            let namesake = mode == .occupied ? Wire.copyName.uppercased() : Wire.copyName
            let output = #"{"id":75,"drive_id":89,"parent_id":40,"name":"\#(namesake)","type":"file","status":"ok","visibility":"is_in_private_space","size":\#(contents.count),"mime_type":"application/zip","etag":"aa0123456789abcd","capabilities":{"can_read":true}}"#
            if request.httpMethod == "POST" {
                let digest = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
                guard url.path == "/3/drive/89/upload", posts == 0, request.httpBody == contents,
                      request.value(forHTTPHeaderField: "If-Match") == nil,
                      let token = query.first(where: { $0.name == "client_token" })?.value, UUID(uuidString: token) != nil,
                      query == [.init(name: "directory_id", value: "40"), .init(name: "file_name", value: Wire.copyName),
                                .init(name: "conflict", value: "error"), .init(name: "client_token", value: token),
                                .init(name: "total_size", value: String(contents.count)),
                                .init(name: "total_chunk_hash", value: "sha256:" + digest)] else {
                    throw KDriveRESTFailure.unexpectedReply
                }
                posts += 1
                if mode == .uncertain { throw KDriveRESTFailure.unavailable }
                if mode == .disconnectedDuringSend { try await Task.sleep(for: .seconds(10)) }
                if settlement != .stopped { afterAccepting() }
                if settlement == .stoppedAtReply, !mayDeliverUploadReply {
                    await withCheckedContinuation { uploadReply = $0 }
                }
                return (200, Data(#"{"result":"success","data":\#(output)}"#.utf8), [:])
            }
            guard request.httpMethod == "GET", request.httpBody == nil else { throw KDriveRESTFailure.unexpectedReply }
            func listing(_ item: String) -> String {
                #"{"result":"success","data":[\#(item)],"cursor":null,"has_more":false,"response_at":1795000000}"#
            }
            let reply: String
            switch url.path {
            case "/2/profile": reply = #"{"result":"success","data":{"id":43}}"#
            case "/2/drive/89":
                reply = #"{"result":"success","data":{"id":89,"name":"Receiving Drive","account_id":44,"in_maintenance":false,"is_locked":false}}"#
            case "/3/drive/89/files/1": reply = #"{"result":"success","data":\#(root)}"#
            case "/3/drive/89/files/40": reply = #"{"result":"success","data":\#(folder)}"#
            case "/3/drive/89/files/1/files": reply = listing(folder)
            case "/3/drive/89/files/40/files": reply = listing(posts > 0 || mode == .occupied ? output : "")
            case "/3/drive/89/files/75" where posts == 1:
                reply = #"{"result":"success","data":\#(output)}"#
            case "/2/drive/89/files/75/download" where posts == 1 && limit == contents.count:
                bodyReads += 1
                if settlement == .stopped, bodyReads == 1 { try await Task.sleep(for: .seconds(10)) }
                let reply = settlement == .changedBytes ? Data(repeating: 0xff, count: contents.count) : contents
                return (200, reply, ["Content-Type": "application/zip"])
            default: throw KDriveRESTFailure.unexpectedReply
            }
            let data = Data(reply.utf8)
            guard data.count <= limit else { throw KDriveRESTFailure.responseLimit }
            return (200, data, [:])
        }
    }

    private struct Fixture {
        let root: URL
        let journal: URL
        let output: URL
        let engine: RecoverableFileOperations
        let session: KDriveRESTSession
        let wire: Wire

        init(_ variant: Variant = .ordinary, duplicating: DuplicateMode? = nil, versionMode: VersionMode? = nil,
             paneCopy: PaneCopyMode? = nil, finalPaneObservation: (@Sendable () async -> Void)? = nil,
             redirectLocation: String? = nil, largerDownload: LargerDownload? = nil) throws {
            root = try LocalStorageTestFixtures.directory()
            journal = root.appendingPathComponent("history", isDirectory: true)
            output = root.appendingPathComponent("Generated Download.zip")
            engine = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            let wire = Wire(variant, duplicating: duplicating, versionMode: versionMode, paneCopy: paneCopy,
                finalPaneObservation: finalPaneObservation, redirectLocation: redirectLocation, largerDownload: largerDownload)
            self.wire = wire
            session = KDriveRESTSession(generatedHTTPReply: { try await wire.receive($0, limit: $1) })
        }

        func privateFolder(allowingCopies: Bool = false) async throws -> KDriveRESTPage {
            let root = try await session.connect(token: Wire.token, driveID: 88, permittingFileCopies: allowingCopies)
            #expect(!root.canOfferFileDownload)
            return try await session.openFolder(40, in: root)
        }

        func prepare(_ page: KDriveRESTPage, staging: Bool = false, progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
            current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
            try await session.prepareFileDownload(id: 51, in: page, to: output, using: engine,
                chosenCloudRoots: [], retaining: true, stagingIn: staging ? root : nil, receivedBytes: progress, confirming: current)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private actor Wire {
        static let token = "generated-kdrive-download"
        static let body = Data([0x50, 0x4b, 0x00, 0xff, 0xcc])
        static let largeBody = Data(repeating: 0x87, count: (5 << 20) + 23)
        static let earlier = Data([0x50, 0x4b, 0xe1, 0x71])
        static let currentText = Data("Generated current text.\n".utf8)
        static let earlierText = Data("Generated earlier text.\n".utf8)
        static let copyName = "Sample Copy.zip"
        static let providerURL = "https://node-01.download.kdrive.infomaniakusercontent.com/generated?receipt=generated-value"
        private let variant: Variant
        private let duplicateMode: DuplicateMode?
        private let versionMode: VersionMode?
        private let paneCopyMode: PaneCopyMode?
        private let finalPaneObservation: (@Sendable () async -> Void)?
        private let redirectLocation: String?
        private let largerDownload: LargerDownload?
        private(set) var accountReads = 0
        private(set) var metadataReads = 0
        private(set) var bodyReads = 0
        private(set) var deliveryReads = 0
        private(set) var otherHostRequests = 0
        private(set) var copyReads = 0
        private(set) var posts = 0
        private(set) var versionReads = 0
        private var versionListings = 0
        private var copiedBody: Data { versionMode == .copy ? Self.earlier : Self.body }
        private var comparesText: Bool { versionMode?.comparesText == true }
        private var body: Data { largerDownload != nil ? Self.largeBody : (comparesText ? Self.currentText : Self.body) }
        private var earlierBody: Data {
            if versionMode == .compareInvalidText { return Data([0xff]) }
            return comparesText ? Self.earlierText : Self.earlier
        }
        private var mime: String { comparesText ? "text/plain" : "application/zip" }

        init(_ variant: Variant, duplicating mode: DuplicateMode?, versionMode: VersionMode?, paneCopy: PaneCopyMode? = nil,
             finalPaneObservation: (@Sendable () async -> Void)? = nil, redirectLocation: String? = nil, largerDownload: LargerDownload? = nil) {
            self.variant = variant
            duplicateMode = mode
            self.versionMode = versionMode
            paneCopyMode = paneCopy
            self.finalPaneObservation = finalPaneObservation
            self.redirectLocation = redirectLocation
            self.largerDownload = largerDownload
        }

        func receive(_ request: URLRequest, limit: Int) async throws -> (Int, Data, [String: String]) {
            if request.url?.absoluteString == Self.providerURL {
                guard variant == .providerHandoff || [.handoff, .secondHandoff].contains(largerDownload),
                      bodyReads == 1, limit == body.count, request.httpMethod == "GET",
                      request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.value(forHTTPHeaderField: "Cookie") == nil, request.httpBody == nil,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity"
                else { throw KDriveRESTFailure.unexpectedReply }
                deliveryReads += 1
                if largerDownload == .secondHandoff { return (302, Data(), ["Location": Self.providerURL]) }
                return (200, body, ["Content-Type": "application/octet-stream"])
            }
            if request.url?.host != "api.infomaniak.com" { otherHostRequests += 1 }
            guard let url = request.url, url.scheme == "https", url.host == "api.infomaniak.com",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer " + Self.token else {
                throw KDriveRESTFailure.unexpectedReply
            }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if request.httpMethod == "POST" {
                let checked = duplicateMode == .verified && metadataReads == 3 && bodyReads == 1
                    || versionMode == .copy && metadataReads == 5 && versionReads == 1 && versionListings == 4
                guard checked, url.path == "/3/drive/88/upload", request.httpBody == copiedBody,
                      query.contains(.init(name: "directory_id", value: "40")), query.contains(.init(name: "file_name", value: Self.copyName)),
                      query.contains(.init(name: "conflict", value: "error"))
                else { throw KDriveRESTFailure.unexpectedReply }
                posts += 1
                return (200, Data(#"{"result":"success","data":\#(copy())}"#.utf8), [:])
            }
            guard request.httpBody == nil, request.httpMethod == "GET" else { throw KDriveRESTFailure.unexpectedReply }
            let root = #"{"id":1,"drive_id":88,"parent_id":0,"name":"Root","type":"dir","status":null,"visibility":"is_root","capabilities":{"can_read":true}}"#
            let parentName = variant == .parentChanged && accountReads > 1 ? "Moved Personal" : "Personal"
            let parent = #"{"id":40,"drive_id":88,"parent_id":1,"name":"\#(parentName)","type":"dir","status":"ok","visibility":"is_private_space","capabilities":{"can_read":true,"can_create_file":true,"can_upload":true}}"#
            let success: String
            switch url.path {
            case "/2/profile":
                guard query.isEmpty else { throw KDriveRESTFailure.unexpectedReply }
                accountReads += 1
                let id = variant == .accountChanged && accountReads > 1 ? 31 : 17
                success = #"{"result":"success","data":{"id":\#(id)}}"#
            case "/2/drive/88":
                success = #"{"result":"success","data":{"id":88,"name":"Generated Drive","account_id":27,"in_maintenance":false,"is_locked":false}}"#
            case "/3/drive/88/files/1":
                success = #"{"result":"success","data":\#(root)}"#
            case "/3/drive/88/files/40":
                success = #"{"result":"success","data":\#(parent)}"#
            case "/3/drive/88/files/1/files":
                success = listing(parent)
            case "/3/drive/88/files/40/files":
                let occupied = duplicateMode == .occupied || versionMode == .copyOccupied
                let occupant = occupied ? "," + copy(name: Self.copyName.uppercased()) : ""
                success = listing(file() + occupant)
            case "/3/drive/88/files/51":
                guard query == [.init(name: "with", value: "capabilities,etag,lock")] else { throw KDriveRESTFailure.unexpectedReply }
                metadataReads += 1
                if paneCopyMode == .movedDestination, metadataReads == 4 { await finalPaneObservation?() }
                success = #"{"result":"success","data":\#(file())}"#
            case "/3/drive/88/files/51/versions":
                guard let versionMode, query == [.init(name: "page", value: "1"), .init(name: "per_page", value: "100"),
                    .init(name: "total", value: "true"), .init(name: "order_by", value: "created_at"), .init(name: "order", value: "desc")]
                else { throw KDriveRESTFailure.unexpectedReply }
                versionListings += 1
                let expires = versionMode == .expiresBeforeRead && versionListings >= 2
                    || versionMode == .expiresAfterRead && versionReads > 0
                    || versionMode == .copyExpired && versionListings >= 4
                    || versionMode == .compareRemovedVersion && bodyReads == 1
                let id = expires ? 5 : versionMode == .duplicateID ? 8 : 7
                success = #"{"result":"success","page":1,"pages":2,"total":3,"items_per_page":2,"data":[{"id":\#(id),"keep_forever":true,"mime_type":"\#(mime)","size":\#(earlierBody.count),"created_at":1700000000},{"id":8,"keep_forever":false,"mime_type":null,"size":1,"created_at":1700000010}]}"#
            case "/2/drive/88/files/51/versions/7/download":
                guard let versionMode, versionListings == 2, query.isEmpty, limit == earlierBody.count,
                      request.value(forHTTPHeaderField: "Accept") == "application/octet-stream",
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity"
                else { throw KDriveRESTFailure.unexpectedReply }
                versionReads += 1
                if versionMode == .redirect { return (302, Data(), ["Location": "https://download.example.test/generated"]) }
                var headers = ["Content-Type": mime]
                if versionMode == .range { headers["Content-Range"] = "bytes 0-3/10" }
                return (200, earlierBody, headers)
            case "/2/drive/88/files/51/download":
                let expectedReads = comparesText ? 5 : paneCopyMode == nil ? 1 : 2
                guard query.isEmpty, metadataReads == expectedReads, limit == body.count,
                      request.value(forHTTPHeaderField: "Accept") == "application/octet-stream",
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity"
                else { throw KDriveRESTFailure.unexpectedReply }
                bodyReads += 1
                switch variant {
                case .redirect:
                    return (302, Data(), ["Location": redirectLocation ?? "https://download.example.test/generated"])
                case .providerHandoff:
                    return (302, Data(), ["Location": Self.providerURL])
                case .responseLink:
                    return (200, Self.body, ["Content-Type": "inode/symlink"])
                case .partialBody:
                    return (200, Data(Self.body.dropLast()), ["Content-Type": "application/octet-stream"])
                case .range:
                    return (200, Self.body, ["Content-Range": "bytes 0-4/12", "Content-Type": "application/octet-stream"])
                default:
                    if largerDownload == .handoff || largerDownload == .secondHandoff {
                        return (302, Data(), ["Location": Self.providerURL])
                    }
                    if largerDownload == .short { return (200, Data(body.dropLast()), ["Content-Type": "application/octet-stream"]) }
                    if largerDownload == .wrongLength {
                        return (200, body, ["Content-Length": String(body.count + 1), "Content-Type": "application/octet-stream"])
                    }
                    return (200, body, ["Content-Type": "application/octet-stream"])
                }
            case "/3/drive/88/files/52":
                guard posts == 1, query == [.init(name: "with", value: "capabilities,etag,lock")] else {
                    throw KDriveRESTFailure.unexpectedReply
                }
                success = #"{"result":"success","data":\#(copy())}"#
            case "/2/drive/88/files/52/download":
                guard posts == 1, query.isEmpty, limit == copiedBody.count else { throw KDriveRESTFailure.unexpectedReply }
                copyReads += 1
                return (200, copiedBody, ["Content-Type": "application/octet-stream"])
            default: throw KDriveRESTFailure.unexpectedReply
            }
            let data = Data(success.utf8)
            guard data.count <= limit else { throw KDriveRESTFailure.responseLimit }
            return (200, data, [:])
        }

        private func file() -> String {
            let changed = variant == .changedRevision && bodyReads > 0 || duplicateMode == .changed && metadataReads >= 3
                || paneCopyMode == .revisedBeforeRead && metadataReads >= 2 || paneCopyMode == .revisedBeforeSend && metadataReads >= 4
                || versionMode == .compareStaleHead && metadataReads >= 3 || versionMode == .compareChangedHead && bodyReads > 0
            let tag = changed ? "fedcba9876543210" : "0123456789abcdef"
            let etag = variant == .missingTag ? "" : #","etag":"\#(tag)""#
            let visibility = variant == .shared && metadataReads > 0 ? "is_shared_space" : "is_in_private_space"
            let mime = variant == .alias ? "application/x-macos" : self.mime
            let permission = duplicateMode == .noPermission ? "" : #", "can_download":\#(variant != .downloadDenied)"#
            let size = versionMode?.copiesVersion == true ? 5 << 20 : versionMode == .compareLargeHead ? (64 << 10) + 1 : body.count
            let name = comparesText ? "Sample.txt" : "Sample.zip"
            let revised = if largerDownload == .changedBeforeRead && metadataReads > 0 || largerDownload == .changedAfterRead && bodyReads > 0 { 2 } else { 1 }
            return #"{"id":51,"drive_id":88,"parent_id":40,"name":"\#(name)","type":"file","status":"ok","visibility":"\#(visibility)","size":\#(size),"revised_at":\#(revised),"mime_type":"\#(mime)","capabilities":{"can_read":true,"can_write":false\#(permission)}\#(etag)}"#
        }

        private func copy(name: String = Wire.copyName) -> String {
            #"{"id":52,"drive_id":88,"parent_id":40,"name":"\#(name)","type":"file","status":"ok","visibility":"is_in_private_space","size":\#(copiedBody.count),"mime_type":"application/zip","capabilities":{"can_read":true,"can_download":true},"etag":"abcdef9876543210"}"#
        }

        private func listing(_ child: String) -> String {
            #"{"result":"success","data":[\#(child)],"cursor":null,"has_more":false,"response_at":1795000000}"#
        }
    }
}
#endif
