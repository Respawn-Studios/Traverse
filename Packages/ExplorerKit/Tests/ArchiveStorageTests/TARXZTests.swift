import BoundedArchiveCodecs
@_spi(ArchiveProduction) @testable import ArchiveStorage
import CoreServices
import CryptoKit
import Darwin
import ExplorerCore
@_spi(ArchiveProduction) @testable import FileOperations
import Foundation
@_spi(ArchiveProduction) @testable import LocalStorage
import Testing

struct TARXZTests {
    // Small USTAR fixture encoded independently by Python's XZ implementation.
    private let checked = """
        /Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4Cf/AMRdACMaSwdo5W6LjvoSW6HCfk2Gr7vn2SlmOpxtad8z
        Lw8anq7kVjgGJb9aid3IPqCi3rUU/77hFY6ego5bdgGuSKzqQHVqHI0kydeIHg7kuK4MqQOaaEpj9jbZr
        BaMZFCbx6iJg0LQz2DlBIUJCdpi12Q2gpSWvISug2di/EPbhcK7XLetGu4wG1RcXYqqgOYOZJhLZHFr
        NIecg1eoog6Jy70/5DmqZ1roY327ExCCTTAgiSpYqsmVnXyCjRyVdrg9CZv4FgAAjMDGyCP7H2EAAeAB
        gFAAAGR+lGmxxGf7AgAAAAAEWVo=
        """
    private let unchecked = """
        /Td6WFoAAAD/EtlBAgAhARYAAAB0L+Wj4Cf/AMRdACMaSwdo5W6LjvoSW6HCfk2Gr7vn2SlmOpxtad8z
        Lw8anq7kVjgGJb9aid3IPqCi3rUU/77hFY6ego5bdgGuSKzqQHVqHI0kydeIHg7kuK4MqQOaaEpj9jbZr
        BaMZFCbx6iJg0LQz2DlBIUJCdpi12Q2gpSWvISug2di/EPbhcK7XLetGu4wG1RcXYqqgOYOZJhLZHFr
        NIecg1eoog6Jy70/5DmqZ1roY327ExCCTTAgiSpYqsmVnXyCjRyVdrg9CZv4FgAAAAHYAYBQAACk+72B
        qAAK/AIAAAAAAFla
        """

    @Test func checkedCreatePublishesMultipleBlocksAndColdUndoKeepsSources() async throws {
        let root = try LocalStorageTestFixtures.directory()
        let source = root.appendingPathComponent("Payload.txt")
        let initial = Data(repeating: 0x37, count: (1 << 20) + 257)
        try initial.write(to: source, options: .withoutOverwriting)
        let journal = root.appendingPathComponent("history")
        let held = RecoverableFileOperations(journalDirectory: journal)
        let selection = try await held.observeSelection([source])
        await #expect(throws: FileOperationFailure.unsupported) {
            try await held.prepareTARCreation(sources: [source], parent: root, name: "Made.tar.xz",
                compression: .xz, observing: selection)
        }
        let author = RecoverableFileOperations(journalDirectory: journal, tarXZCreationPolicy: .developmentNativeCreate)
        let plan = try await author.prepareTARCreation(sources: [source], parent: root, name: "Made.tar.xz",
            compression: .xz, observing: author.observeSelection([source]))
        let created = await author.performArchiveCreation(plan)
        #expect(created.result.disposition == .succeeded)
        let id = try #require(created.recordID)
        let file = try Data(contentsOf: plan.destination)
        #expect(file[6..<8].elementsEqual([0, 1]))
        let backward = file[(file.count - 8)..<(file.count - 4)].enumerated().reduce(0) {
            $0 | Int($1.element) << ($1.offset * 8)
        }
        let indexStart = file.count - 12 - (backward + 1) * 4
        try #require(indexStart >= 12 && indexStart + 1 < file.count)
        #expect(file[indexStart + 1] == 2)
        let cold = RecoverableFileOperations(journalDirectory: journal)
        let row = try #require(try await cold.inspectExistingHistory().records.first { $0.id == id })
        #expect(row.operation == "Create TAR.xz" && row.canUndo)
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        #expect(!FileManager().fileExists(atPath: plan.destination.path))
        #expect(try Data(contentsOf: source) == initial)
    }

    @Test func markedCreateRequiresNativeMarkPolicyAsWellAsFormatAdmission() async throws {
        let root = try LocalStorageTestFixtures.directory()
        let source = root.appendingPathComponent("Marked.txt")
        let contents = Data("Generated marked TAR.xz input\n".utf8)
        try contents.write(to: source, options: .withoutOverwriting)
        var mark = URLResourceValues()
        mark.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Generated XZ input",
            kLSQuarantineTimeStampKey as String: Date()]
        var markedSource = source
        try markedSource.setResourceValues(mark)
        let journal = root.appendingPathComponent("history")
        let author = RecoverableFileOperations(journalDirectory: journal, tarXZCreationPolicy: .developmentNativeCreate)
        let selected = try await author.observeSelection([source])
        await #expect(throws: ZIPExtractionFailure.quarantinedOrUncertain) {
            try await author.prepareTARCreation(sources: [source], parent: root, name: "Held.tar.xz",
                compression: .xz, observing: selected)
        }
        #expect(try Data(contentsOf: source) == contents)
        #expect(!FileManager().fileExists(atPath: journal.path))
        #expect(!FileManager().fileExists(atPath: root.appendingPathComponent("Held.tar.xz").path))

        let creator = RecoverableFileOperations(journalDirectory: journal, tarXZCreationPolicy: .nativeNewArchive,
            nativeAuthoredCreatePublicMarkPolicy: .sourceQualification)
        let occupied = root.appendingPathComponent("Occupied.tar.xz")
        let collision = Data("Existing generated item\n".utf8)
        try collision.write(to: occupied, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) {
            try await creator.prepareTARCreation(sources: [source], parent: root, name: occupied.lastPathComponent,
                compression: .xz, observing: selected)
        }
        let plan = try await creator.prepareTARCreation(sources: [source], parent: root, name: "Fresh.tar.xz",
            compression: .xz, observing: selected)
        let result = await creator.performArchiveCreation(plan)
        try #require(result.result.disposition == .succeeded)
        let properties = try plan.destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        #expect(properties?[kLSQuarantineAgentNameKey as String] as? String == "Traverse")
        #expect(properties?[kLSQuarantineTimeStampKey as String] is Date)

        let cache = root.appendingPathComponent("cache")
        try FileManager().createDirectory(at: cache, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let pool = TARCompressedPreparationPool(cacheDirectory: cache, activity: .init(), allowsXZ: true)
        let reader = TARArchiveReader(compressedPool: pool, allowsXZOriginalUpdate: true)
        let session = try await reader.prepareCompressed(plan.destination)
        func checkNewArchiveOnly() async throws {
            let item = try #require(try await session.page(in: session.root).items.first)
            #expect(item.name == source.lastPathComponent)
            let preview = try await session.selectionForTextPreview(atPath: item.path)
            #expect(try await reader.previewText(preview).text == String(decoding: contents, as: UTF8.self))
            let mutation = TARMemberMutation.rename(try await session.selectionForMemberChanges([item.id]), to: "Renamed.txt")
            let existing = try await creator.observeSelection([plan.destination])
            await #expect(throws: FileOperationFailure.unsupported) {
                try await creator.prepareTARMemberMutationCopy(mutation, outputName: "Edited.tar.xz", observing: existing)
            }
            let editor = try await reader.openTextForEdit(preview)
            let edited = try TextDocumentValue.edited("Changed generated draft\n", format: editor.contents.format)
            await #expect(throws: FileOperationFailure.unsupported) {
                try await creator.prepareTARMemberTextReplacementCopy(editor, contents: edited,
                    outputName: "Edited.tar.xz", observing: existing)
            }
            #expect(!FileManager().fileExists(atPath: root.appendingPathComponent("Edited.tar.xz").path))
        }
        do { try await checkNewArchiveOnly() }
        catch { await session.close(); _ = await pool.closeAndDrain(); throw error }
        await session.close()
        #expect(await pool.closeAndDrain())
        let id = try #require(result.recordID)
        let cold = RecoverableFileOperations(journalDirectory: journal)
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        #expect(!FileManager().fileExists(atPath: plan.destination.path))
        #expect(try Data(contentsOf: source) == contents && Data(contentsOf: occupied) == collision)
        let originalMark = try URL(fileURLWithPath: source.path).resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        #expect(originalMark?[kLSQuarantineAgentNameKey as String] as? String == "Generated XZ input")
    }

    @Test func markedRenameInCopyUsesTheNarrowXZPolicy() async throws {
        let root = try LocalStorageTestFixtures.directory()
        let bytes = try #require(Data(base64Encoded: checked, options: .ignoreUnknownCharacters))
        var archive = root.appendingPathComponent("Marked.tar.xz")
        let occupied = root.appendingPathComponent("Occupied.tar.xz")
        try bytes.write(to: archive, options: .withoutOverwriting)
        let sentinel = Data("occupied name".utf8)
        try sentinel.write(to: occupied, options: .withoutOverwriting)
        let agent = kLSQuarantineAgentNameKey as String, time = kLSQuarantineTimeStampKey as String
        var mark = URLResourceValues()
        mark.quarantineProperties = [agent: "Original archive", time: Date()]
        try archive.setResourceValues(mark)
        let cache = root.appendingPathComponent("cache"), history = root.appendingPathComponent("history")
        try FileManager().createDirectory(at: cache, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let pool = TARCompressedPreparationPool(cacheDirectory: cache, activity: .init(), allowsXZ: true)
        let reader = TARArchiveReader(compressedPool: pool)
        let session = try await reader.prepareCompressed(archive, publicQuarantineSource: true)
        let engine = RecoverableFileOperations(journalDirectory: history, tarXZCreationPolicy: .nativeNewArchiveAndRenameCopy,
            nativeAuthoredCreatePublicMarkPolicy: .sourceQualification)
        func renameAndCheck() async throws {
            let items = try await session.page(in: session.root).items
            let file = try #require(items.first { $0.name == "outside.txt" })
            let folder = try #require(items.first { $0.name == "Fixture" })
            await #expect(throws: TARArchiveFailure.unsupported) { try await session.selectionForSingleFileXZCopy(folder.id) }
            await #expect(throws: TARArchiveFailure.unsupported) { try await session.selectionForMemberChanges([file.id]) }
            let selection = try await session.selectionForSingleFileXZCopy(file.id)
            let change = TARMemberMutation.rename(selection, to: "Outside Renamed.txt")
            let observation = try await engine.observeSelection([archive])
            let newOnly = RecoverableFileOperations(journalDirectory: history, tarXZCreationPolicy: .nativeNewArchive)
            await #expect(throws: FileOperationFailure.unsupported) {
                try await newOnly.prepareTARMemberMutationCopy(change, outputName: "Held.tar.xz", observing: observation)
            }
            await #expect(throws: FileOperationFailure.unsupported) {
                try await engine.prepareTARMemberMutationOriginal(change, observing: observation)
            }
            await #expect(throws: FileOperationFailure.unsupported) {
                try await engine.prepareTARMemberMutationCopy(.remove(selection), outputName: "Held.tar.xz", observing: observation)
            }
            await #expect(throws: FileOperationFailure.conflict) {
                try await engine.prepareTARMemberMutationCopy(change, outputName: occupied.lastPathComponent, observing: observation)
            }
            await #expect(throws: TARMemberEditFailure.conflict) {
                try await engine.prepareTARMemberMutationCopy(.rename(selection, to: folder.name),
                    outputName: "Held.tar.xz", observing: observation)
            }
            let output = try await engine.prepareTARMemberMutationCopy(change, outputName: "Edited.tar.xz", observing: observation)
            let result = await engine.performArchiveCreation(output)
            try #require(result.result.disposition == .succeeded)
            let copyMark = try output.destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
            #expect(copyMark?[agent] as? String == "Traverse" && copyMark?[time] is Date)
            #expect(try Data(contentsOf: archive) == bytes)
            #expect(try URL(fileURLWithPath: archive.path).resourceValues(forKeys: [.quarantinePropertiesKey])
                .quarantineProperties?[agent] as? String == "Original archive")
            let copy = try await reader.prepareCompressed(output.destination, publicQuarantineSource: true)
            let original = try await reader.previewText(session.selectionForTextPreview(file.id))
            let renamed = try await reader.previewText(copy.selectionForTextPreview(atPath: "Outside Renamed.txt"))
            #expect(renamed.text == original.text)
            #expect(try await reader.previewText(copy.selectionForTextPreview(atPath: "Fixture/Nested/data.json")).text == "{\"generated\":true}\n")
            #expect(try await copy.page(in: copy.root).items.map(\.name).sorted() == ["Fixture", "Outside Renamed.txt"])
            await copy.close()
            let cold = RecoverableFileOperations(journalDirectory: history)
            let id = try #require(result.recordID)
            #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
            #expect(!FileManager().fileExists(atPath: output.destination.path))

            let removal = TARMemberMutation.remove(selection)
            let canRemove = RecoverableFileOperations(journalDirectory: history,
                tarXZCreationPolicy: .nativeNewArchiveAndFileCopies(allowsRemoval: true),
                nativeAuthoredCreatePublicMarkPolicy: .sourceQualification)
            let cannotRemove = RecoverableFileOperations(journalDirectory: history,
                tarXZCreationPolicy: .nativeNewArchiveAndFileCopies(allowsRemoval: false))
            await #expect(throws: FileOperationFailure.unsupported) {
                try await cannotRemove.prepareTARMemberMutationCopy(removal, outputName: "Held.tar.xz", observing: observation)
            }
            await #expect(throws: FileOperationFailure.unsupported) {
                try await canRemove.prepareTARMemberMutationOriginal(removal, observing: observation)
            }
            await #expect(throws: FileOperationFailure.unsupported) {
                try await canRemove.prepareTARMemberMutationCopy(.duplicate(selection, into: nil),
                    outputName: "Held.tar.xz", observing: observation)
            }
            await #expect(throws: FileOperationFailure.conflict) {
                try await canRemove.prepareTARMemberMutationCopy(removal, outputName: occupied.lastPathComponent, observing: observation)
            }
            let withoutFile = try await canRemove.prepareTARMemberMutationCopy(removal, outputName: "Removed.tar.xz", observing: observation)
            let removed = await canRemove.performArchiveCreation(withoutFile)
            try #require(removed.result.disposition == .succeeded)
            let removalMark = try withoutFile.destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
            #expect(removalMark?[agent] as? String == "Traverse" && removalMark?[time] is Date)
            let edited = try await reader.prepareCompressed(withoutFile.destination, publicQuarantineSource: true)
            #expect(try await edited.page(in: edited.root).items.map(\.name) == ["Fixture"])
            #expect(try await reader.previewText(edited.selectionForTextPreview(atPath: "Fixture/Nested/data.json")).text == "{\"generated\":true}\n")
            await edited.close()
            let removalID = try #require(removed.recordID)
            #expect(await cold.undo(recordID: removalID).result.disposition == .succeeded)
            #expect(!FileManager().fileExists(atPath: withoutFile.destination.path))
            #expect(try Data(contentsOf: archive) == bytes && Data(contentsOf: occupied) == sentinel)

            var hooks = RecoveryHooks()
            hooks.archiveProduction.stage = { stage, _ in
                if stage == .validated { throw FileOperationFailure.ioFailure }
            }
            let interrupted = RecoverableFileOperations(journalDirectory: history, hooks: hooks,
                tarXZCreationPolicy: .nativeNewArchiveAndRenameCopy, nativeAuthoredCreatePublicMarkPolicy: .sourceQualification)
            let stopped = try await interrupted.prepareTARMemberMutationCopy(change, outputName: "Interrupted.tar.xz", observing: observation)
            #expect(await interrupted.performArchiveCreation(stopped).result.disposition != .succeeded)
            #expect(!FileManager().fileExists(atPath: stopped.destination.path))
            let late = try await engine.prepareTARMemberMutationCopy(change, outputName: "Late.tar.xz", observing: observation)
            var changedMark = URLResourceValues()
            changedMark.quarantineProperties = [agent: "Changed after review", time: Date().addingTimeInterval(10)]
            try archive.setResourceValues(changedMark)
            #expect(await engine.performArchiveCreation(late).result.disposition != .succeeded)
            #expect(!FileManager().fileExists(atPath: late.destination.path))
            #expect(try Data(contentsOf: archive) == bytes && Data(contentsOf: occupied) == sentinel)
        }
        do { try await renameAndCheck() }
        catch { await session.close(); _ = await pool.closeAndDrain(); throw error }
        await session.close()
        #expect(await pool.closeAndDrain())
    }

    @Test func addingOneLocalFileToXZCopyPreservesExistingMembers() async throws {
        let root = try LocalStorageTestFixtures.directory()
        let archive = root.appendingPathComponent("Original.tar.xz"), cache = root.appendingPathComponent("Cache")
        let history = root.appendingPathComponent("History"), folder = root.appendingPathComponent("Local")
        let original = try #require(Data(base64Encoded: checked, options: .ignoreUnknownCharacters))
        try original.write(to: archive, options: .withoutOverwriting)
        for directory in [folder, cache] {
            try FileManager().createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        var added = folder.appendingPathComponent("outside.txt")
        let body = Data("New generated archive member 🧭\n".utf8)
        try body.write(to: added, options: .withoutOverwriting)
        let agent = kLSQuarantineAgentNameKey as String, time = kLSQuarantineTimeStampKey as String
        var protection = URLResourceValues()
        protection.quarantineProperties = [agent: "Generated Local File", time: Date()]
        try added.setResourceValues(protection)

        let pool = TARCompressedPreparationPool(cacheDirectory: cache, activity: .init(), allowsXZ: true)
        let reader = TARArchiveReader(compressedPool: pool)
        let session = try await reader.prepareCompressed(archive, publicQuarantineSource: true)
        func addAndCheck() async throws {
            var checkPolicy = RecoveryHooks()
            checkPolicy.archiveProduction.stage = { _, _ in
                try #require(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
                    == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            }
            let engine = RecoverableFileOperations(journalDirectory: history, hooks: checkPolicy,
                tarXZCreationPolicy: .nativeNewArchiveAndFileCopies(allowsRemoval: false, allowsAddition: true),
                nativeAuthoredCreatePublicMarkPolicy: .sourceQualification)
            let unqualified = RecoverableFileOperations(journalDirectory: history,
                tarXZCreationPolicy: .nativeNewArchiveAndFileCopies(allowsRemoval: true))
            let destination = try await session.destinationForAddingFileToXZCopy(session.root)
            let intent = TARMemberMutation.add(destination, sources: [added])
            let observation = try await engine.observeSelection([archive, added], preventingMaterialization: true)
            let providerPath = root.appendingPathComponent("FiLePrOvIdEr").appendingPathComponent("Unavailable.txt")
            await #expect(throws: FileOperationFailure.unsupported) {
                try await engine.prepareTARMemberMutationCopy(.add(destination, sources: [providerPath]),
                    outputName: "Held.tar.xz", observing: observation)
            }
            await #expect(throws: FileOperationFailure.unsupported) {
                try await unqualified.prepareTARMemberMutationCopy(intent, outputName: "Held.tar.xz", observing: observation)
            }
            await #expect(throws: FileOperationFailure.unsupported) {
                try await engine.prepareTARMemberMutationOriginal(intent, observing: observation)
            }
            await #expect(throws: FileOperationFailure.unsupported) {
                try await engine.prepareTARMemberMutationCopy(intent, outputName: "Held.tar.xz",
                    additionCollisions: .replaceFiles, observing: observation)
            }
            await #expect(throws: FileOperationFailure.unsupported) {
                try await engine.prepareTARMemberMutationCopy(.add(destination, sources: [added, folder]),
                    outputName: "Held.tar.xz", observing: observation)
            }
            let withFolder = try await engine.observeSelection([archive, folder])
            await #expect(throws: ZIPCreationFailure.unsupportedSource) {
                try await engine.prepareTARMemberMutationCopy(.add(destination, sources: [folder]),
                    outputName: "Held.tar.xz", observing: withFolder)
            }
            let plan = try await engine.prepareTARMemberMutationCopy(intent, outputName: "Copy.tar.xz", observing: observation)
            #expect(plan.addedItems.map(\.archivePath) == ["outside (1).txt"])
            let result = await engine.performArchiveCreation(plan)
            try #require(result.result.disposition == .succeeded)
            let copy = try await reader.prepareCompressed(plan.destination, publicQuarantineSource: true)
            let first = try await reader.previewText(session.selectionForTextPreview(atPath: "outside.txt"))
            #expect(try await reader.previewText(copy.selectionForTextPreview(atPath: "outside.txt")).text == first.text)
            #expect(try await reader.previewText(copy.selectionForTextPreview(atPath: "outside (1).txt")).text == String(decoding: body, as: UTF8.self))
            #expect(try await reader.previewText(copy.selectionForTextPreview(atPath: "Fixture/Nested/data.json")).text == "{\"generated\":true}\n")
            await copy.close()
            let mark = try plan.destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
            #expect(mark?[agent] as? String == "Traverse" && mark?[time] is Date)
            let cold = RecoverableFileOperations(journalDirectory: history)
            let id = try #require(result.recordID)
            #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
            #expect(!FileManager().fileExists(atPath: plan.destination.path))
            #expect(try Data(contentsOf: archive) == original && Data(contentsOf: added) == body)
            #expect(try URL(fileURLWithPath: added.path).resourceValues(forKeys: [.quarantinePropertiesKey])
                .quarantineProperties?[agent] as? String == "Generated Local File")

            var hooks = RecoveryHooks()
            hooks.archiveProduction.stage = { stage, _ in
                if stage == .validated { throw FileOperationFailure.ioFailure }
            }
            let interrupted = RecoverableFileOperations(journalDirectory: history, hooks: hooks,
                tarXZCreationPolicy: .nativeNewArchiveAndFileCopies(allowsRemoval: false, allowsAddition: true),
                nativeAuthoredCreatePublicMarkPolicy: .sourceQualification)
            let cancelled = try await interrupted.prepareTARMemberMutationCopy(intent, outputName: "Interrupted.tar.xz", observing: observation)
            #expect(await interrupted.performArchiveCreation(cancelled).result.disposition != .succeeded)
            #expect(!FileManager().fileExists(atPath: cancelled.destination.path))

            let late = try await engine.prepareTARMemberMutationCopy(intent, outputName: "Held.tar.xz", observing: observation)
            let writer = try FileHandle(forWritingTo: added)
            try writer.seekToEnd()
            let appended = Data("Fresh edit after review\n".utf8)
            try writer.write(contentsOf: appended)
            try writer.close()
            #expect(await engine.performArchiveCreation(late).result.disposition != .succeeded)
            #expect(!FileManager().fileExists(atPath: late.destination.path))
            #expect(try Data(contentsOf: archive) == original && Data(contentsOf: added) == body + appended)
        }
        do { try await addAndCheck() }
        catch { await session.close(); _ = await pool.closeAndDrain(); throw error }
        await session.close()
        #expect(await pool.closeAndDrain())
    }

    @Test func editedTextCopyFollowsOnlyItsCommittedArchive() async throws {
        let root = try LocalStorageTestFixtures.directory()
        let history = root.appendingPathComponent("History"), cache = root.appendingPathComponent("Cache")
        try FileManager().createDirectory(at: cache, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var archive = root.appendingPathComponent("Source.tar.xz")
        let bytes = try #require(Data(base64Encoded: checked, options: .ignoreUnknownCharacters))
        try bytes.write(to: archive, options: .withoutOverwriting)
        let agent = kLSQuarantineAgentNameKey as String, time = kLSQuarantineTimeStampKey as String
        var mark = URLResourceValues()
        mark.quarantineProperties = [agent: "Original archive", time: Date()]
        try archive.setResourceValues(mark)
        let pool = TARCompressedPreparationPool(cacheDirectory: cache, activity: .init(), allowsXZ: true)
        let reader = TARArchiveReader(compressedPool: pool, allowsXZTextCopy: true)
        let session = try await reader.prepareCompressed(archive, publicQuarantineSource: true)
        func editAndCheck() async throws {
            let selected = try await session.selectionForTextPreview(atPath: "outside.txt")
            await #expect(throws: TARMemberEditFailure.unsupportedArchive) { try await reader.openTextForEdit(selected) }
            let document = try await reader.openXZTextForCopy(selected)
            #expect(!document.allowsOriginalUpdate)
            let text = try TextDocumentValue.edited("Checked change 🧭\n", format: document.contents.format)
            let engine = RecoverableFileOperations(journalDirectory: history, tarXZCreationPolicy: .nativeNewArchiveAndFileCopies(allowsRemoval: false),
                nativeAuthoredCreatePublicMarkPolicy: .sourceQualification)
            let observed = try await engine.observeSelection([archive])
            let renameOnly = RecoverableFileOperations(journalDirectory: history, tarXZCreationPolicy: .nativeNewArchiveAndRenameCopy)
            await #expect(throws: FileOperationFailure.unsupported) {
                try await renameOnly.prepareTARMemberTextReplacementCopy(document, contents: text, outputName: "Held.tar.xz", observing: observed)
            }
            await #expect(throws: TARMemberEditFailure.compressedArchive) {
                try await engine.prepareTARMemberMutationOriginal(.replace(document, contents: text), observing: observed)
            }
            await #expect(throws: FileOperationFailure.conflict) {
                try await engine.prepareTARMemberTextReplacementCopy(document, contents: text, outputName: archive.lastPathComponent,
                    observing: observed)
            }
            let plan = try await engine.prepareTARMemberTextReplacementCopy(document, contents: text,
                outputName: "Edited.tar.xz", observing: observed)
            let completion = await engine.performArchiveCreationWithPublication(plan)
            try #require(completion.result.result.disposition == .succeeded,
                "Archive copy outcome \(completion.result.result.items.map(\.status)), recorded \(completion.result.recordID != nil)")
            let receipt = try #require(completion.publication)
            await #expect(throws: TARArchiveFailure.invalidSelection) {
                try await reader.reopenTextForEdit(document, at: plan.destination, expecting: text)
            }
            let reopened = try await reader.reopenTextForEdit(document, at: plan.destination, expecting: text,
                verifying: receipt, retaining: nil)
            #expect(reopened.contents.encoded == text.encoded && !reopened.allowsOriginalUpdate)
            #expect(reopened.archiveURL == receipt.destination && reopened.archivePath == document.archivePath)
            let generated = try await reader.prepareCompressed(plan.destination, publicQuarantineSource: true)
            #expect(try await reader.previewText(generated.selectionForTextPreview(atPath: "Fixture/Nested/data.json")).text == "{\"generated\":true}\n")
            await generated.close()
            let protected = try plan.destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
            #expect(protected?[agent] as? String == "Traverse" && protected?[time] is Date)
            #expect(try Data(contentsOf: archive) == bytes)
            #expect(try URL(fileURLWithPath: archive.path).resourceValues(forKeys: [.quarantinePropertiesKey])
                .quarantineProperties?[agent] as? String == "Original archive")
            let sameBytes = try Data(contentsOf: plan.destination)
            let cold = RecoverableFileOperations(journalDirectory: history)
            let id = try #require(completion.result.recordID)
            #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
            #expect(!FileManager().fileExists(atPath: plan.destination.path))

            // A later generated file can have identical bytes and leaf name.
            // An older receipt does not authorize binding to that replacement.
            try sameBytes.write(to: plan.destination, options: .withoutOverwriting)
            await #expect(throws: TARArchiveFailure.changed) {
                try await reader.reopenTextForEdit(document, at: plan.destination, expecting: text,
                    verifying: receipt, retaining: nil)
            }
        }
        do { try await editAndCheck() }
        catch { await session.close(); _ = await pool.closeAndDrain(); throw error }
        await session.close()
        #expect(await pool.closeAndDrain())
    }

    @Test func descriptorCodecEnforcesCheckLayoutCancellationAndOutputBounds() throws {
        let root = try LocalStorageTestFixtures.directory()
        let valid = try #require(Data(base64Encoded: checked, options: .ignoreUnknownCharacters))
        let noCheck = try #require(Data(base64Encoded: unchecked, options: .ignoreUnknownCharacters))
        var wide = valid, corruptCheck = valid
        // Valid header for a 32 MiB dictionary, beyond the admitted 16 MiB.
        wide.replaceSubrange(12..<24, with: [2, 0, 33, 1, 26, 0, 0, 0, 204, 144, 51, 233])
        corruptCheck[228] ^= 1
        let cases: [(Data, UInt64, Bool, Int32)] = [
            (valid, 1 << 20, false, 0),
            (valid + Data(repeating: 0, count: 8), 1 << 20, false, 0),
            (valid + valid, 1 << 20, false, 2), (corruptCheck, 1 << 20, false, 2),
            (Data(valid.dropLast(12)), 1 << 20, false, 2),
            (noCheck, 1 << 20, false, 11), (wide, 1 << 20, false, 9),
            (valid, 1024, false, 4), (valid, 1 << 20, true, 5)
        ]
        for (index, (input, limit, cancelled, expected)) in cases.enumerated() {
            let source = root.appendingPathComponent("Source-\(index).xz"), output = root.appendingPathComponent("Output-\(index).tar")
            try input.write(to: source, options: .withoutOverwriting)
            let inputFD = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            let outputFD = open(output.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            defer { if inputFD >= 0 { close(inputFD) }; if outputFD >= 0 { close(outputFD) } }
            try #require(inputFD >= 0 && outputFD >= 0)
            let poll: tr_codec_cancel? = cancelled ? { _ in 1 } : nil
            let result = tr_xz_expand_fd(inputFD, outputFD, 1 << 20, limit, poll, nil)
            #expect(result.status == expected)
            if expected == 0 {
                #expect(result.read_bytes == UInt64(input.count))
                #expect(result.consumed_bytes == result.read_bytes)
                #expect(result.written_bytes == 10_240)
                #expect(result.members == 1)
                let digest = try SHA256.hash(data: Data(contentsOf: output)).map { String(format: "%02x", $0) }.joined()
                #expect(digest == "9a37a18cc7665707e9b1496423ebeef36ce87ff226e847ccf3fb805889aa9109")
            } else {
                #expect(result.written_bytes == 0)
                #expect(try Data(contentsOf: output).isEmpty)
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func originalUpdateHistoryRequiresXZAdmissionAndRestoresExactBytes(interrupted: Bool, marked: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        let archive = root.appendingPathComponent("Sample.tar.xz")
        let before = try #require(Data(base64Encoded: checked, options: .ignoreUnknownCharacters))
        try before.write(to: archive, options: .withoutOverwriting)
        if marked {
            var values = URLResourceValues()
            values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Generated archive input",
                kLSQuarantineTimeStampKey as String: Date()]
            var source = archive
            try source.setResourceValues(values)
        }
        let cache = root.appendingPathComponent("cache"), history = root.appendingPathComponent("history")
        try FileManager().createDirectory(at: cache, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let gate = FileActivityGate()
        let pool = TARCompressedPreparationPool(cacheDirectory: cache, activity: gate, allowsXZ: true)
        let reader = TARArchiveReader(compressedPool: pool, allowsXZOriginalUpdate: true)
        let session = try await reader.prepareCompressed(archive)
        func saveAndUndo() async throws {
            let selected = try await session.selectionForTextPreview(atPath: "Fixture/Nested/data.json")
            let document = try await reader.openTextForEdit(selected)
            #expect(document.allowsOriginalUpdate)
            let text = try TextDocumentValue.edited("{\"updated\":true}\n", format: document.contents.format)
            let held = RecoverableFileOperations(journalDirectory: history,
                tarXZCreationPolicy: .developmentNativeCreate, authoredTARBzip2OriginalUpdatePolicy: .developmentNativeStage)
            let observed = try await held.observeSelection([archive])
            await #expect(throws: FileOperationFailure.unsupported) {
                try await held.prepareTARMemberTextReplacementOriginal(document, contents: text, observing: observed)
            }
            if marked {
                let noMarkPolicy = RecoverableFileOperations(journalDirectory: history, tarXZCreationPolicy: .developmentNativeCreate,
                    authoredTARXZOriginalUpdatePolicy: .developmentNativeStage)
                await #expect(throws: FileOperationFailure.unsupported) {
                    try await noMarkPolicy.prepareTARMemberTextReplacementOriginal(document, contents: text, observing: observed)
                }
                await #expect(throws: FileOperationFailure.unsupported) {
                    try await noMarkPolicy.prepareTARMemberTextReplacementCopy(document, contents: text,
                        outputName: "Held.tar.xz", observing: observed)
                }
                #expect(!FileManager().fileExists(atPath: history.path))
            }
            var hooks = RecoveryHooks()
            if interrupted {
                hooks.archiveProduction.stage = { stage, _ in
                    if stage == .originalRetained { throw FileOperationFailure.ioFailure }
                }
            }
            let engine = RecoverableFileOperations(journalDirectory: history, hooks: hooks,
                nativeAuthoredUpdatePublicMarkPolicy: marked ? .sourceQualification : .held,
                authoredTARXZOriginalUpdatePolicy: .developmentNativeStage)
            let plan = try await engine.prepareTARMemberTextReplacementOriginal(document, contents: text, observing: observed)
            let result = await engine.performArchiveOriginalUpdate(plan)
            #expect((result.result.disposition == .succeeded) == !interrupted)
            let id = try #require(result.recordID)
            let heldRow = try #require(try await held.inspectExistingHistory().records.first { $0.id == id })
            #expect(!heldRow.canUndo && !heldRow.canRecover && !heldRow.canRestoreOriginalArchive)
            let cold = RecoverableFileOperations(journalDirectory: history, authoredTARXZOriginalUpdatePolicy: .developmentNativeStage)
            let row = try #require(try await cold.inspectExistingHistory().records.first { $0.id == id })
            #expect(row.operation == "Update TAR.xz" && row.originalArchiveFormatName == "TAR.xz")
            #expect(!row.canRecover && row.canUndo == !interrupted && row.canRestoreOriginalArchive == interrupted)
            if interrupted {
                #expect(!FileManager().fileExists(atPath: archive.path))
                #expect(await cold.restoreInterruptedOriginalArchive(recordID: id).result.disposition == .succeeded)
            } else {
                let updated = try await reader.reopenTextForEdit(document, expecting: text)
                #expect(updated.contents == text)
                #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
            }
            #expect(try Data(contentsOf: archive) == before)
            if marked { #expect(try archive.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil) }
        }
        do { try await saveAndUndo() }
        catch { await session.close(); _ = await pool.closeAndDrain(); throw error }
        await session.close()
        #expect(await pool.closeAndDrain() && gate.activeCount == 0)
    }

    @Test func readOnlyXZCanPreviewAndBindsAnIndependentExtractionPolicy() async throws {
        let root = try LocalStorageTestFixtures.directory()
        let archive = root.appendingPathComponent("Sample.txz")
        let bytes = try #require(Data(base64Encoded: checked, options: .ignoreUnknownCharacters))
        try bytes.write(to: archive, options: .withoutOverwriting)
        let cache = root.appendingPathComponent("cache"), destination = root.appendingPathComponent("Destination")
        try FileManager().createDirectory(at: cache, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager().createDirectory(at: destination, withIntermediateDirectories: false)
        let held = TARCompressedPreparationPool(cacheDirectory: cache, activity: .init())
        let heldReader = TARArchiveReader(compressedPool: held)
        await #expect(throws: TARArchiveFailure.unsupported) { try await heldReader.prepareCompressed(archive) }
        #expect(await held.closeAndDrain())

        let gate = FileActivityGate(), pool = TARCompressedPreparationPool(cacheDirectory: cache, activity: gate, allowsXZ: true)
        let reader = TARArchiveReader(compressedPool: pool)
        let session = try await reader.prepareCompressed(archive)
        let history = root.appendingPathComponent("history")
        let preview = RecoverableFileOperations(journalDirectory: history,
            tarOneFilePublicExtractionPolicy: .sourceQualification, tarTreePublicExtractionPolicy: .sourceQualification)
        let engine = RecoverableFileOperations(journalDirectory: history, tarXZExtractionPolicy: .development)
        func extract() async throws -> UUID {
            let page = try await session.page(in: session.root)
            #expect(Set(page.items.map(\.name)) == ["Fixture", "outside.txt"])
            let source = try await session.selectionForTextPreview(atPath: "Fixture/Nested/data.json")
            #expect(try await reader.previewText(source).text == "{\"generated\":true}\n")
            await #expect(throws: TARMemberEditFailure.unsupportedArchive) { try await reader.openTextForEdit(source) }
            await #expect(throws: TARArchiveFailure.unsupported) { try await session.destinationForMemberChanges(session.root) }
            let folder = try #require(page.items.first(where: { $0.name == "Fixture" }))
            let file = try #require(page.items.first(where: { $0.name == "outside.txt" }))
            let selected = try await session.selectionForExtraction([folder.id])
            let selectedFile = try await session.selectionForExtraction([file.id])
            let parent = try await preview.observeDirectory(destination)
            let original = try await preview.observeSelection([archive])
            await #expect(throws: TARArchiveFailure.unsupported) {
                try await preview.prepareTARFileExtraction(selectedFile, parent: destination, name: "File.txt", observing: parent)
            }
            await #expect(throws: TARArchiveFailure.unsupported) {
                try await preview.prepareTARFilePublicExtraction(selectedFile, parent: destination, name: "Public.txt", observing: parent)
            }
            await #expect(throws: TARArchiveFailure.unsupported) {
                try await preview.prepareTARExtraction(source: archive, parent: destination, name: "Folder",
                    observing: original, members: selected, observingParent: parent, publicQuarantineTreeV16: true)
            }
            #expect(try FileManager().contentsOfDirectory(atPath: destination.path).isEmpty)
            #expect(!FileManager().fileExists(atPath: history.path))
            let plan = try await engine.prepareTARExtraction(source: archive, parent: destination, name: "Extracted",
                observing: engine.observeSelection([archive]), members: selected)
            let outcome = await engine.performArchiveExtraction(plan)
            #expect(outcome.result.disposition == .succeeded)
            #expect(try Data(contentsOf: plan.destination.appendingPathComponent("Fixture/Nested/data.json")) == Data("{\"generated\":true}\n".utf8))
            #expect(try FileManager().contentsOfDirectory(atPath: plan.destination.appendingPathComponent("Fixture/Empty").path).isEmpty)
            return try #require(outcome.recordID)
        }
        let id: UUID
        do { id = try await extract() }
        catch { await session.close(); _ = await pool.closeAndDrain(); throw error }
        await session.close()
        #expect(await pool.closeAndDrain() && gate.activeCount == 0)
        let cold = RecoverableFileOperations(journalDirectory: history)
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        #expect(!FileManager().fileExists(atPath: destination.appendingPathComponent("Extracted").path))
        #expect(try Data(contentsOf: archive) == bytes)
    }

    @Test func nativeXZExtractionRequiresPublicStagesAndColdUndo() async throws {
        let root = try LocalStorageTestFixtures.directory()
        var archive = root.appendingPathComponent("Marked.tar.xz")
        let bytes = try #require(Data(base64Encoded: checked, options: .ignoreUnknownCharacters))
        try bytes.write(to: archive, options: .withoutOverwriting)
        var metadata = URLResourceValues()
        metadata.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Generated XZ test",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        try archive.setResourceValues(metadata)
        let cache = root.appendingPathComponent("cache"), state = root.appendingPathComponent("Private state", isDirectory: true)
        let history = state.appendingPathComponent("history")
        try FileManager().createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager().createDirectory(at: cache, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let pool = TARCompressedPreparationPool(cacheDirectory: cache, activity: .init(), allowsXZ: true)
        let session = try await TARArchiveReader(compressedPool: pool).prepareCompressed(archive, publicQuarantineSource: true)
        let warm = RecoverableFileOperations(journalDirectory: history, protecting: [state], prefersPrivateTransferStorage: true,
            tarXZExtractionPolicy: .nativePublicStage, tarOneFilePublicExtractionPolicy: .sourceQualification,
            tarTreePublicExtractionPolicy: .sourceQualification)
        func extract() async throws -> [UUID] {
            let page = try await session.page(in: session.root)
            let file = try #require(page.items.first { $0.name == "outside.txt" })
            let selected = try await session.selectionForExtraction([file.id])
            let whole = try await session.selectionForWholeExtraction()
            let parent = try await warm.observeDirectory(root)
            let original = try await warm.observeSelection([archive])
            await #expect(throws: TARArchiveFailure.unsupported) {
                try await warm.prepareTARFileExtraction(selected, parent: root, name: "Outside.txt", observing: parent)
            }
            await #expect(throws: TARArchiveFailure.unsupported) {
                try await warm.prepareTARExtraction(source: archive, parent: root, name: "Whole",
                    observing: original, members: whole, observingParent: parent)
            }
            #expect(!FileManager().fileExists(atPath: history.path))
            let filePlan = try await warm.prepareTARFilePublicExtraction(selected, parent: root, name: "Outside.txt", observing: parent)
            let fileResult = await warm.performReceivedFile(filePlan)
            #expect(fileResult.result.disposition == .succeeded)
            let treePlan = try await warm.prepareTARExtraction(source: archive, parent: root, name: "Whole",
                observing: original, members: whole, observingParent: parent, publicQuarantineTreeV16: true)
            let treeResult = await warm.performArchiveExtraction(treePlan)
            #expect(treeResult.result.disposition == .succeeded)
            #expect(Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
                == ["Marked.tar.xz", "cache", "Private state", "Outside.txt", "Whole"])
            let copy = root.appendingPathComponent("Outside.txt")
            let copyInTree = treePlan.destination.appendingPathComponent("outside.txt")
            #expect(try Data(contentsOf: copy) == Data(contentsOf: copyInTree))
            #expect(try Data(contentsOf: treePlan.destination.appendingPathComponent("Fixture/Nested/data.json")) == Data("{\"generated\":true}\n".utf8))
            for output in [copy, copyInTree] {
                #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            }
            return try [#require(treeResult.recordID), #require(fileResult.recordID)]
        }
        let ids: [UUID]
        do { ids = try await extract() }
        catch { await session.close(); _ = await pool.closeAndDrain(); throw error }
        await session.close()
        #expect(await pool.closeAndDrain())
        let cold = RecoverableFileOperations(journalDirectory: history, protecting: [state], prefersPrivateTransferStorage: true,
            tarOneFilePublicExtractionPolicy: .sourceQualification, tarTreePublicExtractionPolicy: .sourceQualification)
        for id in ids { #expect(await cold.undo(recordID: id).result.disposition == .succeeded) }
        for name in ["Outside.txt", "Whole"] { #expect(!FileManager().fileExists(atPath: root.appendingPathComponent(name).path)) }
        #expect(try Data(contentsOf: archive) == bytes)
    }
}
