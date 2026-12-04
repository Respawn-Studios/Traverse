import CoreGraphics
@_spi(ArchiveProduction) @_spi(ApplicationOwnership) @testable import ArchiveStorage
import Darwin
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @testable import FileOperations
import Foundation
import os
import Testing
@_spi(ApplicationOwnership) @testable import LocalStorage

@Suite struct LocalCloudAvailabilityTests {
    @Test func checkedCloudBrowsingRejectsReplacementAfterOpeningDirectory() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let chosen = root.appendingPathComponent("Cloud Drive", isDirectory: true)
        let folder = chosen.appendingPathComponent("Documents", isDirectory: true)
        let moved = chosen.appendingPathComponent("Previous Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("Generated original".utf8).write(to: folder.appendingPathComponent("Original.txt"), options: .withoutOverwriting)
        let service = LocalFileSystem(batchSize: 1)
        let checkedRoot = try await service.observeChosenCloudFolder(chosen)
        let listing = try await service.boundedEntries(in: chosen, within: chosen)
        let row = try #require(listing.entries.first { $0.url == folder })
        let selected = try await service.observeChosenCloudNeighbor(folder, from: checkedRoot, matching: row)
        func listed(_ events: AsyncThrowingStream<ListingEvent, Error>) async throws -> [String] {
            var names: [String] = []
            for try await event in events { if case .batch(let entries) = event { names += entries.map(\.name) } }
            return names
        }
        #expect(try await listed(service.entries(in: selected)) == ["Original.txt"])
        let swap = OSAllocatedUnfairLock(initialState: (started: false, succeeded: false))
        let interrupted = service.entries(in: folder, cloudFolder: selected, readNext: { directory in
            let first = swap.withLock { state in
                let first = !state.started
                state.started = true
                return first
            }
            if first {
                do {
                    try FileManager.default.moveItem(at: folder, to: moved)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                    try Data("Generated replacement".utf8).write(to: folder.appendingPathComponent("Replacement.txt"), options: .withoutOverwriting)
                    swap.withLock { $0.succeeded = true }
                } catch { return nil }
            }
            return readdir(directory)
        })
        var events = 0
        do {
            for try await _ in interrupted { events += 1 }
            Issue.record("The checked listing finished after its chosen folder changed")
        } catch {
            #expect(events == 0)
        }
        #expect(swap.withLock { $0.succeeded })
        #expect(try await listed(service.entries(in: folder)) == ["Replacement.txt"])
        #expect(FileManager.default.fileExists(atPath: moved.appendingPathComponent("Original.txt").path))
    }

    @Test func currentOlderAndUnavailableStatesStayDistinct() {
        typealias Item = LocalCloudAvailability.ICloudItem
        #expect(Item(status: .current).summary(onlineOnly: false).download == .current)
        #expect(Item(status: .current).summary(onlineOnly: true).download == .onlineOnly)
        #expect(Item(status: .downloaded).summary(onlineOnly: false).download == .olderCopy)
        let notRequested = Item(status: .notDownloaded, downloadRequested: false, isDownloading: false, hasConflicts: false)
        #expect(notRequested.summary(onlineOnly: false).download == .onlineOnly)
        #expect(InlineOnlineFile.downloadAdmission(for: notRequested) == .requestable(.download))
        #expect(Item(status: nil).summary(onlineOnly: false).download == .unknown)
        #expect(Item(status: nil).summary(onlineOnly: false).upload == nil)
        #expect(InlineOnlineFile.downloadAdmission(for: Item(status: nil)) == .observe)
        let older = Item(status: .downloaded, downloadRequested: false, isDownloading: false, hasConflicts: false)
        let olderAdmission = InlineOnlineFile.downloadAdmission(for: older)
        #expect(olderAdmission.matchingFileFlags(0) == .requestable(.latestVersion))
        #expect(older.summary(onlineOnly: true).download == .onlineOnly)
        #expect(olderAdmission.matchingFileFlags(UInt32(SF_DATALESS)) == .requestable(.download))
        for unavailable in [Item(status: .notDownloaded, isDownloading: false, hasConflicts: false),
                            Item(status: .notDownloaded, downloadRequested: false, hasConflicts: false),
                            Item(status: .notDownloaded, downloadRequested: false, isDownloading: false)] {
            #expect(unavailable.summary(onlineOnly: true).download == .onlineOnly)
            #expect(InlineOnlineFile.downloadAdmission(for: unavailable) == .observe)
        }
        for blocked in [Item(status: .downloaded, downloadRequested: true, isDownloading: false, hasConflicts: false),
                        Item(status: .downloaded, downloadRequested: false, isDownloading: true, hasConflicts: false),
                        Item(status: .downloaded, downloadRequested: false, isDownloading: false, hasConflicts: true)] {
            #expect(InlineOnlineFile.downloadAdmission(for: blocked) == .observe)
        }
        #expect(Item(isUploaded: false).summary(onlineOnly: false).upload == nil)
        #expect(Item(isUploading: false).summary(onlineOnly: false).upload == nil)
        let requested = Item(status: .notDownloaded, downloadRequested: true, isUploaded: false, isUploading: false)
        #expect(requested.summary(onlineOnly: true).download == .requested)
        #expect(InlineOnlineFile.downloadAdmission(for: requested) == .observe)
        #expect(requested.summary(onlineOnly: true).upload == .waiting)
        let active = Item(status: .notDownloaded, downloadRequested: true, isDownloading: true, isUploading: true)
        #expect(active.summary(onlineOnly: true).download == .downloading)
        #expect(InlineOnlineFile.downloadAdmission(for: active) == .observe)
        #expect(active.summary(onlineOnly: true).upload == .uploading)
        let errors = Item(status: .current, isDownloading: true, downloadFailed: true,
                          isUploaded: true, isUploading: true, uploadFailed: true, hasConflicts: true)
        let state = errors.summary(onlineOnly: false)
        #expect(state.download == .failed && state.upload == .failed && state.hasConflicts)
    }

    @Test func iCloudDownloadRemovalRequiresExplicitCompleteSyncFacts() {
        typealias Item = LocalCloudAvailability.ICloudItem
        let current = Item(status: .current, downloadRequested: false, isDownloading: false,
            isUploaded: true, isUploading: false, hasConflicts: false, isExcludedFromSync: false)
        #expect(ICloudDownloadRemoval.isEligible(current, isSyncPaused: false))
        if #available(macOS 26, *) {
            #expect(!ICloudDownloadRemoval.isEligible(current, isSyncPaused: true))
            #expect(!ICloudDownloadRemoval.isEligible(current, isSyncPaused: nil))
        }
        let refusals: [(WritableKeyPath<Item, Bool?>, Bool?)] = [
            (\.downloadRequested, true), (\.isDownloading, nil), (\.isUploaded, false), (\.isUploading, true),
            (\.isUploading, nil), (\.hasConflicts, true), (\.hasConflicts, nil), (\.isExcludedFromSync, true),
            (\.isExcludedFromSync, nil)
        ]
        for (key, value) in refusals {
            var unknown = current
            unknown[keyPath: key] = value
            #expect(!ICloudDownloadRemoval.isEligible(unknown, isSyncPaused: false))
        }
    }

    @Test func iCloudDownloadRemovalRechecksBeforeItsOnlySystemRequest() throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Cloud Draft.txt")
        let bytes = Data("Generated bytes".utf8)
        try bytes.write(to: file, options: .withoutOverwriting)
        let native = LocalCloudAvailability.ICloudItem(status: .current, downloadRequested: false, isDownloading: false,
            isUploaded: true, isUploading: false, hasConflicts: false, isExcludedFromSync: false)
        func observe() throws -> ICloudDownloadRemoval {
            var facts = stat()
            #expect(lstat(file.path, &facts) == 0)
            let report = try LocalCloudAvailability.inspect(at: file, matching: facts,
                readItem: { _ in .iCloud(native) }, includeDownloadRemoval: true, readSyncState: { _ in .init(isPaused: false) })
            return try #require(report?.downloadRemoval)
        }

        var submissions = 0
        let selection = try observe()
        let evict: (URL) throws -> Void = { url in
            #expect(url == file)
            #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            submissions += 1
        }
        #expect(try selection.request(check: {}, readStatus: { _ in false }, evict: evict) == .noLongerEligible)
        var checkedState = false
        #expect(throws: CancellationError.self) {
            try selection.request(check: { if checkedState { throw CancellationError() } }, readStatus: { _ in
                checkedState = true
                return true
            }, evict: evict)
        }
        #expect(submissions == 0)
        #expect(try selection.request(check: {}, readStatus: { _ in true }, evict: evict) == .requested)
        #expect(try selection.request(check: {}, readStatus: { _ in true }, evict: evict) == .noLongerEligible)
        #expect(submissions == 1)

        let ambiguous = try observe()
        #expect(try ambiguous.request(check: {}, readStatus: { _ in true }, evict: { url in
            try evict(url)
            throw LocalStorageError.unavailable
        }) == .unconfirmed)
        #expect(try ambiguous.request(check: {}, readStatus: { _ in true }, evict: evict) == .noLongerEligible)
        #expect(submissions == 2)

        let stale = try observe()
        let old = root.appendingPathComponent("Original.txt")
        let replacement = try stale.request(check: {}, readStatus: { _ in
            try FileManager.default.moveItem(at: file, to: old)
            try bytes.write(to: file, options: .withoutOverwriting)
            return true
        }, evict: evict)
        #expect(replacement == .noLongerEligible && submissions == 2)
        #expect(try Data(contentsOf: file) == bytes && Data(contentsOf: old) == bytes)
    }

    @Test func publishedCopyStatusRequiresTheCreatedObject() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let folder = root.appendingPathComponent("Generated Cloud", isDirectory: true)
        let privateRoot = root.appendingPathComponent("Private State", isDirectory: true)
        try FileManager().createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager().createDirectory(at: privateRoot, withIntermediateDirectories: false,
                                          attributes: [.posixPermissions: 0o700])
        let engine = RecoverableFileOperations(journalDirectory: privateRoot.appendingPathComponent("operation-recovery", isDirectory: true),
                                               protecting: [privateRoot])
        let admission: ICloudTextCopyFolder.NativeAdmission = { $0.path == folder.path }
        let selected = try await engine.observeICloudTextCopyFolder(folder, admitting: admission)
        let body = Data("Generated iCloud text\n".utf8)
        let plan = try await engine.prepareICloudTextCopy(TextDocumentValue.original(body), in: selected,
                                                         name: "Copy.txt", admitting: admission)
        guard case .createdLocally(let publication, false) = try await engine.publishICloudTextCopy(plan, admitting: admission) else {
            Issue.record("The generated local copy was not published and retired")
            return
        }
        let copy = publication.destination
        let uploaded = LocalCloudAvailability.ICloudItem(status: .current, isUploaded: true).summary(onlineOnly: false)
        let status = try LocalCloudAvailability.observePublishedCopy(publication, check: {}) { url, _, _ in
            #expect(url == copy)
            #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            return uploaded
        }
        #expect(status?.upload == .uploaded)
        #expect(try await engine.pendingICloudTextCopies().isEmpty)
        #expect(try Data(contentsOf: copy) == body)

        let original = root.appendingPathComponent("Original.txt")
        #expect(throws: LocalStorageError.self) {
            try LocalCloudAvailability.observePublishedCopy(publication, check: {}) { _, _, _ in
                try FileManager().moveItem(at: copy, to: original)
                try body.write(to: copy, options: .withoutOverwriting)
                return uploaded
            }
        }
        var metadataCalled = false
        #expect(throws: LocalStorageError.self) {
            try LocalCloudAvailability.observePublishedCopy(publication, check: {}) { _, _, _ in
                metadataCalled = true
                return uploaded
            }
        }
        #expect(!metadataCalled)
        #expect(try Data(contentsOf: original) == body && Data(contentsOf: copy) == body)
        #expect(try await engine.pendingICloudTextCopies().isEmpty)
    }

    @Test func revalidatesTheSelectedItemAroundMetadataWithoutHydrating() throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let provider = root.appendingPathComponent("CloudStorage", isDirectory: true)
        try FileManager().createDirectory(at: provider, withIntermediateDirectories: false)
        let source = provider.appendingPathComponent("Generated.txt")
        let body = Data("fixture".utf8)
        try body.write(to: source, options: .withoutOverwriting)
        var observed = stat()
        try #require(lstat(source.path, &observed) == 0)
        let local = try #require(LocalCloudAvailability.observe(at: source, matching: observed))
        #expect(!local.isICloud && local.download == .localData && local.upload == nil && local.isSyncPaused == nil)

        let value = try LocalCloudAvailability.observe(at: source, matching: observed) { url in
            #expect(url == source)
            #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            return .init(status: .current, isUploaded: true)
        }
        #expect(value?.isICloud == true && value?.download == .current && value?.upload == .uploaded)

        let ready = LocalCloudAvailability.ICloudItem(status: .notDownloaded, downloadRequested: false,
                                                     isDownloading: false, hasConflicts: false)
        let paused = try LocalCloudAvailability.inspect(at: source, matching: observed, readItem: { _ in .iCloud(ready) },
                                                        readSyncState: { url in
            #expect(url == source)
            #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            return .init(isPaused: true, support: .pauseAndFailOnConflict)
        })
        #expect(paused?.availability.isSyncPaused == true && paused?.availability.download == .onlineOnly)
        #expect(paused?.availability.syncSupport == .pauseAndFailOnConflict && paused?.downloadSelection == nil)
        let selection = try #require(LocalCloudAvailability.inspect(at: source, matching: observed, readItem: { _ in .iCloud(ready) },
            readSyncState: { _ in .init(isPaused: false) })?.downloadSelection)
        let observedOnly = try LocalCloudAvailability.inspect(at: source, matching: observed, readItem: { _ in
            .iCloud(.init(status: .notDownloaded, downloadRequested: false, isDownloading: false, hasConflicts: false))
        }, includeDownloadSelection: false)
        #expect(observedOnly?.availability.download == .onlineOnly && observedOnly?.downloadSelection == nil)
        let older = try #require(LocalCloudAvailability.inspect(at: source, matching: observed, readItem: { _ in
            .iCloud(.init(status: .downloaded, downloadRequested: false, isDownloading: false, hasConflicts: false))
        })?.downloadSelection)
        #expect(older.downloadAction == .latestVersion && older.refersToSameICloudFile(as: selection))
        var requests: [URL] = []
        #expect(try selection.request(check: {}, availability: { _ in .requestable(.download) }, start: { requests.append($0) }))
        #expect(try !selection.request(check: {}, availability: { _ in InlineOnlineFile.downloadAdmission(for: ready, isSyncPaused: true) },
                                       start: { requests.append($0) }))
        #expect(requests == [source])
        #expect(try LocalCloudAvailability.inspect(at: source, matching: observed, readItem: {
            _ in .iCloud(.init(status: .downloaded, downloadRequested: false, isDownloading: false, hasConflicts: true))
        })?.downloadSelection == nil)
        let unknownPause = try LocalCloudAvailability.inspect(at: source, matching: observed,
            readItem: { _ in .iCloud(.init(status: .current, isUploaded: true)) },
            readSyncState: { _ in throw CocoaError(.fileReadUnknown) })?.availability
        #expect(unknownPause?.isSyncPaused == nil && unknownPause?.download == .current && unknownPause?.upload == .uploaded)

        var folder = stat()
        try #require(lstat(provider.path, &folder) == 0)
        var pauseReads = 0
        let readPause: (URL) -> LocalCloudAvailability.ICloudSyncState? = { _ in
            pauseReads += 1
            return .init(isPaused: true)
        }
        let providerOnly = try LocalCloudAvailability.inspect(at: source, matching: observed,
            readItem: { _ in nil }, readSyncState: readPause)
        let folderResult = try LocalCloudAvailability.inspect(at: provider, matching: folder, readItem: {
            _ in .iCloud(.init(status: .notDownloaded, downloadRequested: false, isDownloading: false, hasConflicts: false))
        }, readSyncState: readPause)
        #expect(providerOnly?.availability.isSyncPaused == nil && folderResult?.availability.isSyncPaused == nil)
        #expect(folderResult?.downloadSelection == nil && pauseReads == 0)

        let original = provider.appendingPathComponent("Original.txt")
        let stale = try LocalCloudAvailability.inspect(at: source, matching: observed,
            readItem: { _ in .iCloud(.init(status: .current)) }, readSyncState: { _ in
            try FileManager().moveItem(at: source, to: original)
            try body.write(to: source, options: .withoutOverwriting)
            return .init(isPaused: true)
        })
        #expect(stale == nil)
        #expect(throws: LocalStorageError.self) {
            try selection.request(check: {}, availability: { _ in .requestable(.download) }, start: { requests.append($0) })
        }
        #expect(requests == [source])
        var replacementObservation = stat()
        try #require(lstat(source.path, &replacementObservation) == 0)
        let replacement = try #require(LocalCloudAvailability.inspect(at: source, matching: replacementObservation, readItem: { _ in
            .iCloud(.init(status: .downloaded, downloadRequested: false, isDownloading: false, hasConflicts: false))
        })?.downloadSelection)
        #expect(!older.refersToSameICloudFile(as: replacement))
        var probes = 0
        #expect(try LocalCloudAvailability.observe(at: source, matching: observed) { _ in
            probes += 1
            return .init(status: .current)
        } == nil)
        #expect(probes == 0)

        let link = provider.appendingPathComponent("Link")
        try FileManager().createSymbolicLink(at: link, withDestinationURL: source)
        var linkStat = stat()
        try #require(lstat(link.path, &linkStat) == 0)
        #expect(try LocalCloudAvailability.observe(at: link, matching: linkStat) { _ in
            probes += 1
            return .init(status: .current)
        } == nil)
        #expect(probes == 0)
        #expect(try Data(contentsOf: original) == body && Data(contentsOf: source) == body)
    }

    @Test func iCloudConflictReviewBindsTheSelectedFileAndSkipsUnknownState() throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let source = root.appendingPathComponent("Generated conflict.txt")
        let original = Data("Generated bytes stay in place.\n".utf8)
        try original.write(to: source, options: .withoutOverwriting)
        let folder = try DirectoryAnchor(root, resolve: false)
        var observed = stat()
        try #require(fstatat(folder.fd, source.lastPathComponent, &observed, AT_SYMLINK_NOFOLLOW) == 0)
        let item = LocalCloudAvailability.NativeItem.iCloud(.init(status: .downloaded, hasConflicts: true))
        let selection = try #require(LocalCloudAvailability.inspect(at: source, matching: observed,
            readItem: { _ in item }, in: folder, includeVersionSelection: true)?.versionSelection)
        let statusOnly = try LocalCloudAvailability.inspect(at: source, matching: observed,
            readItem: { _ in item }, in: folder, includeDownloadSelection: false)
        #expect(statusOnly?.versionSelection == nil)
        #expect(throws: LocalStorageError.self) {
            try selection.report(using: NSFileCoordinator(), check: {})
        }

        var reads = 0
        let version = ICloudVersionReport.Version(modifiedAt: Date(timeIntervalSince1970: 10), hasLocalContents: true)
        let expected = ICloudVersionReport.reported(current: nil, earlier: [], conflicts: [version], hasConflicts: true, isPartial: false)
        let conflict = ICloudVersionSelection.NativeState(hasConflicts: true, isCurrent: false)
        let clear = ICloudVersionSelection.NativeState(hasConflicts: false, isCurrent: false)
        let result = try selection.observeCoordinated(at: source, in: folder, check: {}, nativeState: { _ in conflict }) { url, earlier, conflicts in
            #expect(url == source && !earlier && conflicts)
            #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            reads += 1
            return expected
        }
        #expect(result == expected && reads == 1)
        #expect(try selection.observeCoordinated(at: source, in: folder, check: {}, nativeState: { _ in clear }) { _, _, _ in
            Issue.record("No conflict must not request version metadata")
            return expected
        } == .noConflictReported)
        #expect(throws: LocalStorageError.self) {
            try selection.observeCoordinated(at: source, in: folder, check: {}, nativeState: { _ in nil }) { _, _, _ in
                Issue.record("Unknown iCloud state must refuse before reading versions")
                return expected
            }
        }
        #expect(throws: LocalStorageError.self) {
            try selection.observeCoordinated(at: root.appendingPathComponent("Redirected.txt"),
                in: folder, check: {}, nativeState: { _ in conflict }) { _, _, _ in
                Issue.record("A redirected coordination result must refuse")
                return expected
            }
        }
        #expect(throws: LocalStorageError.self) {
            try selection.observeCoordinated(at: source, in: folder, check: {}, nativeState: { _ in conflict }) { _, _, _ in
                try FileManager().moveItem(at: source, to: root.appendingPathComponent("Retained.txt"))
                try original.write(to: source, options: .withoutOverwriting)
                return expected
            }
        }
        #expect(try Data(contentsOf: source) == original)
    }

    @Test func iCloudVersionHistoryRequiresTheSameCurrentResidentFile() throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let file = root.appendingPathComponent("Generated history.txt")
        try Data("Generated text".utf8).write(to: file, options: .withoutOverwriting)
        var facts = stat()
        let parent = try DirectoryAnchor(root, resolve: false)
        try #require(fstatat(parent.fd, file.lastPathComponent, &facts, AT_SYMLINK_NOFOLLOW) == 0)
        func selection(_ status: URLUbiquitousItemDownloadingStatus, hasConflicts: Bool?) throws -> ICloudVersionSelection? {
            try LocalCloudAvailability.inspect(at: file, matching: facts,
                readItem: { _ in .iCloud(.init(status: status, hasConflicts: hasConflicts)) },
                in: parent, includeVersionSelection: true)?.versionSelection
        }
        #expect(try selection(.downloaded, hasConflicts: false) == nil)
        #expect(try selection(.current, hasConflicts: nil) == nil)
        let selected = try #require(try selection(.current, hasConflicts: false))
        let current = ICloudVersionSelection.NativeState(hasConflicts: false, isCurrent: true)
        let earlier = ICloudVersionReport.Version(modifiedAt: Date(timeIntervalSince1970: 10), hasLocalContents: true)
        let report = ICloudVersionReport.reported(current: nil, earlier: [earlier], conflicts: [], hasConflicts: false, isPartial: false)
        let observed = try selected.observeCoordinated(at: file, in: parent, check: {}, nativeState: { _ in current }) { url, history, conflicts in
            #expect(url == file && history && !conflicts)
            #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            return report
        }
        #expect(observed == report)
        let stale = ICloudVersionSelection.NativeState(hasConflicts: false, isCurrent: false)
        #expect(throws: LocalStorageError.self) {
            try selected.observeCoordinated(at: file, in: parent, check: {}, nativeState: { _ in stale }) { _, _, _ in
                Issue.record("An older copy must not enumerate earlier versions")
                return report
            }
        }
        var status = current
        #expect(throws: LocalStorageError.self) {
            try selected.observeCoordinated(at: file, in: parent, check: {}, nativeState: { _ in status }) { _, _, _ in
                status = stale
                return report
            }
        }
    }

    @Test func iCloudOnlineHistoryChecksCurrentConflictFreeIdentityAndBoundsTheReport() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let file = root.appendingPathComponent("Generated online history.txt")
        try Data("Generated current text".utf8).write(to: file, options: .withoutOverwriting)
        let parent = try DirectoryAnchor(root, resolve: false)
        var facts = stat()
        try #require(fstatat(parent.fd, file.lastPathComponent, &facts, AT_SYMLINK_NOFOLLOW) == 0)
        let selection = try #require(LocalCloudAvailability.inspect(at: file, matching: facts,
            readItem: { _ in .iCloud(.init(status: .current, hasConflicts: false)) },
            in: parent, includeVersionSelection: true)?.versionSelection)
        #expect(selection.canCheckOnlineHistory)
        let current = ICloudVersionSelection.NativeState(hasConflicts: false, isCurrent: true)
        let changed = ICloudVersionSelection.NativeState(hasConflicts: true, isCurrent: true)
        let conflicted = ICloudVersionSelection.NativeState(hasConflicts: true, isCurrent: false)
        for state in [changed, conflicted] {
            #expect(throws: LocalStorageError.self) {
                try selection.observeOnlineHistory(at: file, in: parent, check: {}, nativeState: { _ in state }) { _ in
                    Issue.record("An out-of-date or conflicted file must refuse the online query")
                }
            }
        }
        var inspected: [Int] = []
        let result = try selection.observeOnlineHistory(at: file, in: parent, check: {}, nativeState: { _ in current }) { url in
            #expect(url == file)
            #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            return ICloudOnlineVersionReport(versions: Array(0..<20)) { item in
                inspected.append(item)
                return .init(modifiedAt: Date(timeIntervalSince1970: Double(item)), hasLocalContents: false)
            }
        }
        #expect(result.isPartial && inspected == Array(0..<16))
        #expect(result.earlier.compactMap { $0.modifiedAt?.timeIntervalSince1970 } == (0..<16).reversed().map(Double.init))
        var state = current
        #expect(throws: LocalStorageError.self) {
            try selection.observeOnlineHistory(at: file, in: parent, check: {}, nativeState: { _ in state }) { _ in state = changed }
        }
        try FileManager().moveItem(at: file, to: root.appendingPathComponent("Retained.txt"))
        try Data("Generated current text".utf8).write(to: file, options: .withoutOverwriting)
        #expect(throws: LocalStorageError.self) {
            try selection.observeOnlineHistory(at: file, in: parent, check: {}, nativeState: { _ in current }) { _ in
                Issue.record("A replaced inode must refuse before the online query")
            }
        }
        let retired = ICloudOnlineVersionInquiry()
        retired.retire()
        await #expect(throws: LocalStorageError.self) { _ = try await retired.result() }
    }

    @Test func iCloudVersionReportsABoundedNameWhenMacOSSuppliesOne() {
        let name = PersonNameComponents(givenName: "Sample", familyName: "Author")
        let observed = ICloudVersionReport.Version(modifiedAt: nil, hasLocalContents: false, originator: name)
        #expect(observed.originatorName?.contains("Sample") == true && observed.originatorName?.contains("Author") == true)
        for invalid in [PersonNameComponents(givenName: "Generated\nNew line"),
                        PersonNameComponents(familyName: "Generated\u{202e}override"),
                        PersonNameComponents(givenName: String(repeating: "a", count: 129)), PersonNameComponents()] {
            #expect(ICloudVersionReport.Version(modifiedAt: nil, hasLocalContents: true, originator: invalid).originatorName == nil)
        }
    }

    @Test func iCloudSharingReportsOnlyPositiveNativeMetadataForTheSameItem() throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let file = root.appendingPathComponent("Generated Shared Item.txt")
        try Data("Unchanged".utf8).write(to: file, options: .withoutOverwriting)
        let parent = try DirectoryAnchor(root, resolve: false)
        var facts = stat()
        try #require(fstatat(parent.fd, file.lastPathComponent, &facts, AT_SYMLINK_NOFOLLOW) == 0)
        let reported = try #require(LocalCloudAvailability.Sharing(isShared: true, role: .participant, access: .readOnly))
        #expect(reported.role == .participant && reported.access == .readOnly)
        let owner = LocalCloudAvailability.Sharing(isShared: true, role: .owner, access: .readWrite)
        #expect(owner?.role == .owner && owner?.access == .readWrite)
        #expect(LocalCloudAvailability.Sharing(isShared: false, role: .owner, access: .readWrite) == nil)
        #expect(LocalCloudAvailability.Sharing(isShared: nil, role: .owner, access: .readWrite) == nil)
        let item = LocalCloudAvailability.NativeItem.iCloud(.init(status: .current, hasConflicts: false))
        let result = try LocalCloudAvailability.inspect(at: file, matching: facts, readItem: { _ in item },
            in: parent, readSharing: { $0 == file ? reported : nil })
        #expect(result?.availability.sharing == reported)
        #expect(result?.availability.download == .current)
        let excluded = try LocalCloudAvailability.inspect(at: file, matching: facts, readItem: { _ in .excluded },
            in: parent, readSharing: { _ in
                Issue.record("A non-iCloud result must not request iCloud sharing")
                return reported
            })
        #expect(excluded?.availability.sharing == nil)
        let replaced = try LocalCloudAvailability.inspect(at: file, matching: facts, readItem: { _ in item },
            in: parent, readSharing: { _ in
                #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
                try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("Retained.txt"))
                try Data("Unchanged".utf8).write(to: file, options: .withoutOverwriting)
                return reported
            })
        #expect(replaced == nil)
    }

    @Test func chosenFolderAvailabilityRequiresTheListedFileAndTheSameParent() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let chosen = root.appendingPathComponent("Custom Sync", isDirectory: true)
        let retained = root.appendingPathComponent("Retained Folder", isDirectory: true)
        let file = chosen.appendingPathComponent("Notes.txt")
        let data = Data("local file in a chosen folder\n".utf8)
        let fs = LocalFileSystem()
        let manager = FileManager()
        try manager.createDirectory(at: chosen, withIntermediateDirectories: false)
        try data.write(to: file, options: .withoutOverwriting)
        let folder = try await fs.observeChosenCloudFolder(chosen)
        var observed = stat()
        try #require(lstat(file.path, &observed) == 0)
        var row = FileEntry(url: file, name: file.lastPathComponent, kind: .file, byteCount: Int64(data.count))
        await #expect(throws: LocalStorageError.self) {
            _ = try await fs.chosenCloudFileAvailability(row, in: folder)
        }
        await #expect(throws: LocalStorageError.self) {
            _ = try await fs.prepareChosenCloudTextPreview(row, asSourceText: false, in: folder)
        }
        row.recordListedFileIdentity(observed)
        #expect(try await fs.chosenCloudFileAvailability(row, in: folder) == nil)
        guard case .sourceText(let text, editingSelection: nil, copySelection: nil) =
                try await fs.prepareChosenCloudTextPreview(row, asSourceText: false, in: folder) else {
            Issue.record("A chosen-folder resident text preview needs exact bytes and no edit or copy selection")
            return
        }
        #expect(text.encoded == data)

        try manager.moveItem(at: chosen, to: retained)
        try manager.createDirectory(at: chosen, withIntermediateDirectories: false)
        try manager.moveItem(at: retained.appendingPathComponent(file.lastPathComponent), to: file)
        await #expect(throws: LocalStorageError.self) {
            _ = try await fs.chosenCloudFileAvailability(row, in: folder)
        }
        await #expect(throws: LocalStorageError.self) {
            _ = try await fs.prepareChosenCloudTextPreview(row, asSourceText: false, in: folder)
        }
        let freshFolder = try await fs.observeChosenCloudFolder(chosen)
        #expect(try await fs.chosenCloudFileAvailability(row, in: freshFolder) == nil)

        try manager.moveItem(at: file, to: retained.appendingPathComponent(file.lastPathComponent))
        try data.write(to: file, options: .withoutOverwriting)
        await #expect(throws: LocalStorageError.self) {
            _ = try await fs.chosenCloudFileAvailability(row, in: freshFolder)
        }
        await #expect(throws: LocalStorageError.self) {
            _ = try await fs.prepareChosenCloudTextPreview(row, asSourceText: false, in: freshFolder)
        }
    }

    @Test func chosenFolderPreviewKeepsNontextAndUnusableFilesAtMetadata() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let fs = LocalFileSystem()
        let folder = try await fs.observeChosenCloudFolder(root)
        for (name, data, online) in [
            ("Generated.pdf", Data("resident supported elsewhere".utf8), false),
            ("Generated.txt", Data(repeating: 65, count: (64 << 10) + 1), false),
            ("Online.txt", Data("simulated online row".utf8), true),
            ("Invalid.txt", Data([0xFF]), false)
        ] {
            let url = root.appendingPathComponent(name)
            try data.write(to: url, options: .withoutOverwriting)
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            var row = FileEntry(url: url, name: name, kind: .file, byteCount: Int64(data.count), isDataless: online)
            row.recordListedFileIdentity(info)
            guard case .metadataOnly = try await fs.prepareChosenCloudTextPreview(row, asSourceText: false, in: folder) else {
                Issue.record("An ineligible choice returned a renderer or a cloud action")
                return
            }
        }
    }

    @Test func syncedDriveRasterPreviewPinsTheListedBytesAndDoesNotReopenAnItem() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAADCAIAAAA7ljmRAAAAD0lEQVR4nGNgcGhAIJwcAKmnCQGuf4SDAAAAAElFTkSuQmCC"))
        let gif = try #require(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAQGAAAALAAAAAABAAEAAAICRAEAIfkEBAYAAAAsAAAAAAEAAQAAAgJMAQA7"))
        let path = root.appendingPathComponent("Available.png")
        let mismatch = root.appendingPathComponent("Different Format.jpg")
        let document = root.appendingPathComponent("Available.pdf")
        let frames = root.appendingPathComponent("Available.gif")
        try png.write(to: path, options: .withoutOverwriting)
        try png.write(to: mismatch, options: .withoutOverwriting)
        try gif.write(to: frames, options: .withoutOverwriting)
        try writePreviewPDF(to: document)
        let fs = LocalFileSystem()
        let folder = try await fs.observeChosenCloudFolder(root)
        let entries = try await fs.boundedEntries(in: root, within: root).entries
        let listed = try #require(entries.first { $0.url == path })
        let mislabeled = try #require(entries.first { $0.url == mismatch })
        guard case .syncedDriveRaster(let image) = try await fs.prepareSyncedDriveRasterPreview(listed, in: folder) else {
            Issue.record("A pinned available PNG did not render in memory"); return
        }
        #expect(image.raster.width == 4 && image.raster.height == 3 && image.pdf == nil)
        let listedGIF = try #require(entries.first { $0.url == frames })
        guard case .syncedDriveRaster(let firstFrame) = try await fs.prepareSyncedDriveRasterPreview(listedGIF, in: folder) else {
            Issue.record("A pinned available GIF did not render its first image"); return
        }
        #expect(firstFrame.raster.width == 1 && firstFrame.raster.height == 1 && firstFrame.raster.showsFirstFrame)
        #expect(firstFrame.pdf == nil && !LocalFileSystem.supportsSyncedMediaCopy(listedGIF))
        let listedPDF = try #require(entries.first { $0.url == document })
        guard case .syncedDriveRaster(let preview) = try await fs.prepareSyncedDriveRasterPreview(listedPDF, in: folder),
              let pages = preview.pdf else {
            Issue.record("A pinned available PDF did not retain its checked pages"); return
        }
        #expect(pages.pageCount == 2)
        try FileManager.default.moveItem(at: document, to: root.appendingPathComponent("Held.pdf"))
        try png.write(to: document, options: .withoutOverwriting)
        #expect(try await pages.renderPage(2).pdfPageCount == 2)
        await #expect(throws: ArchiveImagePreviewFailure.self) { try await pages.renderPage(3) }
        guard case .metadataOnly = try await fs.prepareSyncedDriveRasterPreview(mislabeled, in: folder) else {
            Issue.record("An image with a disagreeing type was allowed to render"); return
        }
        var facts = stat()
        try #require(lstat(path.path, &facts) == 0)
        var offline = FileEntry(url: path, name: listed.name, kind: .file, byteCount: listed.byteCount, isDataless: true)
        offline.recordListedFileIdentity(facts)
        guard case .metadataOnly = try await fs.prepareSyncedDriveRasterPreview(offline, in: folder) else {
            Issue.record("An unavailable listing entered a preview or download route"); return
        }
        try FileManager.default.moveItem(at: path, to: root.appendingPathComponent("Held.png"))
        try png.write(to: path, options: .withoutOverwriting)
        await #expect(throws: LocalStorageError.self) {
            try await fs.prepareSyncedDriveRasterPreview(listed, in: folder)
        }
    }

    @Test func chosenFolderCopyCarriesItsRootAndOnlyAuthorsOutsideIt() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: fixture) }
        let chosen = fixture.appendingPathComponent("Generated Sync Folder", isDirectory: true)
        let child = chosen.appendingPathComponent("Child", isDirectory: true)
        let parked = fixture.appendingPathComponent("Parked", isDirectory: true)
        let file = child.appendingPathComponent("Notes.txt")
        let bytes = Data("Generated local draft 🧭\r\n".utf8)
        let manager = FileManager()
        try manager.createDirectory(at: child, withIntermediateDirectories: true)
        try bytes.write(to: file, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let fs = LocalFileSystem()
        let root = try await fs.observeChosenCloudFolder(chosen)
        let listed = try await listedEntry(child, in: fs)
        let location = try await fs.observeChosenCloudNeighbor(child, from: root, matching: listed)
        var facts = stat()
        try #require(lstat(file.path, &facts) == 0)
        var row = FileEntry(url: file, name: file.lastPathComponent, kind: .file, byteCount: Int64(bytes.count))
        row.recordListedFileIdentity(facts)

        guard case .sourceText(let document, editingSelection: nil, copySelection: let selection?) =
                try await fs.prepareChosenCloudTextPreview(row, asSourceText: false, in: location, offersLocalCopy: true) else {
            Issue.record("A checked resident file must supply only a copy selection")
            return
        }
        #expect(document.encoded == bytes && selection.url == file)
        #expect(try selection.reread(check: {}) == document)
        let state = fixture.appendingPathComponent("Private State", isDirectory: true)
        let history = state.appendingPathComponent("history", isDirectory: true)
        try manager.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let engine = RecoverableFileOperations(journalDirectory: history, protecting: [state], prefersPrivateTransferStorage: true)
        let destination = try await engine.observeLocalTextCopyDestination(child)
        await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
            try await engine.prepareLocalTextSaveAs(contents: document, generation: UUID(),
                destinationDirectory: child, name: "Local Copy.txt", observing: destination, previewCopy: selection)
        }
        #expect(!manager.fileExists(atPath: child.appendingPathComponent("Local Copy.txt").path))

        let target = try await engine.observeSyncedFileCopyDestination(fixture, name: file.lastPathComponent, chosenCloudRoots: [chosen])
        let copied = try await engine.prepareSyncedTextFileCopy(selection, contents: document, into: fixture,
            observing: target, chosenCloudRoots: [chosen])
        let result = await engine.performReceivedFile(copied)
        try #require(result.result.disposition == .succeeded)
        #expect(try Data(contentsOf: copied.destination) == bytes)
        #expect(try Set(manager.contentsOfDirectory(atPath: fixture.path)) == ["Generated Sync Folder", "Private State", "Notes.txt"])
        let cold = RecoverableFileOperations(journalDirectory: history, protecting: [state])
        let record = try #require(try await cold.inspectExistingHistory().records.first)
        #expect(record.id == result.recordID && record.operation == "Copy Available Text" && record.canUndo)
        #expect(try await cold.undoAccessRequirement(recordID: record.id)?.directory == fixture)
        #expect(await cold.undo(recordID: record.id).result.disposition == .succeeded)
        #expect(!manager.fileExists(atPath: copied.destination.path))

        try #require(await engine.upgradeLocalTextHistory().status == .succeeded)
        let local = try await engine.observeLocalTextCopyDestination(fixture)
        let plan = try await engine.prepareLocalTextSaveAs(contents: document, generation: UUID(),
            destinationDirectory: fixture, name: "Local Copy.txt", observing: local, previewCopy: selection)
        guard case .saved(let receipt) = await engine.performLocalTextSaveAs(plan) else {
            Issue.record("The resident draft did not open from its checked private local copy")
            return
        }
        #expect(receipt.document.contents == document)
        #expect(try manager.attributesOfItem(atPath: plan.destination.path)[.posixPermissions] as? Int == 0o600)
        #expect(await cold.undo(recordID: receipt.recordID).result.disposition == .succeeded)
        #expect(!manager.fileExists(atPath: plan.destination.path))
        #expect(try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)

        // Keep the selected file and its immediate parent while replacing the
        // original chosen root. A path-only or leaf-only read would miss this.
        try manager.moveItem(at: chosen, to: parked)
        try manager.createDirectory(at: chosen, withIntermediateDirectories: false)
        try manager.moveItem(at: parked.appendingPathComponent(child.lastPathComponent), to: child)
        #expect(throws: FileOperationFailure.sourceChanged) { try selection.reread(check: {}) }
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test(arguments: [false, true])
    func syncedMediaCopyPublishesOnlyTheAvailableUnmarkedSelection(iCloudDrive: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        let manager = FileManager()
        defer { try? manager.removeItem(at: root) }
        let synced = root.appendingPathComponent(iCloudDrive ? "Library/Mobile Documents/com~apple~CloudDocs" : "Synced", isDirectory: true)
        let local = root.appendingPathComponent("Local", isDirectory: true)
        let state = root.appendingPathComponent("State", isDirectory: true)
        let history = state.appendingPathComponent("History", isDirectory: true)
        for folder in [synced, local, state] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        #expect(SyncedMediaCopySource.allowsReportedAvailability(ubiquitous: true, status: .current, inICloudDrive: iCloudDrive) == iCloudDrive)
        #expect(!SyncedMediaCopySource.allowsReportedAvailability(ubiquitous: true, status: .downloaded, inICloudDrive: iCloudDrive))
        #expect(!SyncedMediaCopySource.allowsReportedAvailability(ubiquitous: true, status: .notDownloaded, inICloudDrive: iCloudDrive))
        #expect(!SyncedMediaCopySource.allowsReportedAvailability(ubiquitous: nil, status: .current, inICloudDrive: iCloudDrive))
        #expect(!SyncedMediaCopySource.allowsReportedAvailability(ubiquitous: true, status: nil, inICloudDrive: iCloudDrive))
        let input = synced.appendingPathComponent("Available.png"), output = local.appendingPathComponent("Available.png")
        let bytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAADCAIAAAA7ljmRAAAAD0lEQVR4nGNgcGhAIJwcAKmnCQGuf4SDAAAAAElFTkSuQmCC"))
        try bytes.write(to: input, options: .withoutOverwriting)
        let fs = LocalFileSystem()
        let checked = try await fs.observeChosenCloudFolder(synced)
        let engine = RecoverableFileOperations(journalDirectory: history, protecting: [state], prefersPrivateTransferStorage: true)
        let row = try await listedEntry(input, in: fs)
        let target = try await engine.observeSyncedFileCopyDestination(local, name: input.lastPathComponent, chosenCloudRoots: [synced])
        func prepare(_ entry: FileEntry) async throws -> ReceivedFilePlan {
            try await fs.prepareSyncedDriveMediaCopy(entry, in: checked, into: local, observing: target,
                excluding: [synced], using: engine)
        }
        #expect(LocalFileSystem.supportsSyncedMediaCopy(row))
        var facts = stat()
        try #require(lstat(input.path, &facts) == 0)
        var offline = FileEntry(url: input, name: row.name, kind: .file, byteCount: row.byteCount, isDataless: true)
        offline.recordListedFileIdentity(facts)
        await #expect(throws: LocalStorageError.self) { try await prepare(offline) }

        let successful = await engine.performReceivedFile(try await prepare(row))
        try #require(successful.result.disposition == .succeeded)
        #expect(try Data(contentsOf: output) == bytes && Data(contentsOf: input) == bytes)
        #expect((try manager.attributesOfItem(atPath: output.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try manager.contentsOfDirectory(atPath: local.path) == [output.lastPathComponent])
        await #expect(throws: FileOperationFailure.conflict) { try await prepare(row) }
        let cold = RecoverableFileOperations(journalDirectory: history, protecting: [state])
        let id = try #require(successful.recordID)
        #expect(try await cold.undoAccessRequirement(recordID: id)?.directory == local)
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)

        let stale = try await prepare(row)
        try manager.moveItem(at: input, to: synced.appendingPathComponent("Held.png"))
        try bytes.write(to: input, options: .withoutOverwriting)
        #expect(await engine.performReceivedFile(stale).result.disposition != .succeeded)
        await #expect(throws: LocalStorageError.self) { try await prepare(row) }
        let mark = Data("0083;5f000000;Generated;".utf8)
        let marked = mark.withUnsafeBytes { setxattr(input.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) }
        try #require(marked == 0)
        let newRow = try await listedEntry(input, in: fs)
        await #expect(throws: FileOperationFailure.copyMetadataMismatch) { try await prepare(newRow) }
        #expect(try manager.contentsOfDirectory(atPath: local.path).isEmpty)
        #expect(try Data(contentsOf: input) == bytes)
    }

    @Test func chosenFolderNavigationKeepsTheExactRootThroughChildAndParent() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: fixture) }
        let manager = FileManager()
        let chosen = fixture.appendingPathComponent("Chosen", isDirectory: true)
        let subfolder = chosen.appendingPathComponent("Child", isDirectory: true)
        let nested = subfolder.appendingPathComponent("Nested", isDirectory: true)
        let parked = fixture.appendingPathComponent("Original", isDirectory: true)
        let parkedChild = fixture.appendingPathComponent("Original child", isDirectory: true)
        let external = fixture.appendingPathComponent("Unrelated", isDirectory: true)
        let alias = chosen.appendingPathComponent("Linked child", isDirectory: true)
        try manager.createDirectory(at: nested, withIntermediateDirectories: true)
        try manager.createDirectory(at: external, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: alias, withDestinationURL: external)
        let fs = LocalFileSystem()
        let root = try await fs.observeChosenCloudFolder(chosen)
        let firstRow = try await listedEntry(subfolder, in: fs)
        #expect(firstRow.hasListedDirectoryIdentity && !firstRow.hasListedFileIdentity)
        await #expect(throws: FileOperationFailure.invalidRequest) {
            _ = try await fs.observeChosenCloudNeighbor(subfolder, from: root)
        }
        let child = try await fs.observeChosenCloudNeighbor(subfolder, from: root, matching: firstRow)
        #expect(child.url == subfolder)
        try await fs.revalidateChosenCloudFolder(child)
        #expect(try await fs.observeChosenCloudNeighbor(chosen, from: child) == root)
        #expect(!root.isAdjacent(fixture))
        let nestedRow = try await listedEntry(nested, in: fs)
        let depth = try await fs.observeChosenCloudNeighbor(nested, from: child, matching: nestedRow)
        #expect(try await fs.observeChosenCloudAncestor(chosen, from: depth) == root)
        #expect(!depth.isAncestor(fixture) && !depth.isAncestor(external) && !depth.isAncestor(nested))
        await #expect(throws: LocalStorageError.self) { try await fs.observeChosenCloudAncestor(fixture, from: depth) }
        let aliasRow = try await listedEntry(alias, in: fs)
        #expect(!aliasRow.hasListedDirectoryIdentity)
        await #expect(throws: (any Error).self) {
            _ = try await fs.observeChosenCloudNeighbor(alias, from: root, matching: aliasRow)
        }

        try manager.moveItem(at: subfolder, to: parkedChild)
        try manager.createDirectory(at: subfolder, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) { try await fs.observeChosenCloudAncestor(chosen, from: depth) }
        await #expect(throws: LocalStorageError.self) { try await fs.revalidateChosenCloudFolder(child) }
        await #expect(throws: FileOperationFailure.destinationChanged) {
            _ = try await fs.observeChosenCloudNeighbor(subfolder, from: root, matching: firstRow)
        }
        let currentRow = try await listedEntry(subfolder, in: fs)
        let currentChild = try await fs.observeChosenCloudNeighbor(subfolder, from: root, matching: currentRow)
        #expect(currentChild.url == child.url && currentChild != child)

        // Even the same child inode is insufficient under a different root.
        try manager.moveItem(at: chosen, to: parked)
        try manager.createDirectory(at: chosen, withIntermediateDirectories: false)
        try manager.moveItem(at: parked.appendingPathComponent("Child"), to: subfolder)
        await #expect(throws: LocalStorageError.self) { try await fs.revalidateChosenCloudFolder(currentChild) }
        await #expect(throws: LocalStorageError.self) {
            _ = try await fs.observeChosenCloudNeighbor(chosen, from: currentChild)
        }
    }

    @Test func iCloudDrivePreviewAndDownloadFollowTheCheckedRoot() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: fixture) }
        let manager = FileManager()
        let root = fixture.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        let child = root.appendingPathComponent("Notes", isDirectory: true)
        let file = child.appendingPathComponent("Example.txt")
        let pdf = child.appendingPathComponent("Example.pdf")
        let content = Data("Generated named-drive text.\n".utf8)
        try manager.createDirectory(at: child, withIntermediateDirectories: true)
        try content.write(to: file, options: .withoutOverwriting)
        try writePreviewPDF(to: pdf)

        let fs = LocalFileSystem()
        let chosen = try await fs.observeChosenCloudFolder(root)
        let leaf = try await fs.observeChosenCloudNeighbor(child, from: chosen, matching: listedEntry(child, in: fs))
        let row = try await listedEntry(file, in: fs)
        guard case .sourceText(let text, editingSelection: nil, copySelection: let copy?) =
                try await fs.prepareICloudDrivePreview(row, asSourceText: false, in: leaf) else {
            Issue.record("A checked resident preview lost its local-copy selection or gained original editing")
            return
        }
        #expect(text.encoded == content && copy.url == file)
        let pdfRow = try await listedEntry(pdf, in: fs)
        guard case .syncedDriveRaster(let snapshot) = try await fs.prepareICloudDrivePreview(pdfRow, asSourceText: false, in: leaf),
              let pages = snapshot.pdf else { Issue.record("The checked iCloud PDF did not retain its pages"); return }
        #expect(pages.pageCount == 2)

        let action = try #require(try InlineOnlineFile.prepare(row, inICloudDrive: leaf, check: {},
            availability: { _ in .requestable(.latestVersion) }))
        let pending = try action.observeAvailability(for: row, check: {},
            readStatus: { _, _, _ in (.olderCopy, .latestVersion) })
        let repeatedAction = try #require(pending.request)
        #expect(repeatedAction.refersToSameICloudFile(as: action))

        // Preserve the same leaf and immediate parent but replace the chosen root.
        let parked = fixture.appendingPathComponent("Prior Drive", isDirectory: true)
        try manager.moveItem(at: root, to: parked)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        try manager.moveItem(at: parked.appendingPathComponent(child.lastPathComponent), to: child)
        await #expect(throws: LocalStorageError.self) {
            try await fs.prepareICloudDrivePreview(row, asSourceText: false, in: leaf)
        }
        await #expect(throws: LocalStorageError.self) {
            try await fs.prepareICloudDrivePreview(pdfRow, asSourceText: false, in: leaf)
        }
        try manager.removeItem(at: pdf)
        #expect(try await pages.renderPage(2).pdfPageCount == 2)
        #expect(throws: FileOperationFailure.sourceChanged) { try copy.reread(check: {}) }
        var submitted = false
        #expect(throws: LocalStorageError.self) {
            try repeatedAction.request(check: {}, availability: { _ in .requestable(.latestVersion) },
                start: { _ in submitted = true })
        }
        #expect(!submitted)
        #expect(try Data(contentsOf: file) == content)
    }

    private func writePreviewPDF(to document: URL) throws {
        var media = CGRect(x: 0, y: 0, width: 240, height: 320)
        let consumer = try #require(CGDataConsumer(url: document as CFURL))
        let writer = try #require(CGContext(consumer: consumer, mediaBox: &media, nil))
        for size in [40.0, 120.0] {
            writer.beginPDFPage(nil)
            writer.fill(CGRect(x: 10, y: 10, width: size, height: size))
            writer.endPDFPage()
        }
        writer.closePDF()
    }

    @Test func chosenCloudSearchResultKeepsTheListedFileAndItsParent() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: fixture) }
        let manager = FileManager()
        let chosen = fixture.appendingPathComponent("Chosen", isDirectory: true)
        let nested = chosen.appendingPathComponent("One/Two", isDirectory: true)
        let file = nested.appendingPathComponent("Matched.txt")
        let peer = nested.appendingPathComponent("Peer.txt")
        let sibling = chosen.appendingPathComponent("Sibling.txt")
        try manager.createDirectory(at: nested, withIntermediateDirectories: true)
        let contents = Data("generated data".utf8)
        for url in [file, peer, sibling] { try contents.write(to: url, options: .withoutOverwriting) }
        let fs = LocalFileSystem()
        let folder = try await fs.observeChosenCloudFolder(chosen)
        func result(for url: URL) async throws -> FileEntry {
            var entry = try await listedEntry(url, in: fs)
            var parent = stat()
            try #require(lstat(url.deletingLastPathComponent().path, &parent) == 0)
            entry.listedSearchParent = ListedEntryIdentity(parent)
            return entry
        }
        let entry = try await result(for: file), peerEntry = try await result(for: peer)
        let siblingEntry = try await result(for: sibling)
        let destination = try await fs.observeChosenCloudSearchDestination(for: entry, in: folder)
        #expect(destination.url.path == nested.path && destination.rootURL == chosen)
        try await fs.revalidateChosenCloudFolder(destination)
        #expect(try await fs.observeChosenCloudSearchDestination(for: [entry, peerEntry], in: folder) == destination)
        for denied in [[entry, siblingEntry], [entry, entry]] {
            await #expect(throws: LocalStorageError.self) {
                _ = try await fs.observeChosenCloudSearchDestination(for: denied, in: folder)
            }
        }
        try manager.moveItem(at: peer, to: fixture.appendingPathComponent("Held Peer.txt"))
        try contents.write(to: peer, options: .withoutOverwriting)
        await #expect(throws: LocalStorageError.self) {
            _ = try await fs.observeChosenCloudSearchDestination(for: [entry, peerEntry], in: folder)
        }

        let retained = fixture.appendingPathComponent("Retained", isDirectory: true)
        try manager.moveItem(at: nested, to: retained)
        try manager.createDirectory(at: nested, withIntermediateDirectories: false)
        try manager.moveItem(at: retained.appendingPathComponent(file.lastPathComponent), to: file)
        let restored = try await listedEntry(file, in: fs)
        #expect(restored.identifiesSameListedFile(as: entry))
        await #expect(throws: LocalStorageError.self) {
            _ = try await fs.observeChosenCloudSearchDestination(for: entry, in: folder)
        }
    }

    private func listedEntry(_ url: URL, in fs: LocalFileSystem) async throws -> FileEntry {
        for try await event in fs.entries(in: url.deletingLastPathComponent()) {
            if case .batch(let entries) = event,
               let row = entries.first(where: { $0.url.path.utf8.elementsEqual(url.path.utf8) }) { return row }
        }
        throw LocalStorageError.notFound
    }

    @Test func syncExclusionIsVisibleWithoutInventingAnICloudRequest() throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let url = root.appendingPathComponent("Excluded.txt")
        try Data("generated local data".utf8).write(to: url, options: .withoutOverwriting)
        var observed = stat()
        try #require(lstat(url.path, &observed) == 0)
        var values = URLResourceValues()
        values.ubiquitousItemIsExcludedFromSync = true
        let excluded = try LocalCloudAvailability.inspect(at: url, matching: observed, readItem: { source in
            #expect(source == url)
            #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            return LocalCloudAvailability.NativeItem.read(from: values)
        }, readSyncState: { _ in
            Issue.record("An excluded item could not have a paused sync session")
            return nil
        })
        #expect(excluded?.availability.isExcludedFromSync == true && excluded?.availability.isICloud == false)
        #expect(excluded?.availability.download == .localData && excluded?.availability.upload == nil)
        #expect(excluded?.downloadSelection == nil)
        values.ubiquitousItemIsExcludedFromSync = false
        let ordinary = try LocalCloudAvailability.inspect(at: url, matching: observed, readItem: { _ in
            LocalCloudAvailability.NativeItem.read(from: values)
        })
        #expect(ordinary == nil)
    }

    @Test func syncSupportDistinguishesMissingUnavailableAndConflictCheckedCapabilities() {
        guard #available(macOS 26, *) else { return }
        typealias State = LocalCloudAvailability.ICloudSyncState
        #expect(State.support(from: nil) == nil)
        #expect(State.support(from: NSNumber(value: true)) == nil)
        #expect(State.support(from: NSNumber(value: -1)) == nil)
        #expect(State.support(from: NSNumber(value: 0)) == .unavailable)
        #expect(State.support(from: NSNumber(value: NSFileManagerSupportedSyncControls.pauseSync.rawValue)) == .pause)
        let both: NSFileManagerSupportedSyncControls = [.pauseSync, .failUploadOnConflict]
        #expect(State.support(from: NSNumber(value: both.rawValue)) == .pauseAndFailOnConflict)
    }
}
