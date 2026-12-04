#if DEBUG
import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import FileOperations
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

/// Contract draft for the separate Scaleway project-scoped worker.
@Suite struct ScalewaySingleFileCreationTests {
    private static let project = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    private static let otherProject = UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")!
    private static let prefix = "Team+Selected"
    private static let name = "Copy+.txt"
    private static let sourceBytes = Data("Generated placeholder bytes.".utf8)
    private static let tag = "\"generated-new-object\""
    private static let version = "generated+version/1="
    private static let originalName = "Generated.txt"
    private static let originalText = Data("Original text on Scaleway.\n".utf8)
    private static let originalTag = #""generated-original-tag""#
    private static let currentVersion = "generated+current/2="
    private static let earlierVersion = "generated+earlier/1="
    private static let earlierTag = #""generated-earlier-tag""#
    private static let earlierText = Data("Previous numbered Scaleway text.\n".utf8)

    private static let groupNames = ["Alpha.txt", "Bravo.txt", "Charlie.txt"]

    private static func groupBody(named name: String) -> Data { Data("Generated \(name) body.\n".utf8) }

    enum ReplyMode: CaseIterable, Sendable {
        case created, versionLearnedFromHead, markedPreconditionReply, lateOccupied, lostReply
        case missingVersion, sentinelVersion, changedVersion, wrongMarker, wrongBytes, replacedAfterRead
    }

    @Test(arguments: ReplyMode.allCases)
    func createsOneNewNameAndVerifiesTheMarkedVersion(_ mode: ReplyMode) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Generated.txt")
        try Self.sourceBytes.write(to: file, options: .withoutOverwriting)
        let fileSource = try await S3UploadSource.observe(file, excluding: [], retaining: true)
        let history = S3UploadHistory(stateDirectory: directory)
        let wire = Wire(mode: mode, scopedTo: Self.project)
        let session = Self.session(for: wire)
        let target = try Self.target()
        let key = try Self.key()
        let page = try await session.connectScaleway(to: target, using: key, projectID: Self.project, permittingFileCreation: true)
        #expect(page.canUploadScalewayFile && page.canReviewScalewayUploads && !page.canUpload)
        #expect(page.canCreate(.textFile) && !page.canCreate(.folder) && !page.canUploadLocalFolder)
        await #expect(throws: S3Failure.changed) {
            try await session.openFolderInNewTab(nil, in: page) { true }
        }
        await #expect(throws: S3Failure.uploadUnavailable) {
            try await session.upload(fileSource, named: Self.name, in: page, excluding: [], history: history) { true }
        }
        await #expect(throws: S3Failure.changed) {
            try await session.uploadScalewayFile(fileSource, named: Self.name, in: page, excluding: [], history: history) { false }
        }
        #expect(await wire.puts == 0)
        #expect(try await session.pendingScalewayUploads(in: page, history: history).isEmpty)
        let outcome = try await session.uploadScalewayFile(fileSource, named: Self.name, in: page, excluding: [], history: history) { true }
        let records = try await session.pendingScalewayUploads(in: page, history: history)
        #expect(await wire.puts == 1)
        #expect(await wire.versionChecks >= 2)
        #expect(await wire.projectLists >= 2)
        #expect(try Data(contentsOf: file) == Self.sourceBytes)
        switch mode {
        case .created, .versionLearnedFromHead, .markedPreconditionReply:
            #expect(outcome == .created && records.isEmpty)
            #expect(await wire.bodyVersions == [Self.version])
            #expect(await wire.checkedCurrentAfterReading)
        case .lateOccupied:
            #expect(outcome == .nameInUse && records.isEmpty)
            #expect(await wire.didReadExisting())
            #expect(await wire.bodyVersions.isEmpty)
        default:
            #expect(outcome == .needsReview && records.count == 1)
        }

        if mode == .lostReply {
            let record = try #require(records.first)
            let wrongWire = Wire(mode: .lostReply, scopedTo: Self.otherProject)
            let wrongProject = Self.session(for: wrongWire)
            let wrongPage = try await wrongProject.connectScaleway(to: target, using: key, projectID: Self.otherProject)
            #expect(try await wrongProject.pendingScalewayUploads(in: wrongPage, history: history).isEmpty)
            await #expect(throws: S3Failure.changed) {
                try await wrongProject.checkScalewayUpload(record, in: wrongPage, history: history)
            }
            await #expect(throws: S3Failure.changed) {
                try await wrongProject.clearScalewayUpload(record, in: wrongPage, history: history)
            }
            #expect(await wrongWire.targetReads == 0)
            #expect(await wrongWire.puts == 0)

            await session.disconnect()
            let cold = Self.session(for: wire, allowingSingleFile: false)
            let otherKey = try S3AccessKey(id: "wrong-key", secret: "generated-secret", sessionToken: "")
            let listingCount = await wire.projectLists
            await #expect(throws: S3Failure.reconnectKeyChanged) {
                try await cold.connectScaleway(to: target, using: otherKey, projectID: Self.project,
                    matching: page.reconnectIdentity)
            }
            #expect(await wire.projectLists == listingCount)
            let coldPage = try await cold.connectScaleway(to: target, using: key, projectID: Self.project,
                matching: page.reconnectIdentity)
            #expect(page.reconnectIdentity.permitsReadOnlyScalewayReconnect(to: coldPage.reconnectIdentity))
            #expect(coldPage.canReviewScalewayUploads && !coldPage.canUploadScalewayFile && !coldPage.canUpload)
            await #expect(throws: S3Failure.uploadUnavailable) {
                try await cold.uploadScalewayFile(fileSource, named: Self.name, in: coldPage, excluding: [], history: history) { true }
            }
            let readbacks = try await cold.pendingScalewayUploads(in: coldPage, history: history)
            let reopened = try #require(readbacks.first)
            #expect(readbacks.count == 1 && reopened.id == record.id && reopened.name == Self.name)
            #expect(try await cold.checkScalewayUpload(reopened, in: coldPage, history: history) == .matchingObject)
            #expect(await wire.puts == 1)
            #expect(await wire.bodyVersions == [Self.version])
            let reads = await wire.targetReads
            try await cold.clearScalewayUpload(reopened, in: coldPage, history: history)
            #expect(try await cold.pendingScalewayUploads(in: coldPage, history: history).isEmpty)
            #expect(await wire.targetReads == reads)
            #expect(await wire.puts == 1)
        }
    }

    @Test(arguments: [ReplyMode.created, .lostReply, .lateOccupied])
    func groupedScalewayUploadVerifiesEachNewKeyAndStopsAtTheFirstUnsettledItem(_ mode: ReplyMode) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = S3UploadHistory(stateDirectory: directory)
        let wire = Wire(mode: mode, scopedTo: Self.project)
        let session = Self.session(for: wire)
        let target = try Self.target(), key = try Self.key()
        let page = try await session.connectScaleway(to: target, using: key, projectID: Self.project, permittingFileCreation: true)
        var sources: [S3UploadSource] = []
        for name in Self.groupNames {
            let file = directory.appendingPathComponent(name)
            try Self.groupBody(named: name).write(to: file, options: .withoutOverwriting)
            sources.append(try await S3UploadSource.observe(file, excluding: [], retaining: true))
        }
        let duplicate = [sources[0], sources[0]]
        await #expect(throws: S3Failure.invalidUploadGroup) {
            try await session.uploadLocalFiles(duplicate, in: page, excluding: [], history: history,
                confirming: { true }, reporting: { _, _ in })
        }
        #expect(await wire.groupPuts.isEmpty)
        let report = try await session.uploadLocalFiles(sources, in: page, excluding: [], history: history,
            confirming: { true }, reporting: { _, _ in })
        let receipts = try await session.pendingScalewayUploads(in: page, history: history)
        #expect(report.total == 3)
        for name in Self.groupNames {
            #expect(try Data(contentsOf: directory.appendingPathComponent(name)) == Self.groupBody(named: name))
        }
        if mode == .created {
            #expect(report.verified == 3 && report.stop == nil && receipts.isEmpty)
            #expect(await wire.groupPuts == Self.groupNames)
            #expect(await wire.groupReads == Self.groupNames)
            let (versionChecks, projectLists) = await (wire.versionChecks, wire.projectLists)
            #expect(versionChecks == 4 && projectLists == 4)
            return
        }
        let second = Self.groupNames[1]
        #expect(report.verified == 1)
        #expect(await wire.groupPuts == Array(Self.groupNames.prefix(2)))
        #expect(await wire.groupReads == [Self.groupNames[0]])
        if mode == .lateOccupied {
            guard case .refused(let name, _) = report.stop else { throw S3Failure.unexpectedReply }
            #expect(name == second && receipts.isEmpty)
            return
        }
        guard case .unconfirmed(let name) = report.stop else { throw S3Failure.unexpectedReply }
        #expect(name == second)
        let pending = try #require(receipts.count == 1 ? receipts.first : nil)
        #expect(pending.name == second)
        await session.disconnect()
        let cold = Self.session(for: wire)
        let reviewPage = try await cold.connectScaleway(to: target, using: key, projectID: Self.project)
        #expect(!reviewPage.canUploadScalewayFile)
        #expect(try await cold.checkScalewayUpload(pending, in: reviewPage, history: history) == .matchingObject)
        #expect(await wire.groupPuts == Array(Self.groupNames.prefix(2)))
        #expect(await wire.groupReads == Array(Self.groupNames.prefix(2)))
    }

    @Test(arguments: [0, 8 << 20])
    func createsAnEmptyFileOrUploadsAboveTheOldSingleFileLimit(_ size: Int) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = Data(repeating: 0x5e, count: size)
        let wire = Wire(mode: .created, scopedTo: Self.project, publicationBytes: bytes)
        let session = Self.session(for: wire)
        let target = try Self.target(), key = try Self.key()
        let page = try await session.connectScaleway(to: target, using: key, projectID: Self.project, permittingFileCreation: true)
        let history = S3UploadHistory(stateDirectory: directory)
        await #expect(throws: S3Failure.uploadUnavailable) {
            try await session.createEmptyItem(.folder, named: Self.name, in: page, history: history) { true }
        }
        let outcome: S3UploadOutcome
        if bytes.isEmpty {
            await #expect(throws: S3Failure.changed) {
                try await session.createEmptyItem(.textFile, named: Self.name, in: page, history: history) { false }
            }
            outcome = try await session.createEmptyItem(.textFile, named: Self.name, in: page, history: history) { true }
        } else {
            let file = directory.appendingPathComponent("Generated.bin")
            try bytes.write(to: file, options: .withoutOverwriting)
            let source = try await S3UploadSource.observe(file, excluding: [], retaining: true)
            outcome = try await session.uploadScalewayFile(source, named: Self.name, in: page, excluding: [], history: history) { true }
        }
        #expect(outcome == .created)
        let (puts, versions) = await (wire.puts, wire.bodyVersions)
        #expect(puts == 1 && versions == [Self.version])
        #expect(await wire.checkedCurrentAfterReading)
        #expect(try await session.pendingScalewayUploads(in: page, history: history).isEmpty)
    }

    @Test func wrongServiceAndSuspendedVersioningHoldNewFileCreation() async throws {
        let target = try Self.target(), key = try Self.key()
        let wire = Wire(mode: .created, scopedTo: Self.project, enabled: false)
        let disabled = Self.session(for: wire, allowingSingleFile: false)
        await #expect(throws: S3Failure.uploadUnavailable) {
            try await disabled.connectScaleway(to: target, using: key, projectID: Self.project, permittingFileCreation: true)
        }
        let supported = Self.session(for: wire)
        let generic = try S3BucketTarget(endpoint: "https://s3.fr-par.scw.cloud", bucket: "generated-bucket",
            prefix: Self.prefix, region: "fr-par", service: .compatible)
        await #expect(throws: S3Failure.uploadUnavailable) {
            try await supported.connectScaleway(to: generic, using: key, projectID: Self.project, permittingFileCreation: true)
        }
        #expect(await wire.versionChecks == 0)
        await #expect(throws: S3Failure.uploadUnavailable) {
            try await supported.connectScaleway(to: target, using: key, projectID: Self.project, permittingFileCreation: true)
        }
        #expect(await wire.versionChecks == 1)
        #expect(await wire.puts == 0)

        let unlisted = Wire(mode: .created, scopedTo: Self.project, listsSelectedBucket: false)
        let wrongScope = Self.session(for: unlisted)
        await #expect(throws: S3Failure.uploadUnavailable) {
            try await wrongScope.connectScaleway(to: target, using: key, projectID: Self.project, permittingFileCreation: true)
        }
        #expect(await unlisted.projectLists == 1)
        #expect(await unlisted.versionChecks == 0)
        #expect(await unlisted.puts == 0)
    }

    @Test func factoryDefaultsAndSavedScalewayConnectionStayUnscopedAndReadOnly() async throws {
        let target = try Self.target(), key = try Self.key()
        let plain = Wire(mode: .created, scopedTo: nil)
        let session = S3BucketSession(generatedRequest: { try await plain.send($0, maximum: $1) })
        let page = try await session.connect(to: target, using: key)
        #expect(!page.canReviewScalewayUploads && !page.canUploadScalewayFile && !page.canUpload)
        let vault = S3SavedConnection(backend: GeneratedLoginKeychain(), provider: .scaleway)
        let shortcut = try await session.rememberReadOnlyConnection(page, in: vault, nickname: "Generated")
        await session.disconnect()
        let reopened = try await Self.session(for: plain).connectSaved(shortcut, from: vault)
        #expect(!reopened.canReviewScalewayUploads && !reopened.canUploadScalewayFile && !reopened.canUpload)
        #expect(await plain.projectLists == 0)
        #expect(await plain.versionChecks == 0)
        #expect(await plain.puts == 0)
    }

    @Test(arguments: [false, true])
    func rememberedProjectsRequireFreshScopedAccessAndRetainOnlyExplicitCreateConsent(_ allowsCreation: Bool) async throws {
        let target = try Self.target(), key = try Self.key()
        let primary = Wire(mode: .created, scopedTo: Self.project)
        let session = Self.session(for: primary)
        let page = try await session.connectScaleway(to: target, using: key, projectID: Self.project,
            permittingFileCreation: allowsCreation)
        let vault = S3SavedConnection(backend: GeneratedLoginKeychain(), provider: .scaleway)
        if allowsCreation {
            await #expect(throws: S3Failure.changed) {
                try await session.rememberReadOnlyConnection(page, in: vault, nickname: "Incorrect Read-Only Label")
            }
        }
        let shortcut = try await session.rememberConnection(page, in: vault, nickname: "Generated Scoped Project")
        let another = try await session.rememberConnection(page, in: vault, nickname: "Another Shortcut")
        #expect(shortcut.id != another.id && shortcut.nickname == "Generated Scoped Project")
        #expect(Set(try await vault.savedShortcuts().map(\.id)) == Set([shortcut.id, another.id]))
        await session.disconnect()

        let fresh = Wire(mode: .created, scopedTo: Self.project)
        let reopened = try await Self.session(for: fresh).connectSaved(shortcut, from: vault, allowingScalewayProject: true)
        #expect(reopened.reconnectIdentity.scalewayProjectID == Self.project && reopened.canReviewScalewayUploads)
        #expect(reopened.canCreate(.textFile) == allowsCreation && !reopened.canUpload && !reopened.canCreate(.folder))
        #expect(await fresh.projectLists == 1)
        #expect(await fresh.versionChecks == (allowsCreation ? 1 : 0))
        #expect(await fresh.puts == 0)

        let notAdmitted = Wire(mode: .created, scopedTo: Self.project)
        await #expect(throws: S3Failure.uploadUnavailable) {
            try await Self.session(for: notAdmitted).connectSaved(shortcut, from: vault)
        }
        if allowsCreation {
            let readOnlyApp = S3BucketSession(allowingServerChanges: false, generatedRequest: {
                try await notAdmitted.send($0, maximum: $1)
            })
            await #expect(throws: S3Failure.uploadUnavailable) {
                try await readOnlyApp.connectSaved(shortcut, from: vault, allowingScalewayProject: true)
            }
            let suspended = Wire(mode: .created, scopedTo: Self.project, enabled: false)
            await #expect(throws: S3Failure.uploadUnavailable) {
                try await Self.session(for: suspended).connectSaved(shortcut, from: vault, allowingScalewayProject: true)
            }
            #expect(await suspended.projectLists == 1)
            #expect(await suspended.versionChecks == 1)
        }
        #expect(await notAdmitted.projectLists == 0)
        let removed = Wire(mode: .created, scopedTo: Self.project, listsSelectedBucket: false)
        await #expect(throws: S3Failure.uploadUnavailable) {
            try await Self.session(for: removed).connectSaved(shortcut, from: vault, allowingScalewayProject: true)
        }
        #expect(await removed.projectLists == 1)
        #expect(await removed.versionChecks == 0)

        try await vault.forget(matching: shortcut)
        await #expect(throws: S3Failure.savedConnectionMissing) {
            try await Self.session(for: notAdmitted).connectSaved(shortcut, from: vault, allowingScalewayProject: true)
        }
        #expect(try await vault.savedShortcuts().map(\.id) == [another.id])
    }

    enum ScopeLoss: CaseIterable, Sendable { case bucketMembership, versioning }

    @Test(arguments: ScopeLoss.allCases)
    func losingProjectMembershipOrVersioningAfterReviewMakesNoPut(_ loss: ScopeLoss) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Generated.txt")
        try Self.sourceBytes.write(to: file, options: .withoutOverwriting)
        let source = try await S3UploadSource.observe(file, excluding: [], retaining: true)
        let history = S3UploadHistory(stateDirectory: directory)
        let wire = Wire(mode: .created, scopedTo: Self.project, losingScope: loss)
        let session = Self.session(for: wire)
        let page = try await session.connectScaleway(to: Self.target(), using: Self.key(),
            projectID: Self.project, permittingFileCreation: true)
        #expect(page.canUploadScalewayFile)
        await #expect(throws: S3Failure.uploadUnavailable) {
            try await session.uploadScalewayFile(source, named: Self.name, in: page, excluding: [], history: history) { true }
        }
        #expect(await wire.projectLists == 2)
        #expect(await wire.versionChecks == (loss == .versioning ? 2 : 1))
        #expect(await wire.puts == 0)
        #expect(try await session.pendingScalewayUploads(in: page, history: history).isEmpty)
        #expect(try Data(contentsOf: file) == Self.sourceBytes)
    }

    @Test func replacingTheReservedReceiptBeforeSubmissionMakesNoPut() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Generated.txt")
        try Self.sourceBytes.write(to: file, options: .withoutOverwriting)
        let source = try await S3UploadSource.observe(file, excluding: [], retaining: true)
        let history = S3UploadHistory(stateDirectory: directory)
        let wire = Wire(mode: .created, scopedTo: Self.project, beforeFinalVersionReply: {
            let custody = directory.appendingPathComponent("s3-upload-activity", isDirectory: true)
            let children = try FileManager.default.contentsOfDirectory(at: custody, includingPropertiesForKeys: nil)
            let entries = children.filter { $0.lastPathComponent.hasPrefix("upload-") && $0.pathExtension == "json" }
            let receipt = try #require(entries.count == 1 ? entries.first : nil)
            let bytes = try Data(contentsOf: receipt)
            try FileManager.default.moveItem(at: receipt, to: directory.appendingPathComponent("HeldReceipt.json"))
            try bytes.write(to: receipt, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: receipt.path)
        })
        let session = Self.session(for: wire)
        let page = try await session.connectScaleway(to: Self.target(), using: Self.key(), projectID: Self.project,
            permittingFileCreation: true)
        let result = try await session.uploadScalewayFile(source, named: Self.name, in: page, excluding: [], history: history) { true }
        #expect(result == .stoppedWithLocalRecord)
        #expect(await wire.versionChecks == 2)
        #expect(await wire.puts == 0)
        #expect(try await session.pendingScalewayUploads(in: page, history: history).map(\.name) == [Self.name])
    }

    enum DraftPublication: CaseIterable, Sendable { case created, changedOriginal, lostReply }

    enum HistoryCopy: CaseIterable, Sendable { case created, changedImmediatelyBeforePut, lostReply }

    @Test(arguments: HistoryCopy.allCases)
    func readsAndCopiesOnlyTheSelectedNumberedEarlierVersion(_ scenario: HistoryCopy) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = S3UploadHistory(stateDirectory: directory)
        let wire = Wire(mode: scenario == .lostReply ? .lostReply : .created, scopedTo: Self.project,
                        versionHistory: scenario, publicationBytes: Self.earlierText)
        let session = Self.session(for: wire)
        let page = try await session.connectScaleway(to: Self.target(), using: Self.key(), projectID: Self.project,
            permittingFileCreation: true)
        let item = try #require(page.items.first)
        let versions = try await session.versionHistory(for: item, in: page)
        let previous = try #require(versions.entries.first { $0.canReadText })
        #expect(versions.canCompareCurrentText && !versions.isIncomplete && versions.entries.count == 3)
        #expect(versions.entries.filter(\.canDownload).map(\.id) == [previous.id] && previous.canCopyToNewObject)
        #expect(!versions.canOfferEarlierTextPromotion(previous.id))
        let comparison = try await session.compareTextVersion(previous.id, from: versions, in: page)
        #expect(comparison.left.encoded == Self.earlierText && comparison.right.encoded == Self.originalText)
        #expect(await wire.historyReads == [Self.currentVersion, Self.earlierVersion])
        await #expect(throws: S3Failure.invalidUploadName) {
            try await session.copyEarlierVersion(previous.id, from: versions, named: Self.originalName, in: page, history: history) { true }
        }

        if scenario == .changedImmediatelyBeforePut {
            await #expect(throws: S3Failure.changed) {
                try await session.copyEarlierVersion(previous.id, from: versions, named: Self.name, in: page, history: history) { true }
            }
            #expect(await wire.puts == 0)
            #expect(try await session.pendingScalewayUploads(in: page, history: history).isEmpty)
            return
        }
        let outcome = try await session.copyEarlierVersion(previous.id, from: versions, named: Self.name, in: page, history: history) { true }
        #expect(outcome == (scenario == .lostReply ? .needsReview : .created))
        #expect(await wire.puts == 1)
        #expect(await wire.historyReads == [Self.currentVersion, Self.earlierVersion, Self.earlierVersion])
        if scenario == .lostReply {
            let copy = try #require(try await session.pendingScalewayUploads(in: page, history: history).first)
            #expect(try await session.checkScalewayUpload(copy, in: page, history: history) == .matchingObject)
            #expect(await wire.puts == 1)
        }
        let current = try await session.readEditorDraft(item, in: page)
        #expect(current.contents.encoded == Self.originalText)
    }

    @Test func genericScalewayConnectionDoesNotListEarlierVersions() async throws {
        let wire = Wire(mode: .created, scopedTo: nil, versionHistory: .created)
        let session = Self.session(for: wire)
        let page = try await session.connect(to: Self.target(), using: Self.key())
        let item = try #require(page.items.first)
        #expect(!page.canBrowseScalewayVersions)
        await #expect(throws: S3Failure.versionHistoryUnavailable) { try await session.versionHistory(for: item, in: page) }
        #expect(await wire.historyReads.isEmpty)
        #expect(await wire.projectLists == 0)
    }

    @Test(arguments: HistoryCopy.allCases)
    func duplicatesOneCurrentNumberedFileWithoutReplacingAnyKey(_ scenario: HistoryCopy) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = S3UploadHistory(stateDirectory: directory)
        let wire = Wire(mode: scenario == .lostReply ? .lostReply : .created, scopedTo: Self.project,
            versionHistory: scenario, publicationBytes: Self.originalText)
        let session = Self.session(for: wire)
        let page = try await session.connectScaleway(to: Self.target(), using: Self.key(), projectID: Self.project,
            permittingFileCreation: true)
        let source = try #require(page.items.first)
        #expect(page.canDuplicate(source))
        await #expect(throws: S3Failure.invalidUploadName) {
            try await session.duplicate(source, named: source.name, in: page, history: history) { true }
        }
        await #expect(throws: S3Failure.changed) {
            try await session.duplicate(source, named: Self.name, in: page, history: history) { false }
        }
        #expect(await wire.puts == 0)
        #expect(await wire.historyReads.isEmpty)
        if scenario == .changedImmediatelyBeforePut {
            await #expect(throws: S3Failure.changed) {
                try await session.duplicate(source, named: Self.name, in: page, history: history) { true }
            }
            #expect(await wire.puts == 0)
            #expect(await wire.historyReads == [Self.currentVersion])
            #expect(try await session.pendingScalewayUploads(in: page, history: history).isEmpty)
            return
        }
        let copy = try await session.duplicate(source, named: Self.name, in: page, history: history) { true }
        #expect(await wire.puts == 1)
        #expect(await wire.historyReads == [Self.currentVersion])
        if scenario == .lostReply {
            #expect(copy == .needsReview)
            let receipt = try #require(try await session.pendingScalewayUploads(in: page, history: history).first)
            #expect(try await session.checkScalewayUpload(receipt, in: page, history: history) == .matchingObject)
            #expect(await wire.puts == 1)
        } else {
            #expect(copy == .created)
            #expect(try await session.pendingScalewayUploads(in: page, history: history).isEmpty)
        }
        #expect(await wire.bodyVersions == [Self.version])
    }

    @Test(arguments: DraftPublication.allCases)
    func scalewayDraftPublishesOnlyAnUnusedName(_ scenario: DraftPublication) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = S3UploadHistory(stateDirectory: directory)
        let wire = Wire(mode: scenario == .lostReply ? .lostReply : .created, scopedTo: Self.project, draft: scenario)
        let session = Self.session(for: wire)
        let page = try await session.connectScaleway(to: Self.target(), using: Self.key(), projectID: Self.project,
            permittingFileCreation: true)
        let selected = try #require(page.items.first)
        let original = try await session.readEditorDraft(selected, in: page)
        let contents = try TextDocumentValue.original(Self.sourceBytes)
        #expect(original.contents.encoded == Self.originalText && original.name == Self.originalName)
        await #expect(throws: S3Failure.invalidUploadName) {
            try await session.publishTextCopy(contents, named: original.name, of: original, in: page, history: history) { true }
        }
        if scenario == .changedOriginal {
            await #expect(throws: S3Failure.changed) {
                try await session.publishTextCopy(contents, named: Self.name, of: original, in: page, history: history) { true }
            }
            #expect(await wire.puts == 0)
            #expect(try await session.pendingScalewayUploads(in: page, history: history).isEmpty)
            return
        }
        let outcome = try await session.publishTextCopy(contents, named: Self.name, of: original, in: page, history: history) { true }
        #expect(await wire.puts == 1)
        if scenario == .lostReply {
            #expect(outcome == .needsReview)
            let record = try #require(try await session.pendingScalewayUploads(in: page, history: history).first)
            #expect(record.name == Self.name)
            #expect(try await session.checkScalewayUpload(record, in: page, history: history) == .matchingObject)
            #expect(await wire.puts == 1)
        } else {
            #expect(outcome == .created)
            #expect(try await session.pendingScalewayUploads(in: page, history: history).isEmpty)
        }
        #expect(try await session.readDraftOriginal(original, in: page).encoded == Self.originalText)
    }

    private static func session(for wire: Wire, allowingSingleFile: Bool = true) -> S3BucketSession {
        S3BucketSession(allowingServerChanges: true, allowingScalewaySingleFileCreation: allowingSingleFile,
            generatedRequest: { try await wire.send($0, maximum: $1) })
    }
    private static func target() throws -> S3BucketTarget {
        try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: prefix, region: "fr-par", service: .scaleway)
    }
    private static func key() throws -> S3AccessKey {
        try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
    }

    private actor Wire {
        let mode: ReplyMode
        let project: UUID?
        let enabled: Bool
        let listsSelectedBucket: Bool
        let losingScope: ScopeLoss?
        let beforeFinalVersionReply: (@Sendable () throws -> Void)?
        let draft: DraftPublication?
        let versionHistory: HistoryCopy?
        let publicationBytes: Data
        private var publication: String?
        private var groupMarkers: [String: String] = [:]
        private(set) var groupPuts: [String] = []
        private(set) var groupReads: [String] = []
        private var occupant = false
        private(set) var puts = 0
        private(set) var versionChecks = 0
        private(set) var projectLists = 0
        private(set) var targetReads = 0
        private(set) var bodyVersions: [String] = []
        private(set) var historyReads: [String] = []
        private(set) var checkedCurrentAfterReading = false

        init(mode: ReplyMode, scopedTo project: UUID?, enabled: Bool = true, listsSelectedBucket: Bool = true,
             losingScope: ScopeLoss? = nil, beforeFinalVersionReply: (@Sendable () throws -> Void)? = nil,
             draft: DraftPublication? = nil, versionHistory: HistoryCopy? = nil,
             publicationBytes: Data = ScalewaySingleFileCreationTests.sourceBytes) {
            self.mode = mode
            self.project = project
            self.enabled = enabled
            self.listsSelectedBucket = listsSelectedBucket
            self.losingScope = losingScope
            self.beforeFinalVersionReply = beforeFinalVersionReply
            self.draft = draft
            self.versionHistory = versionHistory
            self.publicationBytes = publicationBytes
        }

        func didReadExisting() -> Bool { occupant && targetReads > 0 }

        private func groupedObject(_ name: String, request: URLRequest, query: [URLQueryItem], maximum: Int)
            throws -> (Int, Data, [String: String]) {
            let bytes = ScalewaySingleFileCreationTests.groupBody(named: name)
            let tag = ScalewaySingleFileCreationTests.tag, version = ScalewaySingleFileCreationTests.version
            let markerField = "x-amz-meta-traverse-publication"
            let second = name == ScalewaySingleFileCreationTests.groupNames[1]
            if request.httpMethod == "PUT" {
                try #require(!groupPuts.contains(name) && query.isEmpty && maximum == 0 && request.httpBody == bytes
                    && request.value(forHTTPHeaderField: "If-None-Match") == "*"
                    && request.value(forHTTPHeaderField: "If-Match") == nil)
                #expect(projectLists >= groupPuts.count + 2 && versionChecks >= groupPuts.count + 2)
                let marker = try #require(request.value(forHTTPHeaderField: markerField))
                try #require(UUID(uuidString: marker) != nil)
                groupPuts.append(name)
                if second && mode == .lateOccupied { return (412, Data(), [:]) }
                groupMarkers[name] = marker
                if second && mode == .lostReply { throw S3Failure.unavailable }
                return (200, Data(), ["ETag": tag, "x-amz-version-id": version])
            }
            if second && mode == .lateOccupied {
                try #require(request.httpMethod == "HEAD" && query.isEmpty && maximum == 0)
                return (200, Data(), ["ETag": tag, "Content-Length": String(bytes.count), "x-amz-version-id": version])
            }
            let marker = try #require(groupMarkers[name])
            let headers = ["ETag": tag, "Content-Length": String(bytes.count), "x-amz-version-id": version, markerField: marker]
            if request.httpMethod == "HEAD", query.isEmpty, maximum == 0 { return (200, Data(), headers) }
            try #require(request.httpMethod == "GET" && query == [.init(name: "versionId", value: version)]
                && request.value(forHTTPHeaderField: "If-Match") == tag && maximum == bytes.count)
            groupReads.append(name)
            return (200, bytes, headers)
        }

        func send(_ request: URLRequest, maximum: Int) throws -> (Int, Data, [String: String]) {
            let path = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let method = try #require(request.httpMethod)
            let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
            try #require(path.host == "s3.fr-par.scw.cloud" && path.scheme == "https")
            let credential = "generated-key" + (project.map { "@\($0.uuidString.lowercased())" } ?? "")
            try #require(auth.contains("Credential=\(credential)/"))
            #expect(auth.contains("/fr-par/s3/aws4_request") && request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == nil)
            let query = path.queryItems ?? []
            if path.percentEncodedPath == "/" {
                try #require(method == "GET" && request.httpBody == nil && query.isEmpty)
                projectLists += 1
                let hasBucket = listsSelectedBucket && !(losingScope == .bucketMembership && projectLists > 1)
                let name = hasBucket ? "generated-bucket" : "different-bucket"
                let listing = """
                <ListAllMyBucketsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                <Owner><ID>generated-owner</ID></Owner><Buckets>
                <Bucket><Name>\(name)</Name><CreationDate>2026-11-01T00:00:00Z</CreationDate></Bucket>
                </Buckets></ListAllMyBucketsResult>
                """
                return (200, Data(listing.utf8), [:])
            }
            if path.percentEncodedPath == "/generated-bucket" {
                try #require(method == "GET" && request.httpBody == nil)
                if query.contains(.init(name: "versions", value: "")) {
                    guard versionHistory != nil && project == ScalewaySingleFileCreationTests.project else { throw S3Failure.changed }
                    return try historyListing(query)
                }
                if query.contains(where: { $0.name == "versioning" }) {
                    versionChecks += 1
                    if versionChecks == 2 { try beforeFinalVersionReply?() }
                    let isEnabled = enabled && !(losingScope == .versioning && versionChecks > 1)
                    let status = isEnabled ? "Enabled" : "Suspended"
                    let xml = "<VersioningConfiguration xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Status>\(status)</Status></VersioningConfiguration>"
                    return (200, Data(xml.utf8), [:])
                }
                #expect(query.contains(.init(name: "prefix", value: ScalewaySingleFileCreationTests.prefix + "/")))
                let original = draft == nil && versionHistory == nil ? "" : """
                    <Contents><Key>Team%2BSelected%2F\(ScalewaySingleFileCreationTests.originalName)</Key>
                    <Size>\(ScalewaySingleFileCreationTests.originalText.count)</Size><ETag>\(ScalewaySingleFileCreationTests.originalTag)</ETag>
                    <StorageClass>STANDARD</StorageClass></Contents>
                    """
                let listing = """
                <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-bucket</Name>
                <Prefix>Team%2BSelected%2F</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType>
                <IsTruncated>false</IsTruncated>\(original)</ListBucketResult>
                """
                return (200, Data(listing.utf8), [:])
            }

            if versionHistory != nil && path.percentEncodedPath == "/generated-bucket/Team%2BSelected/" + ScalewaySingleFileCreationTests.originalName {
                return try historicalObject(request, method: method, query: query, maximum: maximum)
            }
            if draft != nil && path.percentEncodedPath == "/generated-bucket/Team%2BSelected/" + ScalewaySingleFileCreationTests.originalName {
                let bytes = ScalewaySingleFileCreationTests.originalText
                let tag = ScalewaySingleFileCreationTests.originalTag
                try #require(["HEAD", "GET"].contains(method) && query.isEmpty && request.httpBody == nil
                    && request.value(forHTTPHeaderField: "If-Match") == tag && maximum == (method == "HEAD" ? 0 : bytes.count))
                let version = draft == .changedOriginal && versionChecks >= 2 ? "new-original-version" : "generated-original-version"
                return (200, method == "HEAD" ? Data() : bytes,
                    ["ETag": tag, "Content-Length": String(bytes.count), "x-amz-version-id": version])
            }
            if let name = ScalewaySingleFileCreationTests.groupNames.first(where: {
                path.percentEncodedPath == "/generated-bucket/Team%2BSelected/" + $0
            }) {
                return try groupedObject(name, request: request, query: query, maximum: maximum)
            }
            try #require(path.percentEncodedPath == "/generated-bucket/Team%2BSelected/Copy%2B.txt")
            let bytes = publicationBytes
            let tag = ScalewaySingleFileCreationTests.tag, version = ScalewaySingleFileCreationTests.version
            let markerField = "x-amz-meta-traverse-publication"
            if method == "PUT" {
                puts += 1
                try #require(puts == 1 && projectLists >= 2 && versionChecks >= 2 && query.isEmpty && request.httpBody == bytes)
                try #require(request.value(forHTTPHeaderField: "If-None-Match") == "*" && request.value(forHTTPHeaderField: "If-Match") == nil)
                #expect(request.value(forHTTPHeaderField: "Content-Type") == (bytes.isEmpty ? "text/plain; charset=utf-8" : "application/octet-stream"))
                #expect(auth.contains("if-none-match") && auth.contains(markerField))
                #expect(request.value(forHTTPHeaderField: "x-amz-copy-source") == nil)
                #expect(request.value(forHTTPHeaderField: "x-amz-content-sha256") ==
                    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
                let marker = try #require(request.value(forHTTPHeaderField: markerField))
                try #require(UUID(uuidString: marker) != nil)
                if mode == .lateOccupied { occupant = true; return (412, Data(), [:]) }
                publication = marker
                if mode == .lostReply { throw S3Failure.unavailable }
                if mode == .markedPreconditionReply { return (412, Data(), [:]) }
                let versionOnPut = mode != .versionLearnedFromHead && mode != .missingVersion
                let returnedVersion = mode == .sentinelVersion ? "default" : version
                return (200, Data(), versionOnPut ? ["ETag": tag, "x-amz-version-id": returnedVersion] : ["ETag": tag])
            }

            targetReads += 1
            if occupant {
                try #require(method == "HEAD" && maximum == 0)
                return (200, Data(), ["ETag": "\"generated-existing-object\"", "x-amz-version-id": "existing-version",
                    "Content-Length": "19"])
            }
            if publication == nil {
                try #require(method == "HEAD" && maximum == 0 && query.isEmpty)
                return (404, Data(), [:])
            }
            let marker = try #require(publication)
            if method == "HEAD" {
                try #require(maximum == 0 && query.isEmpty)
                if !bodyVersions.isEmpty { checkedCurrentAfterReading = true }
            } else {
                try #require(method == "GET" && maximum == bytes.count && query == [.init(name: "versionId", value: version)])
                #expect(path.percentEncodedQuery == "versionId=generated%2Bversion%2F1%3D")
                #expect(request.value(forHTTPHeaderField: "If-Match") == tag)
                bodyVersions.append(version)
            }
            var headers = ["ETag": tag, "Content-Length": String(bytes.count), markerField: marker,
                "x-amz-version-id": version]
            switch mode {
            case .missingVersion: headers.removeValue(forKey: "x-amz-version-id")
            case .changedVersion: headers["x-amz-version-id"] = "other-version"
            case .replacedAfterRead where method == "HEAD" && !bodyVersions.isEmpty:
                headers["x-amz-version-id"] = "replacement-version"
            case .wrongMarker: headers[markerField] = "other-publication"
            default: break
            }
            let body = method == "HEAD" ? Data() : mode == .wrongBytes ? Data(repeating: 0x42, count: bytes.count) : bytes
            return (200, body, headers)
        }

        private func historyListing(_ query: [URLQueryItem]) throws -> (Int, Data, [String: String]) {
            let key = ScalewaySingleFileCreationTests.prefix + "/" + ScalewaySingleFileCreationTests.originalName
            guard query.contains(.init(name: "prefix", value: key)), query.contains(.init(name: "encoding-type", value: "url"))
            else { throw S3Failure.changed }
            let encoded = S3SignatureV4.encode(key)
            func row(_ id: String, tag: String, size: Int, latest: Bool, storage: String = "STANDARD") -> String {
                """
                <Version><Key>\(encoded)</Key><VersionId>\(id)</VersionId><IsLatest>\(latest)</IsLatest>
                <LastModified>2026-12-01T01:00:00Z</LastModified><ETag>\(tag)</ETag><Size>\(size)</Size>
                <StorageClass>\(storage)</StorageClass></Version>
                """
            }
            let current = row(ScalewaySingleFileCreationTests.currentVersion, tag: ScalewaySingleFileCreationTests.originalTag,
                size: ScalewaySingleFileCreationTests.originalText.count, latest: true)
            let earlier = row(ScalewaySingleFileCreationTests.earlierVersion, tag: ScalewaySingleFileCreationTests.earlierTag,
                size: ScalewaySingleFileCreationTests.earlierText.count, latest: false)
            let excluded = row("default", tag: ScalewaySingleFileCreationTests.earlierTag, size: 5, latest: false)
                + row("archived", tag: ScalewaySingleFileCreationTests.earlierTag, size: 5, latest: false, storage: "GLACIER")
            let body = """
            <ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-bucket</Name>
            <Prefix>\(encoded)</Prefix><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>\(current)\(earlier)\(excluded)
            </ListVersionsResult>
            """
            return (200, Data(body.utf8), [:])
        }

        private func historicalObject(_ request: URLRequest, method: String, query: [URLQueryItem], maximum: Int) throws
            -> (Int, Data, [String: String]) {
            let earlier = query == [.init(name: "versionId", value: ScalewaySingleFileCreationTests.earlierVersion)]
            let current = query == [.init(name: "versionId", value: ScalewaySingleFileCreationTests.currentVersion)]
            guard (earlier || current || query.isEmpty), ["HEAD", "GET"].contains(method), request.httpBody == nil
            else { throw S3Failure.changed }
            let value = earlier ? ScalewaySingleFileCreationTests.earlierText : ScalewaySingleFileCreationTests.originalText
            let tag = earlier ? ScalewaySingleFileCreationTests.earlierTag : ScalewaySingleFileCreationTests.originalTag
            let changed = versionHistory == .changedImmediatelyBeforePut && versionChecks >= 2
            let id = earlier ? ScalewaySingleFileCreationTests.earlierVersion
                : changed ? "modified-current" : ScalewaySingleFileCreationTests.currentVersion
            guard request.value(forHTTPHeaderField: "If-Match") == tag, maximum == (method == "HEAD" ? 0 : value.count)
            else { throw S3Failure.changed }
            if method == "GET", earlier || current { historyReads.append(id) }
            return (200, method == "HEAD" ? Data() : value,
                ["ETag": tag, "Content-Length": String(value.count), "x-amz-version-id": id])
        }
    }
}
#endif
