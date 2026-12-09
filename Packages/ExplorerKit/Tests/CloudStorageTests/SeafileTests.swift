import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import FileOperations
import Testing
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage

@Suite struct SeafileTests {
    private static let token = String(repeating: "a", count: 40)
    private static let rootOID = String(repeating: "b", count: 40)
    private static let directoryOID = String(repeating: "c", count: 40)
    private static let libraryID = "783543dd-f00f-4624-b63a-002d260fc04c"
    private static let owner = "tester@seafile.example"
    private static let installation = "https://seafile.example:8443/team/"
    private static let libraryJSON = """
        {"id":"\(libraryID)","name":"Notes","type":"repo","owner":"\(owner)",
        "encrypted":false,"virtual":false,"permission":"rw","mtime":1712345580}
        """

    // These scripted requests use the injected Debug transport.
    #if DEBUG
    @Test func confirmsSeafileInstallationWithoutSendingSignIn() async throws {
        let route = "api2/server-info/"
        let script = Script([
            .init(route, #"{"version":"13.0.25-pro","features":[]}"#),
            .init(route, #"{"version":"13.0.25\nNot a version"}"#),
            .init(route, "", status: 403),
        ] + Self.connection)
        let session = Self.session(script)
        let installation = try SeafileServer(address: Self.installation)
        #expect(try await session.checkServer(at: installation) == "13.0.25-pro")
        await #expect(throws: SeafileFailure.unexpectedReply) { try await session.checkServer(at: installation) }
        await #expect(throws: SeafileFailure.accessDenied) { try await session.checkServer(at: installation) }
        let page = try await session.connect(to: installation, username: Self.owner, password: "generated-password")
        #expect(page.items.map(\.name) == ["Notes"])
        await #expect(throws: SeafileFailure.changed) { try await session.checkServer(at: installation) }
        await session.disconnect()
        #expect(await script.remaining == 0)
    }

    enum LibraryPropertiesCase: CaseIterable, Sendable { case reported, partial, changedName, changedAccount }

    @Test(arguments: LibraryPropertiesCase.allCases)
    func checksSelectedSeafileLibraryPropertiesWithoutChangingTheServer(_ mode: LibraryPropertiesCase) async throws {
        let account = Step("api2/account/info/", #"{"email":"\#(Self.owner)"}"#)
        let name = mode == .changedName ? "Different" : "Notes"
        let counters = mode == .partial ? #""size":-1,"file_count":"not reported","mtime":-1"#
            : #""size":4096,"file_count":7,"mtime":1712345580"#
        let permission = mode == .partial ? "r" : "rw"
        let details = """
            {"id":"\(Self.libraryID)","name":"\(name)","type":"repo","owner":"self","encrypted":false,
            "permission":"\(permission)","root":"\(Self.rootOID)","head_commit_id":"\(Self.directoryOID)",\(counters)}
            """
        var steps = Self.connection + [account, .init("api2/repos/\(Self.libraryID)/", details)]
        if mode != .changedName {
            steps.append(mode == .changedAccount ? .init("api2/account/info/", #"{"email":"other@seafile.example"}"#) : account)
        }
        let script = Script(steps)
        let session = Self.session(script)
        let page = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner,
            password: "generated-password")
        let selected = try #require(page.items.first)
        if mode == .changedName || mode == .changedAccount {
            await #expect(throws: SeafileFailure.changed) { try await session.libraryProperties(for: selected, in: page) }
        } else {
            let properties = try await session.libraryProperties(for: selected, in: page)
            #expect(properties.byteCount == (mode == .reported ? 4096 : nil))
            #expect(properties.fileCount == (mode == .reported ? 7 : nil))
            #expect(properties.modifiedAt?.timeIntervalSince1970 == (mode == .reported ? 1_712_345_580 : nil))
            #expect(properties.serverAllowsChanges == (mode == .reported))
        }
        await session.disconnect()
        await #expect(throws: SeafileFailure.changed) { try await session.libraryProperties(for: selected, in: page) }
        #expect(await script.remaining == 0)
        #expect(await script.uploads == 0)
        #expect(await script.creates == 0)
    }

    enum FolderTabCase: CaseIterable, Sendable { case library, nested, changedTarget, cancelled }

    enum LibraryHistoryCase: CaseIterable, Sendable { case reported, changedHead, oversized }

    @Test(arguments: LibraryHistoryCase.allCases)
    func readsOneCheckedSeafileLibraryHistoryPage(_ mode: LibraryHistoryCase) async throws {
        let account = Step("api2/account/info/", #"{"email":"\#(Self.owner)"}"#)
        func details(head: String) -> Step {
            .init("api2/repos/\(Self.libraryID)/", #"{"id":"\#(Self.libraryID)","name":"Notes","type":"repo","owner":"self","encrypted":false,"permission":"r","root":"\#(Self.rootOID)","head_commit_id":"\#(head)"}"#)
        }
        let latest = #"{"commit_id":"\#(Self.directoryOID)","time":"2026-11-28T11:00:00Z","description":"Updated   Notes.txt","tags":["Reviewed"],"email":"private@example.test"}"#
        let wrong = #"{"commit_id":"broken","time":"2026-11-28T10:00:00Z","description":"Unidentified"}"#
        let data = mode == .oversized ? Array(repeating: latest, count: 26) : [latest, wrong]
        let report = Step("api/v2.1/repos/\(Self.libraryID)/history/?page=1&per_page=25",
            #"{"data":[\#(data.joined(separator: ","))],"more":true}"#)
        var steps = Self.connection + Self.libraryRootRows("") + [account, details(head: Self.directoryOID), report]
        if mode != .oversized { steps.append(details(head: mode == .changedHead ? Self.rootOID : Self.directoryOID)) }
        if mode == .reported { steps.append(account) }
        let script = Script(steps)
        let session = Self.session(script)
        let catalog = try await session.connect(to: SeafileServer(address: Self.installation),
            username: Self.owner, password: "generated-password")
        await #expect(throws: SeafileFailure.changed) { try await session.libraryHistory(in: catalog) }
        let page = try await session.openFolder(try #require(catalog.items.first), in: catalog)
        if mode == .reported {
            let history = try await session.libraryHistory(in: page)
            #expect(history.libraryName == "Notes" && history.hasEarlierEntries && history.omittedEntries)
            #expect(history.entries.map(\.summary) == ["Updated Notes.txt"] && history.entries.first?.labels == ["Reviewed"])
        } else {
            await #expect(throws: mode == .changedHead ? SeafileFailure.changed : .responseLimit) {
                try await session.libraryHistory(in: page)
            }
        }
        await session.disconnect()
        await #expect(throws: SeafileFailure.changed) { try await session.libraryHistory(in: page) }
        let (remaining, creates, uploads) = await (script.remaining, script.creates, script.uploads)
        #expect(remaining == 0 && creates == 0 && uploads == 0)
    }

    @Test(arguments: FolderTabCase.allCases)
    func folderTabUsesTheCheckedRouteAndKeepsItsOwnVisit(_ scenario: FolderTabCase) async throws {
        let libraries = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let relisted = Self.libraryRootRows(#"{"id":"\#(Self.directoryOID)","name":"Work+Plans","type":"dir"}"#)
        let path = "api2/repos/\(Self.libraryID)/dir/?p=/Work%2BPlans&recursive=0"
        let child = [libraries, Step(path, "[\(Self.fileDetail)]", headers: ["oid": Self.directoryOID, "dir_perm": "r"])]
        var steps = Self.connection
        switch scenario {
        case .library:
            steps += [libraries] + relisted + [libraries] + relisted
        case .nested, .changedTarget:
            let nestedVisits = [relisted, relisted, relisted, child, relisted, relisted]
            steps.append(contentsOf: nestedVisits.joined())
            steps += scenario == .nested ? child : [libraries, .init(path, "[]", headers: ["oid": Self.rootOID, "dir_perm": "r"])]
        case .cancelled:
            steps += relisted
        }
        steps.append(.init("api2/account/info/", #"{"email":"\#(Self.owner)","usage":8,"total":16}"#))
        let script = Script(steps)
        let session = Self.session(script)
        let catalog = try await session.connect(to: SeafileServer(address: Self.installation),
            username: Self.owner, password: "generated-password")
        let library = try #require(catalog.items.first)
        let origin = if scenario == .library { catalog } else { try await session.openFolder(library, in: catalog) }
        let item = try #require(origin.items.first)
        #expect(origin.canOpenFolderInNewTab(item))
        if scenario == .changedTarget || scenario == .cancelled {
            await #expect(throws: SeafileFailure.changed) {
                try await session.openFolderInNewTab(item, in: origin, confirming: { scenario != .cancelled })
            }
        } else {
            let newTab = try await session.openFolderInNewTab(item, in: origin)
            #expect(newTab.matches(item, from: origin) && !newTab.page.canUploadNewFile)
            #expect(newTab.page.folder.connectionID != origin.folder.connectionID
                && newTab.page.path.map(\.name) == (scenario == .library ? ["Seafile", "Notes"] : ["Seafile", "Notes", "Work+Plans"]))
            await #expect(throws: SeafileFailure.changed) { try await newTab.session.list(origin.folder) }
            await newTab.session.disconnect()
        }
        _ = try await session.checkStorage(in: origin)
        await session.disconnect()
        #expect(await script.remaining == 0)
    }

    enum TrashCoverage: CaseIterable, Sendable { case complete, bounded, lostLibrary }

    @Test(arguments: TrashCoverage.allCases)
    func libraryTrashUsesBoundedPagesAndKeepsTheDisplayedLibrary(_ coverage: TrashCoverage) async throws {
        let group = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let directory = "api2/repos/\(Self.libraryID)/dir/?p=/&recursive=0"
        let path = "api/v2.1/repos/\(Self.libraryID)/trash/?path=/&show_days=90"
        let first = """
            {"data":[{"obj_name":"Earlier.txt","parent_dir":"/Drafts/","is_dir":false,
            "deleted_time":"2026-11-24T11:00:00Z","size":7}],"more":true,"scan_stat":"next+page"}
            """
        let last = """
            {"data":[{"obj_name":"Empty folder","parent_dir":"/","is_dir":true,
            "deleted_time":"2026-11-25T10:00:00.125Z","size":""}],"more":false,"scan_stat":null}
            """
        let partial = last.replacingOccurrences(of: #""more":false,"scan_stat":null"#, with: #""more":true,"scan_stat":"next+page""#)
        let script = Script(Self.connection + [
            group,
            .init(directory, "[]", headers: ["oid": Self.rootOID, "dir_perm": "rw"]),
            group,
            .init(path, first),
            .init(path + "&scan_stat=next%2Bpage", coverage == .bounded ? partial : last),
            coverage == .lostLibrary ? .init("api2/repos/?type=mine", "[]") : group,
        ])
        let session = Self.session(script)
        let root = try await session.connect(to: SeafileServer(address: Self.installation),
            username: Self.owner, password: "generated-password")
        await #expect(throws: SeafileFailure.changed) { try await session.libraryTrash(in: root) }
        let page = try await session.openFolder(try #require(root.items.first), in: root)
        await #expect(throws: SeafileFailure.changed) { try await session.libraryTrash(in: root) }
        if coverage == .lostLibrary {
            await #expect(throws: SeafileFailure.changed) { try await session.libraryTrash(in: page) }
        } else {
            let result = try await session.libraryTrash(in: page)
            #expect(result.libraryName == "Notes" && result.isIncomplete == (coverage == .bounded))
            #expect(result.items.map(\.name) == ["Empty folder", "Earlier.txt"])
            #expect(result.items.map(\.originalFolder) == ["/", "/Drafts"])
            #expect(result.items.map(\.isFolder) == [true, false])
            #expect(result.items.map(\.byteCount) == [nil, 7])
        }
        #expect(await script.remaining == 0)
    }

    enum TrashFormerFolder: CaseIterable, Sendable { case located, changedTrash, missingFolder, replacedFolder, cancelled }

    @Test(arguments: TrashFormerFolder.allCases)
    func opensOnlyACheckedSeafileTrashFormerFolder(_ scenario: TrashFormerFolder) async throws {
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let path = "api/v2.1/repos/\(Self.libraryID)/trash/?path=/&show_days=90"
        let commit = String(repeating: "d", count: 40)
        let item = #"""
            {"obj_name":"Earlier.txt","parent_dir":"/Work+Plans/","is_dir":false,"size":41943040,
             "deleted_time":"2026-11-24T11:00:00Z","commit_id":"\#(commit)"}
            """#
        func trash(_ items: String) -> [Step] {
            [library, .init(path, #"{"data":[\#(items)],"more":false}"#), library]
        }
        let parent = Self.libraryRootRows(#"{"id":"\#(Self.directoryOID)","name":"Work+Plans","type":"dir"}"#)
        let childPath = "api2/repos/\(Self.libraryID)/dir/?p=/Work%2BPlans&recursive=0"
        let child = [library, Step(childPath, "[\(Self.fileDetail)]", headers: ["oid": Self.directoryOID, "dir_perm": "r"])]
        var steps = Self.connection + parent + trash(item)
        if scenario != .cancelled {
            steps += trash(item)
            if scenario == .missingFolder {
                steps += Self.libraryRootRows("")
            } else {
                steps += parent + child + parent
                steps += trash(scenario == .changedTrash ? "" : item)
                if scenario == .located { steps += child }
                else if scenario == .replacedFolder {
                    steps += [library, .init(childPath, "[]", headers: ["oid": Self.rootOID, "dir_perm": "r"])]
                }
            }
        }
        steps.append(.init("api2/account/info/", #"{"email":"\#(Self.owner)","usage":8,"total":16}"#))
        let transport = Script(steps)
        let session = Self.session(transport)
        let catalog = try await session.connect(to: SeafileServer(address: Self.installation),
            username: Self.owner, password: "generated-password")
        let origin = try await session.openFolder(try #require(catalog.items.first), in: catalog)
        let report = try await session.libraryTrash(in: origin)
        let selected = try #require(report.items.first)
        #expect(selected.canOpenFormerFolder && !selected.canDownload && !selected.canDownloadFolder)
        if scenario == .located {
            let tab = try await session.openFormerFolder(for: selected.id, from: report, in: origin)
            #expect(tab.matchesFormerFolder(selected, from: report, in: origin) && !tab.page.canUploadNewFile)
            #expect(tab.page.path.map(\.name) == ["Seafile", "Notes", "Work+Plans"])
            #expect(tab.page.folder.connectionID != origin.folder.connectionID)
            await tab.session.disconnect()
        } else {
            await #expect(throws: SeafileFailure.changed) {
                try await session.openFormerFolder(for: selected.id, from: report, in: origin, confirming: { scenario != .cancelled })
            }
        }
        _ = try await session.checkStorage(in: origin)
        await session.disconnect()
        #expect(await transport.remaining == 0)
        #expect(await transport.uploads == 0)
        #expect(await transport.creates == 0)
    }

    enum StarredItemRead: CaseIterable, Sendable { case located, removed, replaced }

    @Test(arguments: StarredItemRead.allCases)
    func locatesOnlyCurrentSeafileStarredItemWithoutReadingItsBody(_ mode: StarredItemRead) async throws {
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let root = Self.libraryRootRows(#"{"type":"dir","name":"Reports","id":"\#(Self.directoryOID)","mtime":1712345580}"#)
        let childPath = "api2/repos/\(Self.libraryID)/dir/?p=/Reports&recursive=0"
        func child(_ file: String) -> [Step] {
            [library, Step(childPath, "[\(file)]", headers: ["oid": Self.directoryOID, "dir_perm": "rw"])]
        }
        func star(_ path: String, name: String, folder: Bool = false, deleted: Bool = false,
                  library: String = Self.libraryID) -> String {
            #"{"repo_id":"\#(library)","repo_encrypted":false,"is_dir":\#(folder),"path":"\#(path)","obj_name":"\#(name)","mtime":"2024-04-05T19:33:00+00:00","deleted":\#(deleted),"user_email":"fixture@example.test"}"#
        }
        let selected = star("/Reports/" + Self.fileName, name: Self.fileName)
        let folder = star("/Reports/", name: "Reports", folder: true)
        let invalid = [
            star("/Retired.txt", name: "Retired.txt", deleted: true),
            star("/../Other.txt", name: "Other.txt"),
            star("/", name: "Notes", folder: true),
            star("/Elsewhere.txt", name: "Elsewhere.txt", library: "6d809559-f729-43cc-8f9e-34dbbbc95d68")
        ]
        func stars(_ rows: [String]) -> [Step] {
            [library, Step("api/v2.1/starred-items/", "{\"starred_item_list\":[\(rows.joined(separator: ","))]}")]
        }
        var steps = Self.connection + root + stars([selected, folder] + invalid)
        steps += stars([selected]) + root + child(Self.fileDetail) + root
        steps += stars(mode == .removed ? [folder] : [selected])
        if mode != .removed {
            let replaced = Self.fileDetail.replacingOccurrences(of: Self.fileID, with: String(repeating: "e", count: 40))
            steps += child(mode == .replaced ? replaced : Self.fileDetail)
        }
        let wire = Script(steps)
        let session = Self.session(wire)
        let home = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner, password: "generated-password")
        let page = try await session.openFolder(try #require(home.items.first), in: home)
        let report = try await session.starredItems(in: page)
        #expect(report.isIncomplete)
        #expect(report.items.map(\.name) == ["Reports", Self.fileName])
        #expect(report.items.map(\.containingFolder) == ["Notes", "Notes / Reports"])
        let item = try #require(report.items.last)
        if mode == .located {
            let result = try await session.showStarredItem(item.id, in: report, from: page)
            #expect(result.page.items.first(where: { $0.id == result.selectedID })?.name == Self.fileName)
            await #expect(throws: SeafileFailure.changed) { _ = try await session.showStarredItem(item.id, in: report, from: page) }
        } else {
            await #expect(throws: SeafileFailure.changed) { _ = try await session.showStarredItem(item.id, in: report, from: page) }
        }
        #expect(await wire.remaining == 0)
    }

    enum StarChangeCase: CaseIterable, Sendable { case added, removed, readOnly, cancelled, replaced, changedStar, lostReply }

    @Test(arguments: StarChangeCase.allCases)
    func changesOneSeafileStarAndConfirmsTheAccountList(_ scenario: StarChangeCase) async throws {
        let path = "api/v2.1/starred-items/"
        let form = "repo_id=\(Self.libraryID)&path=/Notes%2BOne.txt"
        let row = #"{"repo_id":"\#(Self.libraryID)","path":"/\#(Self.fileName)","obj_name":"\#(Self.fileName)","is_dir":false,"deleted":false,"repo_encrypted":false,"mtime":"2024-04-05T19:33:00+00:00"}"#
        func stars(_ active: Bool, file: String = Self.fileDetail) -> [Step] {
            [Step(path, "{\"starred_item_list\":[\(active ? row : "")]}")] + Self.libraryRootRows(file)
        }
        let initial = scenario == .removed
        let submitted = [.added, .removed, .lostReply].contains(scenario)
        var steps = Self.withFile
        if scenario != .readOnly { steps += stars(initial) }
        if scenario != .readOnly && scenario != .cancelled {
            let file = scenario == .replaced ? Self.fileDetail.replacingOccurrences(of: Self.fileID, with: String(repeating: "8", count: 40))
                : Self.fileDetail
            steps += stars(scenario == .changedStar || initial, file: file)
        }
        if submitted {
            steps.append(initial ? .init(path + "?" + form, #"{"success":true}"#)
                : .init(path, row, status: scenario == .lostReply ? 503 : 200, creating: form))
            if scenario != .lostReply { steps += stars(!initial) }
        }
        let script = Script(steps)
        let session = Self.session(script)
        let home = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner,
            password: "generated-password", allowingUploads: true, allowingNewItems: scenario != .readOnly)
        let page = try await session.openFolder(try #require(home.items.first), in: home)
        let selected = try #require(page.items.first)
        if scenario == .readOnly {
            #expect(!page.canChangeStar(selected))
            await #expect(throws: SeafileFailure.changed) { try await session.reviewStar(for: selected, in: page) }
        } else {
            let review = try await session.reviewStar(for: selected, in: page)
            #expect(review.isStarred == initial)
            if submitted {
                let outcome = try await session.changeStar(review, in: page)
                #expect(outcome == (scenario == .lostReply ? .needsReview : .verified(isStarred: !initial)))
            } else {
                await #expect(throws: SeafileFailure.changed) {
                    try await session.changeStar(review, in: page) { scenario != .cancelled }
                }
            }
            await #expect(throws: SeafileFailure.changed) { try await session.changeStar(review, in: page) }
        }
        #expect(await script.remaining == 0)
        let posts = await script.creates, removals = await script.starRemovals
        #expect(posts + removals == (submitted ? 1 : 0))
    }

    enum TrashDownload: CaseIterable, Sendable { case verified, changedBefore, changeAfter, wrongTicket, duplicate, stopped, occupied }

    @Test(arguments: TrashDownload.allCases)
    func downloadsOneCheckedSeafileTrashVersionWithoutRestoringIt(_ mode: TrashDownload) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let history = area.appendingPathComponent("history")
        let operations = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let destination = area.appendingPathComponent("Checked Copy.txt")
        let bytes = "Historical generated bytes.\n", original = Data("Occupied fixture".utf8)
        if mode == .occupied { try original.write(to: destination, options: .withoutOverwriting) }
        let commit = String(repeating: "1", count: 40)
        let object = String(repeating: "e", count: 40)
        let row = #"{"obj_name":"Retired+Note.txt","parent_dir":"/Old Drafts/","is_dir":false,"deleted_time":"2026-11-24T10:00:00Z","size":\#(bytes.utf8.count),"commit_id":"\#(commit)","obj_id":"\#(object)"}"#
        let folder = #"{"obj_name":"Earlier Folder","parent_dir":"/","is_dir":true,"deleted_time":"2026-11-24T09:00:00Z","size":""}"#
        let catalog = "api/v2.1/repos/\(Self.libraryID)/trash/?path=/&show_days=90"
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        func trash(_ items: String) -> [Step] {
            [library, Step(catalog, "{\"data\":[\(items)],\"more\":false,\"scan_stat\":null}"), library]
        }
        let file = Self.fileRoute + "/revision/?p=/Old%20Drafts/Retired%2BNote.txt&commit_id=" + commit
        let media = "/seafhttp/files/generated-trash-ticket/Retired%2BNote.txt"
        var steps = Self.connection + Self.libraryRootRows(Self.fileDetail) + trash(row + "," + folder)
        if [.verified, .changeAfter, .wrongTicket].contains(mode) {
            steps += trash(row) + [Step(file, "\"\(Self.serverOrigin)\(media)\"", headers: ["oid": mode == .wrongTicket ? Self.fileID : object])]
            if mode != .wrongTicket { steps += [Step(media, bytes, media: true)] + trash(mode == .changeAfter ? folder : row) }
        } else if mode == .changedBefore || mode == .duplicate {
            steps += trash(mode == .duplicate ? row + "," + row : folder)
        }
        let wire = Script(steps), session = Self.session(wire)
        let home = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner, password: "generated-password")
        let page = try await session.openFolder(try #require(home.items.first), in: home)
        let report = try await session.libraryTrash(in: page)
        let selected = try #require(report.items.first)
        #expect(report.items.map(\.canDownload) == [true, false])
        await #expect(throws: SeafileFailure.changed) {
            _ = try await session.prepareTrashDownload(try #require(report.items.last).id, from: report, in: page,
                to: destination, using: operations, chosenCloudRoots: [], retaining: true)
        }
        let prepare = {
            try await session.prepareTrashDownload(selected.id, from: report, in: page, to: destination,
                using: operations, chosenCloudRoots: [], retaining: true) { mode != .stopped }
        }
        if mode == .verified {
            let plan = try await prepare()
            let output = await operations.performReceivedFile(plan)
            #expect(output.result.disposition == .succeeded)
            #expect(try Data(contentsOf: destination) == Data(bytes.utf8))
            #expect(try destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let closed = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            let undone = await closed.undo(recordID: try #require(output.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: destination.path))
        } else if mode == .stopped || mode == .occupied {
            await #expect(throws: mode == .stopped ? FileOperationFailure.sourceChanged : .conflict) { _ = try await prepare() }
            if mode == .occupied { #expect(try Data(contentsOf: destination) == original) }
        } else {
            await #expect(throws: SeafileFailure.changed) { _ = try await prepare() }
            #expect(!FileManager.default.fileExists(atPath: destination.path))
        }
        let counts = await (wire.remaining, wire.uploads, wire.creates)
        #expect(counts == (0, 0, 0))
    }

    enum TrashComparison: CaseIterable, Sendable { case compared, missing, replaced, ambiguous, stopped }

    @Test(arguments: TrashComparison.allCases)
    func comparesOneSeafileTrashEntryWithTheCurrentFileAtItsFormerPath(_ scenario: TrashComparison) async throws {
        let removed = "Earlier notes.\n", present = "Current notes.\n"
        let commit = String(repeating: "1", count: 40)
        let removedID = String(repeating: "e", count: 40)
        let path = "api/v2.1/repos/\(Self.libraryID)/trash/?path=/&show_days=90"
        let item = #"{"obj_name":"Notes.txt","parent_dir":"/Former/","is_dir":false,"deleted_time":"2026-11-24T10:00:00Z","size":\#(removed.utf8.count),"commit_id":"\#(commit)","obj_id":"\#(removedID)"}"#
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        func trash(_ items: String) -> [Step] {
            [library, .init(path, #"{"data":[\#(items)],"more":false}"#), library]
        }
        let root = Self.libraryRootRows(#"{"id":"\#(Self.directoryOID)","name":"Former","type":"dir"}"#)
        let current = #"{"type":"file","id":"\#(Self.fileID)","name":"Notes.txt","size":\#(present.utf8.count),"mtime":1712345580,"permission":"r"}"#
        func resolved(with rows: String) -> [Step] {
            root + [library, .init("api2/repos/\(Self.libraryID)/dir/?p=/Former&recursive=0", "[\(rows)]",
                headers: ["oid": Self.directoryOID, "dir_perm": "r"])] + root
        }
        var steps = Self.connection + root + trash(item)
        if scenario == .ambiguous {
            steps += trash(item + "," + item)
        } else if scenario != .stopped {
            steps += trash(item) + resolved(with: scenario == .missing ? "" : current)
            if scenario != .missing {
                let media = "/seafhttp/files/generated-comparison-trash/Notes.txt"
                let route = Self.fileRoute + "/revision/?p=/Former/Notes.txt&commit_id=" + commit
                steps += [.init(route, "\"\(Self.serverOrigin)\(media)\"", headers: ["oid": removedID]), .init(media, removed, media: true)]
                steps += Self.readGeneratedCopy("Notes.txt", metadata: current, body: present, encodedDirectory: "Former")
                steps += trash(item) + resolved(with: scenario == .replaced
                    ? current.replacingOccurrences(of: Self.fileID, with: removedID) : current)
            }
        }
        let script = Script(steps), session = Self.session(script)
        let catalog = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner, password: "generated-password")
        let page = try await session.openFolder(try #require(catalog.items.first), in: catalog)
        let report = try await session.libraryTrash(in: page)
        let row = try #require(report.items.first)
        #expect(row.canCompareText)
        if scenario == .compared {
            let result = try await session.compareTrashText(row.id, from: report, in: page)
            #expect(result.left.encoded == Data(removed.utf8))
            #expect(result.right.encoded == Data(present.utf8))
        } else {
            await #expect(throws: scenario == .missing ? SeafileFailure.missingFormerFile : .changed) {
                try await session.compareTrashText(row.id, from: report, in: page, confirming: { scenario != .stopped })
            }
        }
        #expect(await (script.remaining, script.uploads, script.creates) == (0, 0, 0))
    }

    enum TrashFolderDownload: CaseIterable, Sendable {
        case verified, occupied, stopped, wrongParent, caseCollision, changedRootBeforeRead, changedRootAfterRead, wrongTicket
    }

    @Test(arguments: TrashFolderDownload.allCases)
    func downloadsOnlyTheSelectedHistoricalSeafileFolder(_ scenario: TrashFolderDownload) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = directory.appendingPathComponent("History")
        let destination = directory.appendingPathComponent("Copied Folder")
        let operations = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        if scenario == .occupied { try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false) }
        let commit = String(repeating: "1", count: 40), folder = String(repeating: "2", count: 40)
        let replacement = String(repeating: "3", count: 40), empty = String(repeating: "0", count: 40)
        let original = "/Old Drafts/Earlier Folder/"
        let body = "Selected historical folder member.\n"
        let row = #"{"obj_name":"Earlier Folder","parent_dir":"/Old Drafts/","is_dir":true,"deleted_time":"2026-11-24T09:00:00Z","size":"","obj_id":"","commit_id":"\#(commit)"}"#
        let catalog = "api/v2.1/repos/\(Self.libraryID)/trash/?path=/&show_days=90"
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let trash = [library, Step(catalog, #"{"data":[\#(row)],"more":false}"#), library]
        let snapshotRoute = "api/v2.1/repos/\(Self.libraryID)/commits/\(commit)/dir/?path="
        func entry(_ name: String, parent: String, object: String, bytes: Int? = nil) -> String {
            let fileFields = bytes.map { #","size":\#($0)"# } ?? ""
            return #"{"name":"\#(name)","parent_dir":"\#(parent)","obj_id":"\#(object)","type":"\#(bytes == nil ? "dir" : "file")"\#(fileFields)}"#
        }
        func listing(_ path: String, _ members: [String]) -> Step {
            .init(snapshotRoute + path, #"{"dirent_list":[\#(members.joined(separator: ","))]}"#)
        }
        let rootName = "Earlier Folder", parent = "/Old Drafts/"
        let parentListing = listing("/Old%20Drafts/", [entry(rootName, parent: parent, object: folder)])
        let replaced = listing("/Old%20Drafts/", [entry(rootName, parent: parent, object: replacement)])
        let file = entry("A+.txt", parent: original, object: Self.fileID, bytes: body.utf8.count)
        let zero = entry("Zero.txt", parent: original, object: empty, bytes: 0)
        let nested = entry("Empty", parent: original, object: empty)
        let members = listing("/Old%20Drafts/Earlier%20Folder/", [nested, zero, file])
        let emptyListing = listing("/Old%20Drafts/Earlier%20Folder/Empty/", [])
        func inventory(_ parent: Step? = nil) -> [Step] {
            trash + [parent ?? parentListing, members, emptyListing] + trash
        }
        let historyFile = Self.fileRoute + "/revision/?p=/Old%20Drafts/Earlier%20Folder/"
        let media = "/seafhttp/files/generated-trash-tree/A%2B.txt"
        let zeroMedia = "/seafhttp/files/generated-trash-zero/Zero.txt"
        let ticket = Step(historyFile + "A%2B.txt&commit_id=" + commit, "\"\(Self.serverOrigin)\(media)\"",
            headers: ["oid": scenario == .wrongTicket ? replacement : Self.fileID])
        var steps = Self.connection + Self.libraryRootRows(Self.fileDetail) + trash
        switch scenario {
        case .wrongParent:
            steps += trash + [listing("/Old%20Drafts/", [entry(rootName, parent: "/Wrong/", object: folder)])]
        case .caseCollision:
            let colliding = entry("a+.TXT", parent: original, object: replacement, bytes: body.utf8.count)
            steps += trash + [parentListing, listing("/Old%20Drafts/Earlier%20Folder/", [file, colliding])]
        case .verified, .wrongTicket, .changedRootAfterRead:
            steps += inventory() + inventory() + [ticket]
            if scenario != .wrongTicket {
                steps += [Step(media, body, media: true),
                    Step(historyFile + "Zero.txt&commit_id=" + commit, "\"\(Self.serverOrigin)\(zeroMedia)\"", headers: ["oid": empty]),
                    Step(zeroMedia, "", media: true)]
                steps += inventory(scenario == .changedRootAfterRead ? replaced : parentListing)
            }
        case .changedRootBeforeRead: steps += inventory() + inventory(replaced)
        case .occupied, .stopped: steps += inventory()
        }
        let wire = Script(steps), session = Self.session(wire)
        let root = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner, password: "generated-password")
        let page = try await session.openFolder(try #require(root.items.first), in: root)
        let report = try await session.libraryTrash(in: page)
        let selected = try #require(report.items.first)
        #expect(selected.canDownloadFolder && !selected.canDownload)
        if scenario == .wrongParent || scenario == .caseCollision {
            let failure: SeafileFailure = scenario == .wrongParent ? .changed : .folderDownloadUnavailable
            await #expect(throws: failure) { _ = try await session.inspectTrashFolderDownload(selected.id, from: report, in: page) }
        } else {
            let plan = try await session.inspectTrashFolderDownload(selected.id, from: report, in: page)
            #expect(plan.name == rootName && plan.fileCount == 2 && plan.folderCount == 1 && plan.logicalBytes == Int64(body.utf8.count))
            let prepare = {
                try await session.prepareTrashFolderDownload(plan, in: page, to: destination, using: operations,
                    chosenCloudRoots: [], retaining: true, confirming: { scenario != .stopped })
            }
            if scenario == .verified {
                let write = try await prepare()
                let outcome = await operations.performReceivedDirectory(write)
                #expect(outcome.result.disposition == .succeeded)
                let first = destination.appendingPathComponent("A+.txt"), blank = destination.appendingPathComponent("Zero.txt")
                #expect(try Data(contentsOf: first) == Data(body.utf8))
                #expect(try Data(contentsOf: blank).isEmpty)
                #expect(try first.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
                #expect(try FileManager.default.contentsOfDirectory(atPath: destination.appendingPathComponent("Empty").path).isEmpty)
                let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
                let undone = await cold.undo(recordID: try #require(outcome.recordID))
                #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: destination.path))
            } else if scenario == .occupied || scenario == .stopped {
                await #expect(throws: scenario == .occupied ? FileOperationFailure.conflict : .sourceChanged) { _ = try await prepare() }
                if scenario == .occupied { #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty) }
            } else {
                await #expect(throws: SeafileFailure.changed) { _ = try await prepare() }
            }
        }
        if scenario != .occupied { #expect(!FileManager.default.fileExists(atPath: destination.path)) }
        #expect(await (wire.remaining, wire.uploads, wire.creates) == (0, 0, 0))
    }

    @Test func challengesThenChecksTheSameDeviceAndShowsOnlyOwnedLibraries() async throws {
        let other = Self.libraryJSON.replacingOccurrences(of: Self.owner, with: "another@seafile.example")
        let encrypted = Self.libraryJSON.replacingOccurrences(of: "\"encrypted\":false", with: "\"encrypted\":true")
        let script = Script([
            .init("api2/auth-token/", "", status: 400, headers: ["X-Seafile-OTP": "required"]),
            .init("api2/auth-token/", #"{"token":"\#(Self.token)"}"#, code: "123456"),
            .init("api2/account/info/", #"{"email":"\#(Self.owner)"}"#),
            .init("api2/repos/?type=mine", "[\(Self.libraryJSON),\(other),\(encrypted)]"),
        ])
        let session = Self.session(script)
        let server = try SeafileServer(address: Self.installation)
        await #expect(throws: SeafileFailure.changed) { try await session.verify(code: "123456") }
        await #expect(throws: SeafileFailure.verificationRequired) {
            try await session.connect(to: server, username: Self.owner, password: "generated-password")
        }
        await #expect(throws: SeafileFailure.verificationRequired) { try await session.verify(code: "short") }
        #expect(await script.remaining == 3)
        let page = try await session.verify(code: "123456")
        #expect(page.folder.isRoot && page.serverName == "seafile.example" && page.isIncomplete)
        #expect(page.items.map(\.name) == ["Notes"] && page.items.first?.isFolder == true)
        #expect(await script.remaining == 0)
    }

    @Test func opensTheExactDirectoryVersionAndRejectsUnsafeOrStalePaths() async throws {
        let directory = "api2/repos/\(Self.libraryID)/dir/"
        let listing = """
            [{"type":"dir","name":"Work+Plans","id":"\(Self.directoryOID)","mtime":1712345580},
            {"type":"dir","name":"%2e%2e","id":"\(Self.directoryOID)"}]
            """
        let child = directory + "?p=/Work%2BPlans&recursive=0"
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let script = Script(Self.connection + [
            library, .init(directory + "?p=/&recursive=0", listing, headers: ["oid": Self.rootOID, "dir_perm": "rw"]),
            library, .init(child, "[]", headers: ["oid": Self.directoryOID, "dir_perm": "r"]),
            library, .init(child, "[]", headers: ["oid": Self.rootOID, "dir_perm": "r"]),
        ])
        let session = Self.session(script)
        let page = try await session.connect(to: SeafileServer(address: Self.installation),
            username: Self.owner, password: "generated-password")
        let libraryPage = try await session.openFolder(try #require(page.items.first), in: page)
        #expect(libraryPage.items.map(\.name) == ["Work+Plans"] && libraryPage.isIncomplete)
        let selected = try #require(libraryPage.items.first)
        let nested = try await session.openFolder(selected, in: libraryPage)
        #expect(nested.path.map(\.name) == ["Seafile", "Notes", "Work+Plans"])
        await #expect(throws: SeafileFailure.changed) { try await session.openFolder(selected, in: libraryPage) }
        await #expect(throws: SeafileFailure.changed) { try await session.list(nested.folder) }
        await session.disconnect()
        await #expect(throws: SeafileFailure.changed) { try await session.list(nested.folder) }
        #expect(await script.remaining == 0)
    }

    enum FolderRefresh: CaseIterable, Sendable { case refreshed, changedDuringReview, renamed, stopped }

    @MainActor @Test(arguments: FolderRefresh.allCases)
    func explicitFolderRefreshRebindsOnlyTheSameNamedSeafilePath(_ scenario: FolderRefresh) async throws {
        let base = "api2/repos/\(Self.libraryID)/dir/"
        let childPath = base + "?p=/Work%2BPlans&recursive=0"
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let childVersion = String(repeating: "e", count: 40)
        let newRoot = String(repeating: "f", count: 40)
        func directories(_ name: String, _ version: String, in rootVersion: String) -> [Step] {
            Self.libraryRootRows(#"{"type":"dir","name":"\#(name)","id":"\#(version)","mtime":1712345580}"#,
                version: rootVersion)
        }
        let initial = directories("Work+Plans", Self.directoryOID, in: Self.rootOID)
        var steps = Self.connection + initial + [library, .init(childPath, "[]", headers: ["oid": Self.directoryOID, "dir_perm": "r"])]
        if scenario != .stopped {
            let names = directories(scenario == .renamed ? "Other+Plans" : "Work+Plans", childVersion, in: newRoot)
            steps += names
            if scenario != .renamed {
                steps += [library, .init(childPath, "[\(Self.fileDetail)]", headers: ["oid": childVersion, "dir_perm": "r"])]
                steps += scenario == .changedDuringReview ? initial : names
            }
        }
        let script = Script(steps)
        let session = Self.session(script)
        let home = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner, password: "generated-password")
        let root = try await session.openFolder(try #require(home.items.first), in: home)
        let original = try await session.openFolder(try #require(root.items.first), in: root)
        if scenario == .refreshed {
            let next = try await session.refreshFolder(original.folder) { true }
            #expect(next.folder != original.folder && next.path.map(\.name) == original.path.map(\.name))
            #expect(next.directoryVersion == childVersion && next.items.map(\.name) == [Self.fileName])
            var tab = BrowserTab(location: .seafile(root.folder))
            tab.navigate(to: .seafile(original.folder))
            let visit = tab.historyEntryID
            let wrong = tab.updateSeafileFolderVersion(original.folder, to: root.folder)
            let accepted = tab.updateSeafileFolderVersion(original.folder, to: next.folder)
            #expect(!wrong && accepted)
            #expect(tab.location == .seafile(next.folder) && tab.historyEntryID == visit && tab.canGoBack && !tab.canGoForward)
            let stale = tab.updateSeafileFolderVersion(original.folder, to: next.folder)
            #expect(!stale)
        } else {
            await #expect(throws: SeafileFailure.changed) {
                try await session.refreshFolder(original.folder) { scenario != .stopped }
            }
        }
        #expect(await script.remaining == 0)
    }

    @Test func disconnectRetiresThePendingVerificationAndRejectsUntrustedInstallationURLs() async throws {
        for address in ["http://seafile.example", "https://user@seafile.example", "https://seafile.example/?a=b",
                        "https://seafile.example/api/%2f/"] {
            #expect(throws: SeafileFailure.invalidAddress) { try SeafileServer(address: address) }
        }
        let script = Script([.init("api2/auth-token/", "", status: 400, headers: ["X-Seafile-OTP": "required"])])
        let session = Self.session(script)
        await #expect(throws: SeafileFailure.verificationRequired) {
            try await session.connect(to: SeafileServer(address: Self.installation),
                username: Self.owner, password: "generated-password")
        }
        await session.disconnect()
        await #expect(throws: SeafileFailure.changed) { try await session.verify(code: "123456") }
        #expect(await script.remaining == 0)
    }

    @Test func browserAddressChecksTheDisplayedFileWithoutFetchingMedia() async throws {
        let name = "Résumé % + &.txt"
        let file = Self.fileDetail.replacingOccurrences(of: Self.fileName, with: name)
        let substituted = file.replacingOccurrences(of: Self.fileID, with: Self.directoryOID)
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let directory = "api2/repos/\(Self.libraryID)/dir/"
        let child = #"{"type":"dir","name":"Work+Plans","id":"\#(Self.directoryOID)"}"#
        let detail = Self.fileRoute + "/detail/?p=/Work%2BPlans/R%C3%A9sum%C3%A9%20%25%20%2B%20%26.txt"
        let script = Script(Self.connection + [
            library, .init(directory + "?p=/&recursive=0", "[\(child)]", headers: ["oid": Self.rootOID, "dir_perm": "r"]),
            library, .init(directory + "?p=/Work%2BPlans&recursive=0", "[\(file)]",
                           headers: ["oid": Self.directoryOID, "dir_perm": "r"]),
            library, .init(detail, file), library, .init(detail, substituted),
        ])
        let session = Self.session(script)
        let home = try await session.connect(to: SeafileServer(address: Self.installation),
            username: Self.owner, password: "generated-password")
        let root = try await session.openFolder(try #require(home.items.first), in: home)
        let folder = try #require(root.items.first)
        #expect(!folder.canOpenInBrowser)
        let nested = try await session.openFolder(folder, in: root)
        let row = try #require(nested.items.first)
        #expect(row.canOpenInBrowser)
        let link = try await session.selectedBrowserAddress(for: row, in: nested)
        #expect(link.absoluteString == Self.installation + "lib/\(Self.libraryID)/file/Work%2BPlans/R%C3%A9sum%C3%A9%20%25%20%2B%20%26.txt")
        await #expect(throws: SeafileFailure.changed) { try await session.selectedBrowserAddress(for: row, in: nested) }
        await #expect(throws: SeafileFailure.changed) { try await session.selectedBrowserAddress(for: row, in: root) }
        #expect(await script.remaining == 0)
    }

    @Test func filenameSearchWalksOnlyCheckedMetadataAndRevealsTheExactResult() async throws {
        let endpoint = "api2/repos/\(Self.libraryID)/dir/"
        let folder = #"{"type":"dir","name":"Work+Plans","id":"\#(Self.directoryOID)"}"#
        let unsupported = #"{"type":"file","name":"+[%] Incomplete.txt","id":"\#(Self.token)"}"#
        let target = #"{"type":"file","name":"Résumé +[%].txt","id":"\#(Self.token)","size":4,"mtime":1712345580}"#
        let replacement = target.replacingOccurrences(of: Self.token, with: Self.rootOID)
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let root = Step(endpoint + "?p=/&recursive=0", "[\(folder),\(unsupported)]",
            headers: ["oid": Self.rootOID, "dir_perm": "r"])
        let nested = Step(endpoint + "?p=/Work%2BPlans&recursive=0", "[\(target)]",
            headers: ["oid": Self.directoryOID, "dir_perm": "r"])
        let replaced = Step(endpoint + "?p=/Work%2BPlans&recursive=0", "[\(replacement)]",
            headers: ["oid": Self.directoryOID, "dir_perm": "r"])
        let script = Script(Self.connection + [library, root, library, root, library, nested, library, root,
            library, replaced, library, root, library, nested, library, root])
        let session = Self.session(script)
        let home = try await session.connect(to: SeafileServer(address: Self.installation),
            username: Self.owner, password: "generated-password")
        await #expect(throws: SeafileFailure.changed) { try await session.findNames("plain", in: home) }
        let start = try await session.openFolder(try #require(home.items.first), in: home)
        #expect(!SeafileSession.acceptsNameSearch(" \t\n "))
        #expect(!SeafileSession.acceptsNameSearch(String(repeating: "x", count: 129)))
        let search = try await session.findNames(" +[%] ", in: start)
        #expect(search.folder.nameSearch == "+[%]" && search.path.map(\.name) == ["Seafile", "Notes", "Name Search"])
        #expect(search.isIncomplete && !search.canCreateNewItem && !search.canUploadNewFile)
        let result = try #require(search.items.first)
        #expect(search.items.count == 1 && result.name == "Résumé +[%].txt" && result.containingPath == "Notes / Work+Plans")
        #expect(!result.canDownload && !result.canReadText && !result.canOpenInBrowser && result.folder == nil)
        await #expect(throws: SeafileFailure.changed) { try await session.selectedBrowserAddress(for: result, in: search) }
        await #expect(throws: SeafileFailure.changed) { try await session.readText(result, in: search) }
        await #expect(throws: SeafileFailure.changed) { try await session.openContainingFolder(result, in: search) }
        let opened = try await session.openContainingFolder(result, in: search)
        #expect(opened.page.folder.name == "Work+Plans" && opened.page.folder.nameSearch == nil)
        #expect(opened.page.items.first?.id == opened.selectedID && opened.page.items.first?.canReadText == true)
        #expect(await script.remaining == 0)
    }

    @Test func explicitlySavedDeviceTokenReopensOnlyTheSameInstallationAndAccount() async throws {
        let backend = GeneratedLoginKeychain()
        let vault = SeafileSavedConnection(backend: backend)
        let script = Script(Self.connection)
        let session = Self.session(script)
        let page = try await session.connect(to: SeafileServer(address: Self.installation),
            username: Self.owner, password: "generated-password")
        #expect(try await vault.hasSavedConnection() == false)
        let shortcut = try await session.rememberConnection(in: vault, nickname: "  Team Files  ")
        #expect(try await vault.hasSavedConnection())
        #expect(shortcut.nickname == "Team Files" && page.reconnectIdentity.accountLabel == Self.owner)
        #expect(try await vault.savedShortcut() == shortcut)
        #expect(try await vault.matches(shortcut))
        #expect(backend.credentialReadCount == 0)
        await #expect(throws: SeafileFailure.savedConnectionExists) { try await session.rememberConnection(in: vault) }
        await session.disconnect()

        let wrong = Script([.init("api2/account/info/", #"{"email":"other@seafile.example"}"#)])
        await #expect(throws: SeafileFailure.savedAccountChanged) { try await Self.session(wrong).connectSaved(from: vault) }
        #expect(await wrong.remaining == 0)
        let coldScript = Script(Array(Self.connection.dropFirst()))
        let cold = Self.session(coldScript)
        let reopened = try await cold.connectSaved(from: vault, matching: page.reconnectIdentity, shortcut: shortcut)
        #expect(reopened.folder.connectionID != page.folder.connectionID && reopened.items.map(\.name) == ["Notes"])
        #expect(reopened.reconnectIdentity == page.reconnectIdentity && reopened.savedNickname == "Team Files")
        let server = try SeafileServer(address: Self.installation)
        let otherServer = try SeafileServer(address: "https://different.seafile.example")
        let otherIdentity = try SeafileReconnectIdentity(server: server, account: "other@seafile.example")
        let noRequests = Self.session(Script([]))
        await #expect(throws: SeafileFailure.reconnectAccountChanged) {
            try await noRequests.connectSaved(from: vault, matching: otherIdentity)
        }
        await #expect(throws: SeafileFailure.reconnectAccountChanged) {
            try await noRequests.connect(to: otherServer, username: Self.owner, password: "generated-password", matching: page.reconnectIdentity)
        }
        #expect(await script.remaining == 0)
        #expect(await coldScript.remaining == 0)
        try await vault.forget(matching: shortcut)
        let replacement = try await vault.remember(.init(server: server, account: Self.owner, deviceToken: Self.token,
            allowsUploads: false, allowsNewItems: false), nickname: "Other Connection")
        let reads = backend.credentialReadCount
        await #expect(throws: SeafileFailure.savedConnectionMissing) {
            try await noRequests.connectSaved(from: vault, shortcut: shortcut)
        }
        await #expect(throws: SeafileFailure.savedConnectionMissing) { try await vault.forget(matching: shortcut) }
        #expect(backend.credentialReadCount == reads)
        #expect(try await vault.savedShortcut() == replacement)
    }

    @Test func reconnectKeepsItsAccountBindingThroughVerificationCode() async throws {
        let server = try SeafileServer(address: Self.installation)
        let expected = try SeafileReconnectIdentity(server: server, account: Self.owner)
        let script = Script([
            .init("api2/auth-token/", "", status: 400, headers: ["X-Seafile-OTP": "required"]),
            .init("api2/auth-token/", #"{"token":"\#(Self.token)"}"#, code: "123456"),
            .init("api2/account/info/", #"{"email":"other@seafile.example"}"#),
        ])
        let session = Self.session(script)
        await #expect(throws: SeafileFailure.verificationRequired) {
            try await session.connect(to: server, username: Self.owner, password: "generated-password", matching: expected)
        }
        await #expect(throws: SeafileFailure.reconnectAccountChanged) { try await session.verify(code: "123456") }
        #expect(await script.remaining == 0)
    }

    @Test func previewConnectionKeepsItsOwnSignInAndRefusesSavedWritePermissions() async throws {
        let backend = GeneratedLoginKeychain(), profile = UUID()
        let development = SeafileSavedConnection(backend: backend)
        let preview = SeafileSavedConnection(backend: backend, namespace: .preview(profile: profile, storage: .privateUser))
        let repository = SeafileSavedConnection(backend: backend, namespace: .preview(profile: profile, storage: .repository))
        let grant = SeafileSavedGrant(server: try SeafileServer(address: Self.installation), account: Self.owner,
            deviceToken: Self.token, allowsUploads: true, allowsNewItems: true)
        try await development.remember(grant)
        #expect(try await !preview.hasSavedConnection())
        try await preview.remember(grant)
        #expect(try await !repository.hasSavedConnection())

        let script = Script(Array(Self.withFile.dropFirst()) + Self.fileRead)
        let session = Self.session(script)
        let root = try await session.connectSaved(from: preview)
        let page = try await session.openFolder(try #require(root.items.first), in: root)
        let row = try #require(page.items.first)
        #expect(!page.allowsNewCopies && !page.canUploadNewFile && !page.canCreateNewItem)
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = SeafileUploadHistory(stateDirectory: fixture)
        await #expect(throws: SeafileFailure.uploadUnavailable) {
            try await session.createNewItem(.folder, named: "New", in: page, history: history, confirming: { true })
        }
        #expect(try await session.pendingUploads(in: page, history: history).isEmpty)
        #expect(try await session.readText(row, in: page).text == Self.contents)
        #expect(await script.remaining == 0)

        for supportsWrites in [true, false] {
            let next = Script(Array(Self.withFile.dropFirst()))
            let connected = SeafileSession(allowingServerChanges: supportsWrites, generatedRequest: { request, limit in
                try await next.send(request, limit: limit)
            })
            let libraries = try await connected.connectSaved(from: preview, allowingWritesForThisSession: true, matching: root.reconnectIdentity)
            let writable = try await connected.openFolder(try #require(libraries.items.first), in: libraries)
            #expect(writable.allowsNewCopies == supportsWrites)
            #expect(writable.canUploadNewFile == supportsWrites && writable.canCreateNewItem == supportsWrites)
            #expect(await next.remaining == 0)
            await connected.disconnect()
        }
        let saved = try await preview.load()
        #expect(!saved.grant.allowsUploads && !saved.grant.allowsNewItems)
        let legacy = try await development.load()
        #expect(legacy.grant.allowsUploads && legacy.grant.allowsNewItems)
        try await preview.forget()
        #expect(try await development.hasSavedConnection())
        await session.disconnect()
    }

    @Test func forgettingLocalDeviceTokenDuringReconnectRefusesItsStaleCompletion() async throws {
        let vault = SeafileSavedConnection(backend: GeneratedLoginKeychain())
        let first = Self.session(Script(Self.connection))
        _ = try await first.connect(to: SeafileServer(address: Self.installation),
            username: Self.owner, password: "generated-password")
        try await first.rememberConnection(in: vault)

        let coldScript = Script(Array(Self.connection.dropFirst()))
        let cold = SeafileSession(generatedRequest: { request, limit in
            let response = try await coldScript.send(request, limit: limit)
            if request.url?.absoluteString == Self.installation + "api2/repos/?type=mine" {
                try await vault.forget()
            }
            return response
        })
        await #expect(throws: SeafileFailure.savedConnectionMissing) { try await cold.connectSaved(from: vault) }
        #expect(await coldScript.remaining == 0)
        #expect(try await vault.hasSavedConnection() == false)
        await #expect(throws: SeafileFailure.savedConnectionMissing) { try await cold.connectSaved(from: vault) }
    }

    @Test func checksVersionAroundOneCookieFreeMediaRequestAndReportsQuotaForTheSameAccount() async throws {
        let script = Script(Self.withFile + Self.fileRead + [
            .init("api2/account/info/", #"{"email":"\#(Self.owner)","usage":4096,"total":16384}"#),
            .init("api2/account/info/", #"{"email":"other@seafile.example","usage":1,"total":2}"#),
        ])
        let session = Self.session(script)
        let (page, item) = try await Self.openFile(in: session)
        #expect(item.canDownload && item.canReadText)
        #expect(try await session.readText(item, in: page).encoded == Data(Self.contents.utf8))
        let storage = try await session.checkStorage(in: page)
        #expect(storage.used == 4096 && storage.total == 16384)
        await #expect(throws: SeafileFailure.changed) { try await session.checkStorage(in: page) }
        #expect(await script.remaining == 0)
    }

    @Test func refusesWrongMediaHostOrFileAndDropsBytesIfTheVersionChanges() async throws {
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let detail = Step(Self.detailRoute, Self.fileDetail)
        for address in [
            "https://foreign.example:8443" + Self.mediaPath,
            "https://seafile.example" + Self.mediaPath,
            Self.serverOrigin + Self.mediaPath.replacingOccurrences(of: "Notes%2BOne.txt", with: "other.txt"),
            Self.serverOrigin + Self.mediaPath + "?url=other",
        ] {
            let script = Script(Self.withFile + [library, detail, Self.ticket(address)])
            let session = Self.session(script)
            let (page, item) = try await Self.openFile(in: session)
            await #expect(throws: SeafileFailure.unexpectedFileLink) { try await session.readText(item, in: page) }
            #expect(await script.remaining == 0)
        }
        var staleRead = Self.fileRead
        staleRead[staleRead.count - 1] = .init(Self.detailRoute,
            Self.fileDetail.replacingOccurrences(of: Self.fileID, with: Self.rootOID))
        let script = Script(Self.withFile + staleRead)
        let session = Self.session(script)
        let (page, item) = try await Self.openFile(in: session)
        await #expect(throws: SeafileFailure.changed) { try await session.readText(item, in: page) }
        #expect(await script.remaining == 0)
    }

    @Test func historyBindsTheSamePathAndCommitToTheHistoricalFileObject() async throws {
        let currentCommit = String(repeating: "1", count: 40)
        let earlierCommit = String(repeating: "2", count: 40)
        let earlierObject = String(repeating: "e", count: 40)
        let earlierText = "Earlier generated text.\n"
        let earlierMedia = "/seafhttp/files/generated-earlier-token/Notes%2BOne.txt"
        let latest = #"{"commit_id":"\#(currentCommit)","rev_file_id":"\#(Self.fileID)","size":\#(Self.contents.utf8.count),"path":"/Notes+One.txt","ctime":"2026-11-24T11:00:00Z","rev_renamed_old_path":null}"#
        let earlier = #"{"commit_id":"\#(earlierCommit)","rev_file_id":"\#(earlierObject)","size":\#(earlierText.utf8.count),"path":"/Notes+One.txt","ctime":"2026-11-24T10:00:00Z","rev_renamed_old_path":"/Previous.txt"}"#
        let verify = [Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]"), Step(Self.detailRoute, Self.fileDetail)]
        func catalog(_ rows: [String]) -> [Step] {
            let body = "{\"data\":[\(rows.joined(separator: ","))],\"next_start_commit\":\"\(currentCommit)\"}"
            return verify + [.init("api/v2.1/repos/\(Self.libraryID)/file/history/?path=/Notes%2BOne.txt&limit=20", body)] + verify
        }
        let outside = earlier.replacingOccurrences(of: earlierCommit, with: String(repeating: "3", count: 40))
            .replacingOccurrences(of: "/Notes+One.txt", with: "/Previous.txt")
        let history = catalog([latest, earlier, outside])
        let olderTicket = Self.fileRoute + "/revision/?p=/Notes%2BOne.txt&commit_id=" + earlierCommit
        let address = "\"\(Self.serverOrigin)\(earlierMedia)\""
        let body: [Step] = [.init(olderTicket, address, headers: ["oid": earlierObject]), .init(earlierMedia, earlierText, media: true)]
        let phases: [[Step]] = [
            Self.withFile, history, history, body, Self.fileRead, history, history,
            [.init(olderTicket, address, headers: ["oid": Self.fileID])], history, body, catalog([latest]),
        ]
        let script = Script(Array(phases.joined())), session = Self.session(script)
        let (page, selected) = try await Self.openFile(in: session)
        let report = try await session.versionHistory(for: selected, in: page)
        let version = try #require(report.versions.first)
        #expect(report.canCompare && report.isIncomplete && report.versions.count == 1 && version.canReadText)
        let pair = try await session.compareTextVersion(version.id, from: report, in: page)
        #expect(pair.left.encoded == Data(earlierText.utf8) && pair.right.encoded == Data(Self.contents.utf8))
        await #expect(throws: SeafileFailure.changed) { try await session.readTextVersion(version.id, from: report, in: page) }
        await #expect(throws: SeafileFailure.changed) { try await session.readTextVersion(version.id, from: report, in: page) }
        #expect(await script.remaining == 0)
        #expect(await script.uploads == 0)
    }

    enum DraftCopyRoute: CaseIterable, Sendable {
        case exact, numbered, numberedReplaced, numberedChangedBody, numberedFolderChanged, wrongAccount, lostResponse
    }

    @Test(arguments: DraftCopyRoute.allCases)
    func editorDraftCopyWritesOnlyTheNewNameAndRetainsUncertainty(_ route: DraftCopyRoute) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = SeafileUploadHistory(stateDirectory: fixture)
        let draft = "Local draft with a résumé.\n"
        let value = try TextDocumentValue.original(Data(draft.utf8))
        let numbered = route != .exact && route != .lostResponse
        let name = "Draft Copy.txt", actual = numbered ? "Draft Copy (1).txt" : name
        let version = String(repeating: "4", count: 40)
        let created = #"{"type":"file","id":"\#(Self.directoryOID)","name":"\#(actual)","size":\#(draft.utf8.count),"mtime":1712345580,"permission":"rw"}"#
        let reply = #"[{"id":"\#(Self.directoryOID)","name":"\#(actual)","size":\#(draft.utf8.count)}]"#
        let before = Self.libraryRootRows(Self.fileDetail)
        let after = Self.libraryRootRows(Self.fileDetail + "," + created, version: version)
        let read = Self.readGeneratedCopy(actual, metadata: created, body: draft, objectID: Self.directoryOID)
        let submission = Step(Self.uploadPath + "?ret-json=1", route == .lostResponse ? "" : reply,
            status: route == .lostResponse ? 503 : 200, uploading: name, uploadBody: draft)
        let offer = Step(Self.uploadLinkRoute, "\"\(Self.serverOrigin)\(Self.uploadPath)\"")
        let phases: [[Step]] = [Self.connection, before, before, before, [offer], before, [submission]]
        var steps = Array(phases.joined())
        if route != .lostResponse { steps += after + read }
        if route == .exact { steps += after }
        let script = Script(steps), session = Self.session(script)
        let initial = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner,
            password: "generated-password", allowingUploads: true)
        let page = try await session.openFolder(try #require(initial.items.first), in: initial)
        let original = try #require(page.items.first)
        await #expect(throws: SeafileFailure.invalidDraft) {
            try await session.publishTextCopy(value, named: original.name.uppercased(), of: original, in: page, history: history) { true }
        }
        await #expect(throws: SeafileFailure.changed) {
            try await session.publishTextCopy(value, named: name, of: original, in: page, history: history) { false }
        }
        #expect(await script.uploads == 0)
        let outcome = try await session.publishTextCopy(value, named: name, of: original, in: page, history: history) { true }
        #expect(await script.uploads == 1)
        #expect(await script.remaining == 0)
        if route == .exact {
            #expect(outcome == .created(name: name, localRecordRetained: false))
            #expect(try await session.pendingUploads(in: page, history: history).isEmpty)
        } else {
            #expect(outcome == .needsReview)
            let record = try #require(try await session.pendingUploads(in: page, history: history).first)
            await session.disconnect()
            let coldHistory = SeafileUploadHistory(stateDirectory: fixture)
            let login = route == .wrongAccount ? "other@seafile.example" : Self.owner
            var recovery = route == .wrongAccount
                ? [Self.connection[0], Self.activityAccount(login), Self.connection[2]] : Self.connection
            switch route {
            case .numbered:
                recovery += [Self.activityAccount()] + after + read + after + [Self.activityAccount()]
            case .numberedReplaced:
                let replacement = created.replacingOccurrences(of: Self.directoryOID, with: Self.rootOID)
                let unrelatedMatch = created.replacingOccurrences(of: actual, with: name)
                recovery += [Self.activityAccount()] + Self.libraryRootRows(Self.fileDetail + "," + replacement + "," + unrelatedMatch, version: version)
            case .numberedChangedBody:
                recovery += [Self.activityAccount()] + after + Self.readGeneratedCopy(actual, metadata: created,
                    body: String(repeating: "?", count: draft.utf8.count), objectID: Self.directoryOID)
            case .numberedFolderChanged:
                let replacedFolder = Self.libraryRootRows(Self.fileDetail + "," + created, version: Self.rootOID)
                recovery += [Self.activityAccount()] + after + read + replacedFolder
            case .lostResponse: recovery += after + read
            case .exact, .wrongAccount: break
            }
            let coldScript = Script(recovery, loginName: login)
            let cold = Self.session(coldScript, allowingServerChanges: false)
            let root = try await cold.connect(to: SeafileServer(address: Self.installation), username: login,
                password: "generated-password")
            let pending = try await cold.pendingUploads(in: root, history: coldHistory)
            if route == .wrongAccount {
                #expect(pending.isEmpty)
                await #expect(throws: SeafileFailure.changed) {
                    try await cold.checkUpload(record, in: root, history: coldHistory)
                }
            } else {
                #expect(pending.map(\.id) == [record.id])
                let expected: SeafileUploadState = switch route {
                case .numbered: .acknowledgedCopy(name: actual)
                case .lostResponse: .matchingCopy(name: actual)
                default: .unverifiedAcknowledgedCopy(name: actual)
                }
                #expect(try await cold.checkUpload(record, in: root, history: coldHistory) == expected)
                await #expect(throws: SeafileFailure.uploadUnavailable) {
                    try await cold.clearUpload(record, in: root, history: coldHistory)
                }
                #expect(try await cold.pendingUploads(in: root, history: coldHistory).map(\.id) == [record.id])
            }
            let (uploads, creates, deletions) = await (coldScript.uploads, coldScript.creates, coldScript.starRemovals)
            #expect(uploads == 0 && creates == 0 && deletions == 0)
            #expect(await coldScript.remaining == 0)
        }
    }

    enum CachedDraftReply: CaseIterable, Sendable { case verified, verifiedAfterFocusChange, numbered, lostReply, changedBytes }

    @Test(arguments: CachedDraftReply.allCases)
    func cachedEditorDraftPublishesExactBytesOnlyToTheNewVisitAndKeepsColdProof(_ reply: CachedDraftReply) async throws {
        let privateState = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: privateState) }
        let history = SeafileUploadHistory(stateDirectory: privateState)
        let name = "Edited Draft.txt"
        let accepted = reply == .numbered ? "Edited Draft (1).txt" : name
        let edited = "Changed local text.\n"
        let different = String(repeating: "?", count: edited.utf8.count)
        let copyID = String(repeating: "e", count: 40)
        let copied = #"{"type":"file","id":"\#(copyID)","name":"\#(accepted)","size":\#(edited.utf8.count),"mtime":1712345580,"permission":"rw"}"#
        let occupant = Self.fileDetail.replacingOccurrences(of: Self.fileName, with: name)
        let before = Self.cachedDraftFolder()
        let after = Self.cachedDraftFolder(reply == .numbered ? occupant + "," + copied : copied, published: true)
        let readback = Self.readGeneratedCopy(accepted, metadata: copied, body: reply == .changedBytes ? different : edited,
            objectID: copyID, encodedDirectory: "Work%2BPlans")
        let answer = #"[{"id":"\#(copyID)","name":"\#(accepted)","size":\#(edited.utf8.count)}]"#
        let submit = Step(Self.uploadPath + "?ret-json=1", reply == .lostReply ? "" : answer,
            status: reply == .lostReply ? 503 : 200, uploading: name, uploadBody: edited, uploadParent: "/Work+Plans")
        var steps = Self.connection + before.root + Self.fileRead + before.destination
        steps += [Self.activityAccount()] + before.checked + before.checked + [Self.cachedDraftTicket]
        steps += before.checked + [Self.activityAccount(), submit]
        if reply != .lostReply { steps += after.checked + readback }
        let expectedVerified = [.verified, .verifiedAfterFocusChange].contains(reply)
        if expectedVerified { steps += after.checked + [Self.activityAccount()] }
        let visit = await MainActor.run { CachedDraftVisit() }
        let wire = Script(steps)
        let session = SeafileSession(generatedRequest: { request, limit in
            let response = try await wire.send(request, limit: limit)
            if reply == .verifiedAfterFocusChange, request.httpMethod == "POST",
               request.url?.absoluteString == Self.serverOrigin + Self.uploadPath + "?ret-json=1" {
                await MainActor.run { visit.isCurrent = false }
            }
            return response
        })
        let server = try SeafileServer(address: Self.installation)
        let catalog = try await session.connect(to: server, username: Self.owner, password: "generated-password", allowingUploads: true)
        let origin = try await session.openFolder(try #require(catalog.items.first), in: catalog)
        let original = try #require(origin.items.first(where: { !$0.isFolder }))
        let draft = try await session.readTextForLocalDraft(original, in: origin)
        let editedDraft = try TextDocumentValue.editedForSave(edited, format: draft.contents.format)
        #expect(draft.contents.encoded == Data(Self.contents.utf8))
        #expect(!draft.source.canPublish(to: origin))
        await #expect(throws: SeafileFailure.changed) {
            try await session.publishCachedTextCopy(editedDraft, named: name, from: draft.source, in: origin, history: history) { true }
        }
        let destination = try await session.openFolder(try #require(origin.items.first(where: \.isFolder)), in: origin)
        #expect(draft.source.canPublish(to: destination))
        await #expect(throws: SeafileFailure.invalidDraft) {
            try await session.publishCachedTextCopy(editedDraft, named: original.name.uppercased(), from: draft.source,
                                                     in: destination, history: history) { true }
        }
        let outcome = try await session.publishCachedTextCopy(editedDraft, named: name, from: draft.source,
                                                              in: destination, history: history) { visit.isCurrent }
        #expect(outcome == (expectedVerified ? .created(name: name, localRecordRetained: false) : .needsReview))
        let (remaining, uploads) = await (wire.remaining, wire.uploads)
        #expect(remaining == 0 && uploads == 1)
        let pending = try await session.pendingUploads(in: destination, history: history)
        if expectedVerified {
            #expect(pending.isEmpty)
            return
        }
        let record = try #require(pending.first)
        #expect(pending.count == 1 && record.title == "Notes / Work+Plans / \(name)")
        await session.disconnect()
        var coldSteps = Self.connection
        if reply != .lostReply { coldSteps += [Self.activityAccount()] }
        coldSteps += after.checked + readback
        if reply == .numbered { coldSteps += after.checked + [Self.activityAccount()] }
        let coldWire = Script(coldSteps), cold = Self.session(coldWire, allowingServerChanges: false)
        let fresh = try await cold.connect(to: server, username: Self.owner, password: "generated-password")
        let reopened = SeafileUploadHistory(stateDirectory: privateState)
        #expect(try await cold.pendingUploads(in: fresh, history: reopened).map(\.id) == [record.id])
        let expected: SeafileUploadState = switch reply {
        case .numbered: .acknowledgedCopy(name: accepted)
        case .changedBytes: .unverifiedAcknowledgedCopy(name: accepted)
        case .lostReply: .matchingCopy(name: accepted)
        case .verified, .verifiedAfterFocusChange: throw SeafileFailure.unexpectedReply
        }
        #expect(try await cold.checkUpload(record, in: fresh, history: reopened) == expected)
        let (coldRemaining, coldUploads) = await (coldWire.remaining, coldWire.uploads)
        #expect(coldRemaining == 0 && coldUploads == 0)
    }

    enum CachedDraftRefusal: CaseIterable, Sendable { case occupied, stalePage, changedAccount, deniedFolder, retiredVisit, lostReceipt }

    @MainActor private final class CachedDraftVisit {
        var isCurrent = true
    }

    @Test(arguments: CachedDraftRefusal.allCases)
    func cachedEditorDraftRechecksItsReceivingVisitAccountVacancyAndHeldRecord(_ variant: CachedDraftRefusal) async throws {
        let privateState = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: privateState) }
        let history = SeafileUploadHistory(stateDirectory: privateState)
        let name = "Edited Draft.txt"
        let occupant = Self.fileDetail.replacingOccurrences(of: Self.fileName, with: name.lowercased())
        let before = Self.cachedDraftFolder(variant == .occupied ? occupant : "")
        let stopped = await MainActor.run { CachedDraftVisit() }
        var script = Self.connection + before.root + Self.fileRead + before.destination
        switch variant {
        case .occupied: break
        case .stalePage: script += before.destination
        case .changedAccount:
            script += [Self.activityAccount()] + before.checked + before.checked + [Self.cachedDraftTicket]
            script += before.checked + [Self.activityAccount("different@seafile.example")]
        case .deniedFolder:
            script += [Self.activityAccount()] + before.checked + before.checked + [Self.cachedDraftTicket]
            script += Self.cachedDraftFolder(permission: "r").checked
        case .retiredVisit, .lostReceipt:
            script += [Self.activityAccount()] + before.checked + before.checked + [Self.cachedDraftTicket]
            script += before.checked + [Self.activityAccount()]
        }
        let wire = Script(script)
        let session = SeafileSession(generatedRequest: { request, limit in
            let response = try await wire.send(request, limit: limit)
            if variant == .retiredVisit, await wire.remaining == 0 { await MainActor.run { stopped.isCurrent = false } }
            if variant == .lostReceipt, await wire.remaining == 0 {
                let directory = privateState.appendingPathComponent("seafile-upload-activity", isDirectory: true)
                let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("upload-") }
                let name = try #require(names.first)
                #expect(names.count == 1)
                let path = directory.appendingPathComponent(name)
                try Data(contentsOf: path).write(to: path, options: .atomic)
            }
            return response
        })
        let server = try SeafileServer(address: Self.installation)
        let catalog = try await session.connect(to: server, username: Self.owner, password: "generated-password", allowingUploads: true)
        let origin = try await session.openFolder(try #require(catalog.items.first), in: catalog)
        let draft = try await session.readTextForLocalDraft(try #require(origin.items.first(where: { !$0.isFolder })), in: origin)
        let destination = try await session.openFolder(try #require(origin.items.first(where: \.isFolder)), in: origin)
        let edited = try TextDocumentValue.editedForSave("Changed local text.\n", format: draft.contents.format)
        if variant == .stalePage { _ = try await session.list(destination.folder) }
        if variant == .lostReceipt {
            let outcome = try await session.publishCachedTextCopy(edited, named: name, from: draft.source,
                                                                  in: destination, history: history) { stopped.isCurrent }
            #expect(outcome == .stoppedWithLocalRecord)
        } else {
            let expected: SeafileFailure = variant == .occupied ? .nameInUse : .changed
            await #expect(throws: expected) {
                try await session.publishCachedTextCopy(edited, named: name, from: draft.source,
                                                         in: destination, history: history) { stopped.isCurrent }
            }
        }
        let (remaining, uploads) = await (wire.remaining, wire.uploads)
        #expect(remaining == 0 && uploads == 0)
    }

    @Test func aCachedDraftCannotTransferItsSourceProvenanceToAnotherConnectionOrLibrary() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = SeafileUploadHistory(stateDirectory: root)
        let nextID = "9a38fa51-d1ae-4c03-b893-753e161df006"
        let otherLibrary = Self.libraryJSON.replacingOccurrences(of: Self.libraryID, with: nextID)
            .replacingOccurrences(of: "\"Notes\"", with: "\"Projects\"")
        let catalogReply = Step("api2/repos/?type=mine", "[\(Self.libraryJSON),\(otherLibrary)]")
        let target = Self.cachedDraftFolder()
        let otherRoot = Step("api2/repos/\(nextID)/dir/?p=/&recursive=0", "[]", headers: ["oid": Self.rootOID, "dir_perm": "rw"])
        let sourceWire = Script(Array(Self.connection.dropLast()) + [catalogReply] + target.root + Self.fileRead + [catalogReply, catalogReply, otherRoot])
        let session = Self.session(sourceWire)
        let server = try SeafileServer(address: Self.installation)
        let catalog = try await session.connect(to: server, username: Self.owner, password: "generated-password", allowingUploads: true)
        let origin = try await session.openFolder(try #require(catalog.items.first(where: { $0.name == "Notes" })), in: catalog)
        let checked = try await session.readTextForLocalDraft(try #require(origin.items.first(where: { !$0.isFolder })), in: origin)
        let again = try await session.list(catalog.folder)
        let projects = try await session.openFolder(try #require(again.items.first(where: { $0.name == "Projects" })), in: again)
        #expect(!checked.source.canPublish(to: projects))
        await #expect(throws: SeafileFailure.changed) {
            try await session.publishCachedTextCopy(checked.contents, named: "New Copy.txt", from: checked.source,
                                                     in: projects, history: history) { true }
        }
        let otherWire = Script(Self.connection + target.root + target.destination)
        let otherSession = Self.session(otherWire)
        let otherCatalog = try await otherSession.connect(to: server, username: Self.owner, password: "generated-password", allowingUploads: true)
        let otherOrigin = try await otherSession.openFolder(try #require(otherCatalog.items.first), in: otherCatalog)
        let otherTarget = try await otherSession.openFolder(try #require(otherOrigin.items.first(where: \.isFolder)), in: otherOrigin)
        #expect(!checked.source.canPublish(to: otherTarget))
        await #expect(throws: SeafileFailure.changed) {
            try await otherSession.publishCachedTextCopy(checked.contents, named: "New Copy.txt", from: checked.source,
                                                          in: otherTarget, history: history) { true }
        }
        let (sourceRemaining, otherRemaining) = await (sourceWire.remaining, otherWire.remaining)
        let (sourceUploads, otherUploads) = await (sourceWire.uploads, otherWire.uploads)
        #expect(sourceRemaining == 0 && otherRemaining == 0 && sourceUploads == 0 && otherUploads == 0)
    }

    private static var cachedDraftTicket: Step {
        .init("api2/repos/\(libraryID)/upload-link/?p=/Work%2BPlans&from=api&replace=0", "\"\(serverOrigin)\(uploadPath)\"")
    }

    private static func cachedDraftFolder(_ rows: String = "", published: Bool = false, permission: String = "rw")
        -> (root: [Step], destination: [Step], checked: [Step]) {
        let folderID = published ? String(repeating: "f", count: 40) : directoryOID
        let child = #"{"type":"dir","name":"Work+Plans","id":"\#(folderID)"}"#
        let root = libraryRootRows(fileDetail + "," + child, version: published ? String(repeating: "7", count: 40) : rootOID)
        let destination: [Step] = [.init("api2/repos/?type=mine", "[\(libraryJSON)]"),
            .init("api2/repos/\(libraryID)/dir/?p=/Work%2BPlans&recursive=0", "[\(rows)]", headers: ["oid": folderID, "dir_perm": permission])]
        return (root, destination, root + destination + root)
    }

    @Test func downloadRefusesOccupiedDestinationBeforeContentAndColdUndoRemovesOnlyTheCheckedCopy() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = fixture.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let occupied = fixture.appendingPathComponent("Occupied.txt")
        let original = Data("Keep the existing file.\n".utf8)
        try original.write(to: occupied, options: .withoutOverwriting)
        let destination = fixture.appendingPathComponent("Downloaded.txt")
        let script = Script(Self.withFile + Self.fileRead)
        let session = Self.session(script)
        let (page, item) = try await Self.openFile(in: session)
        await #expect(throws: FileOperationFailure.conflict) {
            try await session.prepareDownload(item, in: page, to: occupied, using: engine, chosenCloudRoots: [], retaining: true)
        }
        #expect(await script.remaining == Self.fileRead.count)
        let plan = try await session.prepareDownload(item, in: page, to: destination, using: engine, chosenCloudRoots: [], retaining: true)
        let saved = await engine.performReceivedFile(plan)
        #expect(saved.result.disposition == .succeeded)
        #expect(try Data(contentsOf: destination) == Data(Self.contents.utf8))
        #expect(try destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let undone = await cold.undo(recordID: try #require(saved.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: destination.path))
        #expect(try Data(contentsOf: occupied) == original)
        #expect(await script.remaining == 0)
    }

    enum StagedDownload: CaseIterable, Sendable { case checked, unboundTicket, shortReply, lateRevision }

    @Test(arguments: StagedDownload.allCases)
    func streamsOneLargeSeafileDownloadIntoCheckedLocalPublication(_ mode: StagedDownload) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let state = fixture.appendingPathComponent("download-state", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = fixture.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let size = (16 << 20) + 17
        let row = Self.fileDetail.replacingOccurrences(of: "\"size\":\(Self.contents.utf8.count)", with: "\"size\":\(size)")
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let detail = Step(Self.detailRoute, row)
        let token = mode == .unboundTicket
            ? Step(Self.fileRoute + "/?p=/Notes%2BOne.txt&op=download&reuse=0", "\"\(Self.serverOrigin + Self.mediaPath)\"",
                headers: ["oid": String(repeating: "e", count: 40)])
            : Self.ticket(Self.serverOrigin + Self.mediaPath)
        var steps = Self.connection + Self.libraryRootRows(row) + [library, detail, token]
        if mode != .unboundTicket {
            steps += [.init(Self.mediaPath, String(repeating: "x", count: size - (mode == .shortReply ? 1 : 0)),
                headers: ["Content-Length": String(size)], media: true)]
        }
        if mode == .checked || mode == .lateRevision {
            let later = row.replacingOccurrences(of: "1712345580", with: "1712345581")
            steps += [library, mode == .checked ? detail : .init(Self.detailRoute, later)]
        }
        let script = Script(steps), session = Self.session(script)
        let (page, item) = try await Self.openFile(in: session)
        #expect(item.requiresDownloadStaging && !item.canDownload)
        let target = fixture.appendingPathComponent("Large.txt")
        await #expect(throws: SeafileFailure.downloadStagingUnavailable) {
            try await session.prepareDownload(item, in: page, to: target, using: engine, chosenCloudRoots: [], retaining: true)
        }
        try Data("Original occupant".utf8).write(to: target, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) {
            try await session.prepareDownload(item, in: page, to: target, using: engine,
                chosenCloudRoots: [], retaining: true, stagingIn: state)
        }
        #expect(try Data(contentsOf: target) == Data("Original occupant".utf8))
        try FileManager.default.removeItem(at: target)
        let prepare = {
            try await session.prepareDownload(item, in: page, to: target, using: engine, chosenCloudRoots: [], retaining: true,
                stagingIn: state, receivedBytes: { received, total in #expect(total == size && (1...size).contains(received)) })
        }
        if mode == .checked {
            let plan = try await prepare()
            #expect(!FileManager.default.fileExists(atPath: target.path))
            let publication = await engine.performReceivedFile(plan)
            #expect(publication.result.disposition == .succeeded)
            #expect(try Data(contentsOf: target) == Data(repeating: 120, count: size))
            #expect(try target.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            #expect(await cold.undo(recordID: try #require(publication.recordID)).result.disposition == .succeeded)
        } else {
            await #expect(throws: mode == .shortReply ? SeafileFailure.unexpectedReply : .changed) { try await prepare() }
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(!FileManager.default.fileExists(atPath: state.appendingPathComponent("seafile-download-staging/.receiving").path))
        #expect(await script.remaining == 0)
    }

    enum StagedVersionDownload: CaseIterable, Sendable { case checked, wrongObject, disappearedAfterRead }

    @Test(arguments: StagedVersionDownload.allCases)
    func streamsAnExactEarlierSeafileVersionWithoutReadingTheCurrentBody(_ mode: StagedVersionDownload) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = root.appendingPathComponent("history", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let size = (16 << 20) + 17
        let currentSize = size + 1
        let current = Self.fileDetail.replacingOccurrences(of: "\"size\":\(Self.contents.utf8.count)", with: "\"size\":\(currentSize)")
        let currentCommit = String(repeating: "1", count: 40), earlierCommit = String(repeating: "2", count: 40)
        let object = String(repeating: "e", count: 40)
        let latest = #"{"commit_id":"\#(currentCommit)","rev_file_id":"\#(Self.fileID)","size":\#(currentSize),"path":"/Notes+One.txt","ctime":"2026-11-24T11:00:00Z"}"#
        let earlier = #"{"commit_id":"\#(earlierCommit)","rev_file_id":"\#(object)","size":\#(size),"path":"/Notes+One.txt","ctime":"2026-11-24T10:00:00Z"}"#
        let probes = [Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]"), Step(Self.detailRoute, current)]
        func catalog(afterRead: Bool = false) -> [Step] {
            let rows = afterRead && mode == .disappearedAfterRead ? latest : latest + "," + earlier
            return probes + [.init("api/v2.1/repos/\(Self.libraryID)/file/history/?path=/Notes%2BOne.txt&limit=20",
                "{\"data\":[\(rows)],\"next_start_commit\":false}")] + probes
        }
        let ticket = Self.fileRoute + "/revision/?p=/Notes%2BOne.txt&commit_id=" + earlierCommit
        let versionMedia = "/seafhttp/files/generated-earlier-staged/Notes%2BOne.txt"
        var steps = Self.connection + Self.libraryRootRows(current) + catalog() + catalog()
        steps.append(.init(ticket, "\"\(Self.serverOrigin + versionMedia)\"", headers: ["oid": mode == .wrongObject ? Self.fileID : object]))
        if mode != .wrongObject {
            steps.append(.init(versionMedia, String(repeating: "y", count: size), headers: ["Content-Length": String(size)], media: true))
            steps += catalog(afterRead: true)
        }
        let script = Script(steps), session = Self.session(script)
        let (page, item) = try await Self.openFile(in: session)
        let versions = try await session.versionHistory(for: item, in: page)
        let version = try #require(versions.versions.first)
        #expect(item.requiresDownloadStaging && version.canDownload && version.requiresDownloadStaging && !versions.canCompare)
        let destination = root.appendingPathComponent("Earlier.txt")
        await #expect(throws: SeafileFailure.downloadStagingUnavailable) {
            try await session.prepareVersionDownload(version.id, from: versions, in: page, to: destination,
                using: operations, chosenCloudRoots: [], retaining: true)
        }
        let prepare = {
            try await session.prepareVersionDownload(version.id, from: versions, in: page, to: destination,
                using: operations, chosenCloudRoots: [], retaining: true, stagingIn: state,
                receivedBytes: { completed, expected in #expect(expected == size && (1...size).contains(completed)) })
        }
        if mode == .checked {
            let plan = try await prepare()
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            let saved = await operations.performReceivedFile(plan)
            #expect(saved.result.disposition == .succeeded)
            #expect(try Data(contentsOf: destination) == Data(repeating: 121, count: size))
            #expect(try destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            #expect(await cold.undo(recordID: try #require(saved.recordID)).result.disposition == .succeeded)
        } else {
            await #expect(throws: SeafileFailure.changed) { try await prepare() }
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(!FileManager.default.fileExists(atPath: state.appendingPathComponent("seafile-download-staging/.receiving").path))
        #expect(await script.remaining == 0)
        #expect(await script.uploads == 0)
    }

    enum FolderDownload: CaseIterable, Sendable { case checked, changedBeforeRead, changedAfterRead, incompatibleNames }

    @Test(arguments: FolderDownload.allCases)
    func downloadsOnlyTheCheckedSeafileFolderAndCanUndoTheLocalCopy(_ mode: FolderDownload) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = fixture.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let output = fixture.appendingPathComponent("Received", isDirectory: true)
        let occupied = fixture.appendingPathComponent("Occupied")
        let sentinel = Data("Existing data".utf8)
        try sentinel.write(to: occupied, options: .withoutOverwriting)

        let root = Self.libraryRootRows(#"{"type":"dir","name":"Work+Plans","id":"\#(Self.directoryOID)"}"#)
        let changed = Self.libraryRootRows(#"{"type":"dir","name":"Work+Plans","id":"\#(Self.fileID)"}"#, version: Self.directoryOID)
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let route = "api2/repos/\(Self.libraryID)/dir/?p=/Work%2BPlans"
        let childOID = String(repeating: "e", count: 40), leaf = "Data.txt"
        let file = Self.fileDetail.replacingOccurrences(of: Self.fileName, with: leaf)
        let nested = #"{"type":"dir","name":"Notes","id":"\#(childOID)"}"#
        let tree = [library, .init(route + "&recursive=0", "[\(nested)]", headers: ["oid": Self.directoryOID, "dir_perm": "r"]),
            library, .init(route + "/Notes&recursive=0", "[\(file)]", headers: ["oid": childOID, "dir_perm": "r"])]
        let catalog = root + tree + root
        let read = Self.readGeneratedCopy(leaf, metadata: file, encodedDirectory: "Work%2BPlans/Notes")
        let body: [Step] = switch mode {
        case .checked: catalog + catalog + read + catalog
        case .changedBeforeRead: catalog + changed
        case .changedAfterRead: catalog + catalog + read + changed
        case .incompatibleNames:
            root + [library, .init(route + "&recursive=0", "[\(file),\(file.replacingOccurrences(of: leaf, with: "data.TXT"))]",
                headers: ["oid": Self.directoryOID, "dir_perm": "r"])]
        }
        let script = Script(Self.connection + root + body)
        let session = Self.session(script)
        let top = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner, password: "generated-password")
        let libraryRow = try #require(top.items.first)
        #expect(!top.canDownloadFolder(libraryRow))
        let page = try await session.openFolder(libraryRow, in: top)
        let row = try #require(page.items.first)
        #expect(page.canDownloadFolder(row))
        if mode == .incompatibleNames {
            await #expect(throws: SeafileFailure.folderDownloadUnavailable) { try await session.inspectFolderDownload(row, in: page) }
            #expect(await script.remaining == 0)
            return
        }
        let review = try await session.inspectFolderDownload(row, in: page)
        #expect(review.name == "Work+Plans" && review.fileCount == 1 && review.folderCount == 1 && review.logicalBytes == Self.contents.utf8.count)
        let remaining = await script.remaining
        await #expect(throws: FileOperationFailure.conflict) {
            try await session.prepareFolderDownload(review, in: page, to: occupied, using: engine, chosenCloudRoots: [], retaining: true)
        }
        #expect(await script.remaining == remaining)
        if mode == .checked {
            let plan = try await session.prepareFolderDownload(review, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
            let result = await engine.performReceivedDirectory(plan)
            #expect(result.result.disposition == .succeeded)
            let folder = output.appendingPathComponent("Notes", isDirectory: true), file = folder.appendingPathComponent(leaf)
            #expect(try Data(contentsOf: file) == Data(Self.contents.utf8))
            for url in [output, folder, file] { #expect(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil) }
            let fresh = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
            let undone = await fresh.undo(recordID: try #require(result.recordID))
            #expect(undone.result.disposition == .succeeded)
        } else {
            await #expect(throws: SeafileFailure.changed) {
                try await session.prepareFolderDownload(review, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: occupied) == sentinel)
        #expect(await script.remaining == 0)
    }

    enum RootUploadReply: CaseIterable, Sendable { case verified, lostReply, replacedReceipt }

    @Test(arguments: RootUploadReply.allCases)
    func uploadsOneKeepBothCopyAndColdReviewObservesBytesWithoutReplaying(_ outcome: RootUploadReply) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let local = fixture.appendingPathComponent("Notes.txt")
        let bytes = Data(Self.contents.utf8)
        try bytes.write(to: local, options: .withoutOverwriting)
        let source = try await SeafileUploadSelection.observe(local, excluding: [], retaining: UUID())
        let history = SeafileUploadHistory(stateDirectory: fixture)
        let requested = "Notes.txt", actual = "Notes (1).txt"
        let occupied = Self.fileDetail.replacingOccurrences(of: Self.fileName, with: requested)
            .replacingOccurrences(of: Self.fileID, with: Self.directoryOID)
            .replacingOccurrences(of: "\"size\":\(bytes.count)", with: "\"size\":5")
        let created = Self.fileDetail.replacingOccurrences(of: Self.fileName, with: actual)
        let listing = Self.libraryRootRows(occupied)
        let output = Self.libraryRootRows(occupied + "," + created, version: Self.directoryOID)
        let reply = #"[{"id":"\#(Self.fileID)","name":"\#(actual)","size":\#(bytes.count)}]"#
        let ticket = Step(Self.uploadLinkRoute, "\"\(Self.serverOrigin)\(Self.uploadPath)\"")
        let submission = Step(Self.uploadPath + "?ret-json=1", outcome == .lostReply ? "" : reply,
            status: outcome == .lostReply ? 503 : 200, uploading: requested)
        let after = output + Self.readGeneratedCopy(actual, metadata: created)
        let phases: [[Step]] = [Self.connection, listing, listing, listing, [ticket], listing, [submission]]
        var steps = Array(phases.joined())
        if outcome == .verified { steps += after }
        let script = Script(steps)
        let session = SeafileSession(generatedRequest: { request, limit in
            let response = try await script.send(request, limit: limit)
            if outcome == .replacedReceipt, await script.remaining == 1 {
                let directory = fixture.appendingPathComponent("seafile-upload-activity", isDirectory: true)
                let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("upload-") }
                #expect(names.count == 1)
                let path = directory.appendingPathComponent(try #require(names.first))
                try Data(contentsOf: path).write(to: path, options: .atomic)
            }
            return response
        })
        let seen = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner,
            password: "generated-password", allowingUploads: true)
        #expect(!seen.canUploadNewFile)
        let page = try await session.openFolder(try #require(seen.items.first), in: seen)
        #expect(page.canUploadNewFile)
        let result = try await session.uploadNewFile(source, named: requested, in: page, excluding: [], history: history) { true }
        #expect(await script.uploads == (outcome == .replacedReceipt ? 0 : 1))
        #expect(await script.remaining == (outcome == .replacedReceipt ? 1 : 0))
        #expect(try Data(contentsOf: local) == bytes)
        if outcome == .replacedReceipt {
            #expect(result == .stoppedWithLocalRecord)
            #expect(try await session.pendingUploads(in: page, history: history).count == 1)
        } else if outcome == .verified {
            #expect(result == .created(name: actual, localRecordRetained: false))
            #expect(try await session.pendingUploads(in: page, history: history).isEmpty)
        } else {
            #expect(result == .needsReview)
            await session.disconnect()
            let coldScript = Script(Self.connection + after)
            let cold = Self.session(coldScript)
            let page = try await cold.connect(to: SeafileServer(address: Self.installation), username: Self.owner, password: "generated-password")
            let records = try await cold.pendingUploads(in: page, history: history)
            let pending = try #require(records.first)
            #expect(records.count == 1 && pending.title == "Notes / Notes.txt")
            #expect(try await cold.checkUpload(pending, in: page, history: history) == .matchingCopy(name: actual))
            try await cold.clearUpload(pending, in: page, history: history)
            #expect(try await cold.pendingUploads(in: page, history: history).isEmpty)
            #expect(await coldScript.uploads == 0)
            #expect(await coldScript.remaining == 0)
        }
    }

    enum NestedUpload: CaseIterable, Sendable { case copied, directoryChanged, lostReply }

    @Test(arguments: NestedUpload.allCases)
    func checkedSeafileSubfolderCopyPinsTheParentAndRecoversItsOwnRecord(_ route: NestedUpload) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let sourceURL = fixture.appendingPathComponent("Notes.txt")
        let bytes = Data(Self.contents.utf8)
        try bytes.write(to: sourceURL, options: .withoutOverwriting)
        let source = try await SeafileUploadSelection.observe(sourceURL, excluding: [], retaining: UUID())
        let history = SeafileUploadHistory(stateDirectory: fixture)
        let parentName = "Work+Plans", encoded = "Work%2BPlans"
        let directory = "api2/repos/\(Self.libraryID)/dir/?p=/\(encoded)&recursive=0"
        let libs = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        func root(_ child: String, version: String) -> [Step] {
            Self.libraryRootRows(#"{"type":"dir","name":"\#(parentName)","id":"\#(child)"}"#, version: version)
        }
        let desired = "Notes.txt", keptBoth = "Notes (1).txt"
        let occupied = Self.fileDetail.replacingOccurrences(of: Self.fileName, with: desired)
            .replacingOccurrences(of: Self.fileID, with: Self.rootOID)
        let published = Self.fileDetail.replacingOccurrences(of: Self.fileName, with: keptBoth)
        let before = root(Self.directoryOID, version: Self.rootOID)
        let oldDirectory = Step(directory, "[\(occupied)]", headers: ["oid": Self.directoryOID, "dir_perm": "rw"])
        let afterVersion = String(repeating: "e", count: 40)
        let after = root(afterVersion, version: String(repeating: "f", count: 40))
        let newDirectory = Step(directory, "[\(occupied),\(published)]", headers: ["oid": afterVersion, "dir_perm": "rw"])
        let complete = after + [libs, newDirectory] + after
        let verified = complete + Self.readGeneratedCopy(keptBoth, metadata: published, encodedDirectory: encoded)
        let preflight = before + [libs, oldDirectory] + before
        let ticket = Step("api2/repos/\(Self.libraryID)/upload-link/?p=/\(encoded)&from=api&replace=0", "\"\(Self.serverOrigin)\(Self.uploadPath)\"")
        let reply = #"[{"id":"\#(Self.fileID)","name":"\#(keptBoth)","size":\#(bytes.count)}]"#
        let submitted = Step(Self.uploadPath + "?ret-json=1", route == .lostReply ? "" : reply,
            status: route == .lostReply ? 503 : 200, uploading: desired, uploadParent: "/" + parentName)
        var steps = Self.connection + before + [libs, oldDirectory] + preflight + preflight + [ticket]
        if route == .directoryChanged { steps += complete }
        else {
            steps += preflight + [submitted]
            if route == .copied { steps += verified }
        }
        let script = Script(steps)
        let session = Self.session(script)
        let server = try SeafileServer(address: Self.installation)
        let home = try await session.connect(to: server, username: Self.owner, password: "generated-password", allowingUploads: true)
        let main = try await session.openFolder(try #require(home.items.first), in: home)
        let child = try await session.openFolder(try #require(main.items.first), in: main)
        #expect(child.canUploadNewFile && !child.canCreateNewItem)
        if route == .directoryChanged {
            await #expect(throws: SeafileFailure.changed) {
                try await session.uploadNewFile(source, named: desired, in: child, excluding: [], history: history) { true }
            }
        } else {
            #expect(try await session.uploadNewFile(source, named: desired, in: child, excluding: [], history: history) { true }
                == (route == .copied ? .created(name: keptBoth, localRecordRetained: false) : .needsReview))
        }
        #expect(await script.remaining == 0)
        #expect(await script.uploads == (route == .directoryChanged ? 0 : 1))
        #expect(try Data(contentsOf: sourceURL) == bytes)
        let records = try await session.pendingUploads(in: child, history: history)
        #expect(records.count == (route == .lostReply ? 1 : 0))
        guard route == .lostReply else { return }
        await session.disconnect()
        let otherBytes = String(repeating: "x", count: bytes.count)
        let occupiedRead = Self.readGeneratedCopy(desired, metadata: occupied, body: otherBytes,
            objectID: Self.rootOID, encodedDirectory: encoded)
        let coldWire = Script(Self.connection + complete + occupiedRead
            + Self.readGeneratedCopy(keptBoth, metadata: published, encodedDirectory: encoded))
        let cold = Self.session(coldWire)
        let reopened = try await cold.connect(to: server, username: Self.owner, password: "generated-password")
        let sameHistory = SeafileUploadHistory(stateDirectory: fixture)
        let pending = try #require(try await cold.pendingUploads(in: reopened, history: sameHistory).first)
        #expect(pending.title == "Notes / Work+Plans / Notes.txt" && pending.id == records.first?.id)
        #expect(try await cold.checkUpload(pending, in: reopened, history: sameHistory) == .matchingCopy(name: keptBoth))
        #expect(await coldWire.remaining == 0)
        #expect(await coldWire.uploads == 0)
    }
    #endif

    @Test func keepBothNameAllowsTheNumberedSuffixForAMaximumLengthRequest() throws {
        let stem = String(repeating: "a", count: 176)
        let intent = SeafileUploadIntent(version: 1, id: UUID(), account: Data(repeating: 1, count: 32),
            libraryID: Self.libraryID, libraryName: "Notes", name: stem + ".txt",
            byteCount: 1, digest: Data(repeating: 2, count: 32))
        try intent.validate()
        #expect(intent.acceptsResultName(stem + " (23).txt"))
        #expect(!intent.acceptsResultName(stem + " (02).txt"))
        #expect(!intent.acceptsResultName(stem + " (2).md"))
    }

    #if DEBUG
    enum DuplicateRoute: CaseIterable, Sendable { case copied, occupied, sourceChanged, readOnly }

    @Test(arguments: DuplicateRoute.allCases)
    func duplicatesTheCheckedSeafileVersionIntoAVacantSibling(_ route: DuplicateRoute) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let history = SeafileUploadHistory(stateDirectory: area)
        let name = "Duplicate.txt", copiedID = Self.fileID
        let copied = Self.fileDetail.replacingOccurrences(of: Self.fileName, with: name)
        let before = Self.libraryRootRows(Self.fileDetail + (route == .occupied ? "," + copied : ""))
        let after = Self.libraryRootRows(Self.fileDetail + "," + copied, version: Self.directoryOID)
        let ticket = Step(Self.uploadLinkRoute, "\"\(Self.serverOrigin)\(Self.uploadPath)\"")
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let validate = [library, Step(Self.detailRoute, route == .sourceChanged
            ? Self.fileDetail.replacingOccurrences(of: Self.fileID, with: Self.directoryOID) : Self.fileDetail)]
        let received = #"[{"id":"\#(copiedID)","name":"\#(name)","size":\#(Self.contents.utf8.count)}]"#
        var steps = Self.connection + before
        if route == .copied || route == .sourceChanged {
            steps += before + Self.readGeneratedCopy(Self.fileName, metadata: Self.fileDetail) + before + [ticket] + validate
            if route == .copied {
                steps += before + [Step(Self.uploadPath + "?ret-json=1", received, uploading: name)]
                    + after + Self.readGeneratedCopy(name, metadata: copied, objectID: copiedID) + after
            }
        }
        let wire = Script(steps), session = Self.session(wire)
        let start = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner,
            password: "generated-password", allowingUploads: route != .readOnly)
        let page = try await session.openFolder(try #require(start.items.first), in: start)
        let row = try #require(page.items.first)
        if route == .copied {
            #expect(try await session.duplicateFile(row, named: name, in: page, history: history) { true }
                == .created(name: name, localRecordRetained: false))
        } else {
            let error: SeafileFailure = switch route {
            case .occupied: .nameInUse
            case .readOnly: .uploadUnavailable
            default: .changed
            }
            await #expect(throws: error) { try await session.duplicateFile(row, named: name, in: page, history: history) { true } }
        }
        #expect(await wire.uploads == (route == .copied ? 1 : 0))
        #expect(await wire.remaining == 0)
        #expect(try await session.pendingUploads(in: page, history: history).isEmpty)
    }

    enum EarlierCopyCase: CaseIterable, Sendable { case copied, occupied, stopped, wrongTicket, changedVersion, lostReply, readOnly }

    @Test(arguments: EarlierCopyCase.allCases)
    func copiesTheExactEarlierSeafileVersionToAVacantName(_ mode: EarlierCopyCase) async throws {
        try await checkEarlierVersionCopy(mode, editing: false)
    }

    @Test(arguments: EarlierCopyCase.allCases)
    func earlierSeafileDraftCanPublishOnlyANewCopyOfTheEditedBytes(_ mode: EarlierCopyCase) async throws {
        try await checkEarlierVersionCopy(mode, editing: true)
    }

    private func checkEarlierVersionCopy(_ mode: EarlierCopyCase, editing: Bool) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let history = SeafileUploadHistory(stateDirectory: area)
        let name = "Earlier.txt", versionBytes = "Generated earlier contents.\n"
        let bytes = editing ? "Generated edited draft.\n" : versionBytes
        let currentCommit = String(repeating: "1", count: 40), earlierCommit = String(repeating: "2", count: 40)
        let sourceID = String(repeating: "e", count: 40)
        let outputID = editing ? String(repeating: "f", count: 40) : sourceID
        let latest = #"{"commit_id":"\#(currentCommit)","rev_file_id":"\#(Self.fileID)","size":\#(Self.contents.utf8.count),"path":"/Notes+One.txt","ctime":"2026-11-24T11:00:00Z"}"#
        let earlier = #"{"commit_id":"\#(earlierCommit)","rev_file_id":"\#(sourceID)","size":\#(versionBytes.utf8.count),"path":"/Notes+One.txt","ctime":"2026-11-24T10:00:00Z"}"#
        let created = #"{"type":"file","id":"\#(outputID)","name":"\#(name)","size":\#(bytes.utf8.count),"mtime":1712345580,"permission":"rw"}"#
        let response = #"[{"id":"\#(outputID)","name":"\#(name)","size":\#(bytes.utf8.count)}]"#
        let before = Self.libraryRootRows(Self.fileDetail + (mode == .occupied ? "," + created : ""))
        let after = Self.libraryRootRows(Self.fileDetail + "," + created, version: Self.directoryOID)
        let copiedRead = Self.readGeneratedCopy(name, metadata: created, body: bytes, objectID: outputID)
        let verify = [Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]"), Step(Self.detailRoute, Self.fileDetail)]
        func catalog(includingPrior: Bool = true) -> [Step] {
            let rows = includingPrior ? latest + "," + earlier : latest
            let route = "api/v2.1/repos/\(Self.libraryID)/file/history/?path=/Notes%2BOne.txt&limit=20"
            return verify + [.init(route, "{\"data\":[\(rows)],\"next_start_commit\":false}")] + verify
        }
        let priorMedia = "/seafhttp/files/generated-earlier-ticket/Notes%2BOne.txt"
        let priorTicket = Self.fileRoute + "/revision/?p=/Notes%2BOne.txt&commit_id=" + earlierCommit
        let uploadTicket = Step(Self.uploadLinkRoute, "\"\(Self.serverOrigin)\(Self.uploadPath)\"")
        let oid = mode == .wrongTicket ? Self.fileID : sourceID
        let versionRead = catalog() + [.init(priorTicket, "\"\(Self.serverOrigin)\(priorMedia)\"", headers: ["oid": oid])]
            + (mode == .wrongTicket ? [] : [.init(priorMedia, versionBytes, media: true)])
        var steps = Self.connection + before + catalog()
        if editing {
            steps += versionRead
            if mode != .wrongTicket { steps += catalog() }
        }
        if mode != .occupied && mode != .readOnly && (!editing || mode != .wrongTicket) {
            if !editing { steps += before }
            if mode != .stopped {
                if editing { steps += catalog() + before }
                else { steps += versionRead }
                if mode != .wrongTicket {
                    steps += before + [uploadTicket] + catalog(includingPrior: mode != .changedVersion)
                }
                if mode != .wrongTicket && mode != .changedVersion {
                    let lost = mode == .lostReply
                    steps += before + [.init(Self.uploadPath + "?ret-json=1", lost ? "" : response,
                        status: lost ? 503 : 200, uploading: name, uploadBody: bytes)]
                    if !lost { steps += after + copiedRead + after }
                }
            }
        }
        let wire = Script(steps), session = Self.session(wire)
        let server = try SeafileServer(address: Self.installation)
        let root = try await session.connect(to: server, username: Self.owner, password: "generated-password",
            allowingUploads: mode != .readOnly)
        let page = try await session.openFolder(try #require(root.items.first), in: root)
        let original = try #require(page.items.first(where: { $0.name == Self.fileName }))
        let versions = try await session.versionHistory(for: original, in: page)
        let chosen = try #require(versions.versions.first)
        #expect(chosen.canCopyToNewFile && chosen.byteCount == Int64(versionBytes.utf8.count))
        let source: SeafileEarlierDraft?
        if editing && mode == .wrongTicket {
            await #expect(throws: SeafileFailure.changed) {
                try await session.readVersionForLocalDraft(chosen.id, from: versions, in: page)
            }
            #expect(await wire.remaining == 0)
            #expect(await wire.uploads == 0)
            return
        } else if editing {
            let draft = try await session.readVersionForLocalDraft(chosen.id, from: versions, in: page)
            #expect(draft.contents.encoded == Data(versionBytes.utf8))
            #expect(await wire.uploads == 0)
            source = draft.source
        } else { source = nil }
        func publish() async throws -> SeafileUploadOutcome {
            if let source {
                let edited = try TextDocumentValue.original(Data(bytes.utf8))
                return try await session.publishTextCopy(edited, named: name, of: original, in: page, history: history, earlier: source) {
                    mode != .stopped
                }
            }
            return try await session.copyEarlierVersion(chosen.id, from: versions, named: name, in: page, history: history) {
                mode != .stopped
            }
        }
        let writes = mode == .copied || mode == .lostReply
        if writes {
            let outcome = try await publish()
            #expect(outcome == (mode == .lostReply ? .needsReview : .created(name: name, localRecordRetained: false)))
        } else {
            let failure: SeafileFailure = mode == .readOnly ? .uploadUnavailable : mode == .occupied ? .nameInUse : .changed
            await #expect(throws: failure) { try await publish() }
        }
        #expect(await wire.remaining == 0)
        #expect(await wire.uploads == (writes ? 1 : 0))
        #expect(try await session.pendingUploads(in: page, history: history).count == (mode == .lostReply ? 1 : 0))
        if mode == .lostReply {
            await session.disconnect()
            let coldWire = Script(Self.connection + after + copiedRead)
            let cold = Self.session(coldWire)
            let connected = try await cold.connect(to: server, username: Self.owner, password: "generated-password")
            let record = try #require(try await cold.pendingUploads(in: connected, history: history).first)
            #expect(try await cold.checkUpload(record, in: connected, history: history) == .matchingCopy(name: name))
            #expect(await coldWire.remaining == 0)
            #expect(await coldWire.uploads == 0)
        }
    }

    enum TrashCopyCase: CaseIterable, Sendable { case copied, occupied, stopped, differentBytes, disappeared, lostReply, incomplete, readOnly }

    @Test(arguments: TrashCopyCase.allCases)
    func copiesOneCheckedRemovedSeafileVersionWithoutRestoringOrReplacing(_ mode: TrashCopyCase) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = SeafileUploadHistory(stateDirectory: state)
        let name = "Recovered.txt", originalName = "Deleted+Note.txt", bytes = "Generated deleted contents.\n"
        let commit = String(repeating: "d", count: 40), objectID = String(repeating: "e", count: 40)
        let item = #"{"type":"file","id":"\#(objectID)","name":"\#(name)","size":\#(bytes.utf8.count),"mtime":1712345580,"permission":"rw"}"#
        let receipt = #"[{"id":"\#(objectID)","name":"\#(name)","size":\#(bytes.utf8.count)}]"#
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let catalog = "api/v2.1/repos/\(Self.libraryID)/trash/?path=/&show_days=90"
        let removed = #"{"obj_name":"\#(originalName)","parent_dir":"/Earlier+Folder/","is_dir":false,"commit_id":"\#(commit)","obj_id":"\#(objectID)","deleted_time":"2026-11-25T10:00:00Z","size":\#(bytes.utf8.count)}"#
        func trash(includingItem: Bool = true, incomplete: Bool = false) -> [Step] {
            let rows = includingItem ? removed : ""
            let body = #"{"data":[\#(rows)],"more":\#(incomplete),"scan_stat":null}"#
            return [library, Step(catalog, body), library]
        }
        let before = Self.libraryRootRows(Self.fileDetail + (mode == .occupied ? "," + item : ""))
        let after = Self.libraryRootRows(Self.fileDetail + "," + item, version: Self.directoryOID)
        let copiedRead = Self.readGeneratedCopy(name, metadata: item, body: bytes, objectID: objectID)
        let media = "/seafhttp/files/generated-deleted-ticket/Deleted%2BNote.txt"
        let historic = Self.fileRoute + "/revision/?p=/Earlier%2BFolder/Deleted%2BNote.txt&commit_id=" + commit
        let ticket = Step(historic, "\"\(Self.serverOrigin)\(media)\"", headers: ["oid": objectID])
        var steps = Self.connection + before + trash(incomplete: mode == .incomplete)
        let submits = mode == .copied || mode == .lostReply
        if submits || mode == .differentBytes || mode == .disappeared {
            let second = mode == .differentBytes ? "X" + bytes.dropFirst() : bytes
            steps += before + trash() + [ticket, .init(media, bytes, media: true)]
                + trash() + [ticket, .init(media, second, media: true)]
            if mode != .differentBytes {
                let uploadTicket = Step(Self.uploadLinkRoute, "\"\(Self.serverOrigin)\(Self.uploadPath)\"")
                steps += before + [uploadTicket] + trash(includingItem: mode != .disappeared)
            }
            if submits {
                let lost = mode == .lostReply
                steps += before + [.init(Self.uploadPath + "?ret-json=1", lost ? "" : receipt,
                    status: lost ? 503 : 200, uploading: name, uploadBody: bytes)]
                if !lost { steps += after + copiedRead + after }
            }
        }

        let wire = Script(steps), session = Self.session(wire)
        let server = try SeafileServer(address: Self.installation)
        let connected = try await session.connect(to: server, username: Self.owner, password: "generated-password",
            allowingUploads: mode != .readOnly)
        let page = try await session.openFolder(try #require(connected.items.first), in: connected)
        let report = try await session.libraryTrash(in: page)
        let selection = try #require(report.items.first)
        #expect(selection.canCopyToNewFile && report.isIncomplete == (mode == .incomplete))
        if submits {
            let outcome = try await session.copyFileFromTrash(selection.id, from: report, named: name, in: page, history: history) { true }
            #expect(outcome == (mode == .lostReply ? .needsReview : .created(name: name, localRecordRetained: false)))
        } else {
            let failure: SeafileFailure = mode == .readOnly ? .uploadUnavailable : mode == .occupied ? .nameInUse : .changed
            await #expect(throws: failure) {
                try await session.copyFileFromTrash(selection.id, from: report, named: name, in: page, history: history) { mode != .stopped }
            }
        }
        #expect(await wire.uploads == (submits ? 1 : 0))
        #expect(await wire.remaining == 0)
        if mode != .readOnly {
            #expect(try await session.pendingUploads(in: page, history: history).count == (mode == .lostReply ? 1 : 0))
        }
        if mode == .lostReply {
            await session.disconnect()
            let coldWire = Script(Self.connection + after + copiedRead)
            let cold = Self.session(coldWire)
            let root = try await cold.connect(to: server, username: Self.owner, password: "generated-password")
            let review = try #require(try await cold.pendingUploads(in: root, history: history).first)
            #expect(try await cold.checkUpload(review, in: root, history: history) == .matchingCopy(name: name))
            let checked = await (coldWire.remaining, coldWire.uploads)
            #expect(checked == (0, 0))
        }
    }

    enum PaneCopyCase: CaseIterable, Sendable {
        case copied, occupied, earlyStop, changedSource, differentAccount, sameFolder, lostReply
        case acrossAccounts, acrossAccountsLostReply, changedSendingAccount, changedReceivingAccount

        var crossesAccounts: Bool {
            [.acrossAccounts, .acrossAccountsLostReply, .changedSendingAccount, .changedReceivingAccount].contains(self)
        }
    }

    @Test(arguments: PaneCopyCase.allCases)
    func copiesOnlyFromTheCheckedSeafilePaneToAnIndependentWritableVisit(_ mode: PaneCopyCase) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = SeafileUploadHistory(stateDirectory: state)
        let name = "Pane Copy.txt", encoded = "Work%2BPlans"
        let directory = "api2/repos/\(Self.libraryID)/dir/?p=/\(encoded)&recursive=0"
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let owner = mode == .differentAccount || mode.crossesAccounts ? "receiving@seafile.example" : Self.owner
        let token = mode.crossesAccounts ? String(repeating: "d", count: 40) : Self.token
        let receivingLibrary = Step(library.route, library.body.replacingOccurrences(of: Self.owner, with: owner))
        let receivingConnection = [Step("api2/auth-token/", #"{"token":"\#(token)"}"#), Self.activityAccount(owner), receivingLibrary]
        let copy = Self.fileDetail.replacingOccurrences(of: Self.fileName, with: name)
        func snapshot(_ copyRow: String, published: Bool) -> (enter: [Step], checked: [Step]) {
            let version = published ? String(repeating: "f", count: 40) : Self.directoryOID
            let atRoot = Self.libraryRootRows(#"{"type":"dir","name":"Work+Plans","id":"\#(version)"}"#,
                version: published ? String(repeating: "7", count: 40) : Self.rootOID).map {
                    $0.route == library.route ? receivingLibrary : $0
                }
            let enter = atRoot + [receivingLibrary, .init(directory, "[\(copyRow)]", headers: ["oid": version, "dir_perm": "rw"])]
            return (enter, enter + atRoot)
        }
        let before = snapshot(mode == .occupied ? copy : "", published: false)
        let after = snapshot(copy, published: true)
        let reachesSource = [.copied, .changedSource, .lostReply].contains(mode) || mode.crossesAccounts
        let lostReply = mode == .lostReply || mode == .acrossAccountsLostReply
        let copiesFile = mode == .copied || mode == .acrossAccounts
        let submitted = copiesFile || lostReply
        var originSteps = Self.withFile
        if reachesSource {
            if mode.crossesAccounts { originSteps.append(Self.activityAccount()) }
            originSteps += Self.fileRead
            if mode.crossesAccounts {
                originSteps.append(Self.activityAccount(mode == .changedSendingAccount ? owner : Self.owner))
            }
            if mode != .changedSendingAccount {
                originSteps += [library, .init(Self.detailRoute, mode == .changedSource
                    ? Self.fileDetail.replacingOccurrences(of: Self.fileID, with: Self.directoryOID) : Self.fileDetail)]
            }
        }
        var targetSteps = receivingConnection + (mode == .sameFolder ? Self.libraryRootRows(Self.fileDetail) : before.enter)
        let copiedRead = Self.readGeneratedCopy(name, metadata: copy, encodedDirectory: encoded).map {
            $0.route == library.route ? receivingLibrary : $0
        }
        if reachesSource {
            if mode.crossesAccounts { targetSteps.append(Self.activityAccount(owner)) }
            let ticket = Step("api2/repos/\(Self.libraryID)/upload-link/?p=/\(encoded)&from=api&replace=0",
                "\"\(Self.serverOrigin)\(Self.uploadPath)\"")
            targetSteps += before.checked + before.checked + [ticket]
            if mode != .changedSource && mode != .changedSendingAccount {
                targetSteps += before.checked
                if mode.crossesAccounts {
                    targetSteps.append(Self.activityAccount(mode == .changedReceivingAccount ? Self.owner : owner))
                }
            }
            if submitted {
                let body = #"[{"id":"\#(Self.fileID)","name":"\#(name)","size":\#(Self.contents.utf8.count)}]"#
                targetSteps += [Step(Self.uploadPath + "?ret-json=1", body,
                    status: lostReply ? 503 : 200, uploading: name, uploadParent: "/Work+Plans")]
            }
            if copiesFile {
                targetSteps += after.checked + copiedRead + after.checked
                if mode.crossesAccounts { targetSteps.append(Self.activityAccount(owner)) }
            }
        }
        let sourceWire = Script(originSteps), destinationWire = Script(targetSteps, loginName: owner, token: token)
        let origin = Self.session(sourceWire), destination = Self.session(destinationWire)
        let (sourcePage, item) = try await Self.openFile(in: origin)
        let offered = try await origin.paneCopySource(item, in: sourcePage)
        let server = try SeafileServer(address: Self.installation)
        let root = try await destination.connect(to: server, username: owner, password: "generated-password", allowingUploads: true)
        let libraryPage = try await destination.openFolder(try #require(root.items.first), in: root)
        let target = if mode == .sameFolder { libraryPage }
            else { try await destination.openFolder(try #require(libraryPage.items.first), in: libraryPage) }
        #expect(target.canReceiveFileCopy(from: sourcePage) == (owner == Self.owner && mode != .sameFolder))
        #expect(target.canReceiveFileCopy(from: sourcePage, allowingDifferentAccount: true) == (mode != .sameFolder))
        if submitted {
            let outcome = try await destination.copyFromConnectedFolder(offered, named: name, in: target, history: history,
                                                                       allowingDifferentAccount: mode.crossesAccounts) { true }
            #expect(outcome == (copiesFile ? .created(name: name, localRecordRetained: false) : .needsReview))
        } else {
            let expected: SeafileFailure = mode == .occupied ? .nameInUse : .changed
            await #expect(throws: expected) {
                try await destination.copyFromConnectedFolder(offered, named: name, in: target, history: history,
                                                              allowingDifferentAccount: mode.crossesAccounts) { mode != .earlyStop }
            }
        }
        #expect(await sourceWire.uploads == 0)
        #expect(await sourceWire.remaining == 0)
        #expect(await destinationWire.uploads == (submitted ? 1 : 0))
        #expect(await destinationWire.remaining == 0)
        let records = try await destination.pendingUploads(in: target, history: history)
        if lostReply {
            if mode.crossesAccounts { #expect(try await origin.pendingUploads(in: sourcePage, history: history).isEmpty) }
            let coldWire = Script(receivingConnection + after.checked + copiedRead, loginName: owner, token: token)
            let cold = Self.session(coldWire)
            let catalog = try await cold.connect(to: server, username: owner, password: "generated-password")
            let record = try #require(records.first)
            #expect(record.title == "Notes / Work+Plans / \(name)")
            #expect(try await cold.checkUpload(record, in: catalog, history: history) == .matchingCopy(name: name))
            #expect(await coldWire.uploads == 0)
            #expect(await coldWire.remaining == 0)
        } else { #expect(records.isEmpty) }
    }

    enum EarlierPaneCopyCase: CaseIterable, Sendable {
        case copied, occupied, wrongTicket, changedVersion, changedDestinationPage, numbered, lostReply
    }

    @Test(arguments: EarlierPaneCopyCase.allCases)
    func copiesTheExactEarlierSeafileVersionToAnotherCheckedPane(_ mode: EarlierPaneCopyCase) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = SeafileUploadHistory(stateDirectory: state)
        let name = "Earlier Pane.txt", actual = mode == .numbered ? "Earlier Pane (1).txt" : name
        let bytes = "Generated earlier-pane content.\n"
        let olderID = String(repeating: "e", count: 40)
        let currentCommit = String(repeating: "1", count: 40), olderCommit = String(repeating: "2", count: 40)
        let current = #"{"commit_id":"\#(currentCommit)","rev_file_id":"\#(Self.fileID)","size":\#(Self.contents.utf8.count),"path":"/Notes+One.txt","ctime":"2026-11-24T11:00:00Z"}"#
        let older = #"{"commit_id":"\#(olderCommit)","rev_file_id":"\#(olderID)","size":\#(bytes.utf8.count),"path":"/Notes+One.txt","ctime":"2026-11-24T10:00:00Z"}"#
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let detail = Step(Self.detailRoute, Self.fileDetail)
        func catalog(includingEarlier: Bool = true) -> [Step] {
            let rows = includingEarlier ? current + "," + older : current
            let route = "api/v2.1/repos/\(Self.libraryID)/file/history/?path=/Notes%2BOne.txt&limit=20"
            return [library, detail, .init(route, #"{"data":[\#(rows)],"next_start_commit":false}"#), library, detail]
        }
        let media = "/seafhttp/files/generated-earlier-pane/Notes%2BOne.txt"
        let versionRoute = Self.fileRoute + "/revision/?p=/Notes%2BOne.txt&commit_id=" + olderCommit
        let versionTicket = Step(versionRoute, "\"\(Self.serverOrigin)\(media)\"",
            headers: ["oid": mode == .wrongTicket ? Self.fileID : olderID])
        let destinationName = "Work+Plans", encodedDestination = "Work%2BPlans"
        let directory = "api2/repos/\(Self.libraryID)/dir/?p=/\(encodedDestination)&recursive=0"
        let copy = #"{"type":"file","id":"\#(olderID)","name":"\#(actual)","size":\#(bytes.utf8.count),"mtime":1712345580,"permission":"rw"}"#
        let occupant = Self.fileDetail.replacingOccurrences(of: Self.fileName, with: name)
        func snapshot(_ rows: String, published: Bool) -> (enter: [Step], checked: [Step]) {
            let childID = published ? String(repeating: "f", count: 40) : Self.directoryOID
            let rootID = published ? String(repeating: "7", count: 40) : Self.rootOID
            let child = #"{"type":"dir","name":"\#(destinationName)","id":"\#(childID)"}"#
            let atRoot = Self.libraryRootRows(Self.fileDetail + "," + child, version: rootID)
            let enter = atRoot + [library, .init(directory, "[\(rows)]", headers: ["oid": childID, "dir_perm": "rw"])]
            return (enter, enter + atRoot)
        }
        let before = snapshot(mode == .occupied ? occupant : "", published: false)
        let after = snapshot(mode == .numbered ? occupant + "," + copy : copy, published: true)
        let readback = Self.readGeneratedCopy(actual, metadata: copy, body: bytes, objectID: olderID,
            encodedDirectory: encodedDestination)
        let mayRead = mode != .occupied && mode != .changedDestinationPage
        let submits = mode == .copied || mode == .numbered || mode == .lostReply
        var sourceSteps = Self.withFile + catalog(), targetSteps = Self.connection + before.enter
        if mode == .changedDestinationPage { targetSteps += before.checked }
        if mayRead {
            sourceSteps += catalog() + [versionTicket]
            targetSteps += before.checked
            if mode != .wrongTicket {
                sourceSteps += [.init(media, bytes, media: true)] + catalog(includingEarlier: mode != .changedVersion)
                let ticketRoute = "api2/repos/\(Self.libraryID)/upload-link/?p=/\(encodedDestination)&from=api&replace=0"
                targetSteps += before.checked + [.init(ticketRoute, "\"\(Self.serverOrigin)\(Self.uploadPath)\"")]
            }
        }
        if submits {
            let response = #"[{"id":"\#(olderID)","name":"\#(actual)","size":\#(bytes.utf8.count)}]"#
            targetSteps += before.checked + [.init(Self.uploadPath + "?ret-json=1", mode == .lostReply ? "" : response,
                status: mode == .lostReply ? 503 : 200, uploading: name, uploadBody: bytes, uploadParent: "/" + destinationName)]
            if mode != .lostReply { targetSteps += after.checked + readback }
            if mode == .copied { targetSteps += after.checked }
        }

        let sourceWire = Script(sourceSteps), targetWire = Script(targetSteps)
        let origin = Self.session(sourceWire), destination = Self.session(targetWire)
        let (sourcePage, item) = try await Self.openFile(in: origin)
        #expect(!sourcePage.canUploadNewFile)
        let report = try await origin.versionHistory(for: item, in: sourcePage)
        let version = try #require(report.versions.first)
        let server = try SeafileServer(address: Self.installation)
        let root = try await destination.connect(to: server, username: Self.owner, password: "generated-password", allowingUploads: true)
        let libraryPage = try await destination.openFolder(try #require(root.items.first), in: root)
        let target = try await destination.openFolder(try #require(libraryPage.items.first(where: \.isFolder)), in: libraryPage)
        let offered = try await origin.priorVersionPaneCopySource(version.id, from: report, in: sourcePage, to: target)
        let currentTarget = if mode == .changedDestinationPage {
            try await destination.refreshFolder(target.folder) { true }
        } else { target }
        if submits {
            let outcome = try await destination.copyFromConnectedFolder(offered, named: name, in: currentTarget, history: history) { true }
            #expect(outcome == (mode == .copied ? .created(name: name, localRecordRetained: false) : .needsReview))
        } else {
            let failure: SeafileFailure = mode == .occupied ? .nameInUse : .changed
            await #expect(throws: failure) {
                try await destination.copyFromConnectedFolder(offered, named: name, in: currentTarget, history: history) { true }
            }
        }
        #expect(await sourceWire.remaining == 0)
        #expect(await sourceWire.uploads == 0)
        #expect(await targetWire.remaining == 0)
        #expect(await targetWire.uploads == (submits ? 1 : 0))
        let records = try await destination.pendingUploads(in: currentTarget, history: history)
        if mode == .numbered || mode == .lostReply {
            let record = try #require(records.first)
            #expect(records.count == 1 && record.title == "Notes / \(destinationName) / \(name)")
            let restored = mode == .numbered
                ? [Self.activityAccount()] + after.checked + readback + after.checked + [Self.activityAccount()]
                : after.checked + readback
            let coldWire = Script(Self.connection + restored)
            let cold = Self.session(coldWire)
            let coldPage = try await cold.connect(to: server, username: Self.owner, password: "generated-password")
            let expected: SeafileUploadState = mode == .numbered ? .acknowledgedCopy(name: actual) : .matchingCopy(name: actual)
            #expect(try await cold.checkUpload(record, in: coldPage, history: history) == expected)
            #expect(await coldWire.remaining == 0)
            #expect(await coldWire.uploads == 0)
        } else { #expect(records.isEmpty) }
    }

    enum GroupResult: CaseIterable, Sendable { case complete, occupied, stopped, changed, renamedByServer }

    @Test(arguments: GroupResult.allCases)
    func groupedUploadsRequireVacantNamesAndCarryOnlyVerifiedAdditions(_ result: GroupResult) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let names = ["First.txt", "Second.txt"]
        let bytes = Data(Self.contents.utf8)
        var sources: [SeafileUploadSelection] = []
        for name in names {
            let url = fixture.appendingPathComponent(name)
            try bytes.write(to: url, options: .withoutOverwriting)
            sources.append(try await SeafileUploadSelection.observe(url, excluding: [], retaining: UUID()))
        }
        func row(_ name: String) -> String { Self.fileDetail.replacingOccurrences(of: Self.fileName, with: name) }
        func submission(_ name: String, accepted: String) -> Step {
            .init(Self.uploadPath + "?ret-json=1",
                #"[{"id":"\#(Self.fileID)","name":"\#(accepted)","size":\#(bytes.count)}]"#, uploading: name)
        }
        let ticket = Step(Self.uploadLinkRoute, "\"\(Self.serverOrigin)\(Self.uploadPath)\"")
        let initial = Self.libraryRootRows(result == .occupied ? row("SECOND.txt") : "")
        let acceptedFirst = result == .renamedByServer ? "First (1).txt" : names[0]
        let verifiedFirst = Self.libraryRootRows(row(acceptedFirst), version: Self.directoryOID)
        var steps = Self.connection + initial + initial
        if result != .occupied {
            steps += initial + initial + [ticket] + initial + [submission(names[0], accepted: acceptedFirst)]
            steps += verifiedFirst + Self.readGeneratedCopy(acceptedFirst, metadata: row(acceptedFirst))
            if result != .renamedByServer { steps += verifiedFirst }
        }
        if result == .complete {
            let final = Self.libraryRootRows(row(names[0]) + "," + row(names[1]), version: String(repeating: "e", count: 40))
            steps += verifiedFirst + verifiedFirst + [ticket] + verifiedFirst + [submission(names[1], accepted: names[1])]
            steps += final + Self.readGeneratedCopy(names[1], metadata: row(names[1])) + final
        } else if result == .changed {
            // The second request sees a later version with an unrelated addition.
            steps += Self.libraryRootRows(row(names[0]) + "," + row("Other.txt"), version: String(repeating: "f", count: 40))
        }
        let script = Script(steps)
        let session = Self.session(script)
        let start = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner,
            password: "generated-password", allowingUploads: true)
        let page = try await session.openFolder(try #require(start.items.first), in: start)
        let history = SeafileUploadHistory(stateDirectory: fixture)
        let report = try await session.uploadNewFiles(sources, excluding: [], in: page, history: history, confirming: { true }) { done, total in
            #expect(total == names.count)
            if result == .stopped, done == 1 { withUnsafeCurrentTask { $0?.cancel() } }
        }
        switch (result, report.stop) {
        case (.complete, nil): #expect(report.verified == 2)
        case (.occupied, .refused(let name, let reason)):
            #expect(report.verified == 0 && name == names[1] && reason == SeafileFailure.nameInUse.userMessage)
        case (.stopped, .cancelled): #expect(report.verified == 1)
        case (.changed, .refused(let name, let reason)):
            #expect(report.verified == 1 && name == names[1] && reason == SeafileFailure.changed.userMessage)
        case (.renamedByServer, .unconfirmed(let name)): #expect(report.verified == 0 && name == names[0])
        default: Issue.record("Unexpected grouped Seafile outcome")
        }
        let submitted = result == .complete ? 2 : result == .occupied ? 0 : 1
        #expect(await script.uploads == submitted)
        #expect(await script.remaining == 0)
        let pending = try await session.pendingUploads(in: page, history: history)
        #expect(pending.map(\.title) == (result == .renamedByServer ? ["Notes / First.txt"] : []))
        for name in names { #expect(try Data(contentsOf: fixture.appendingPathComponent(name)) == bytes) }
    }

    @Test func seafileUploadRefusesRetargetedTicketsAndConfirmsTheDisplayedRootVersion() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let local = fixture.appendingPathComponent("Notes.txt")
        try Data(Self.contents.utf8).write(to: local, options: .withoutOverwriting)
        let source = try await SeafileUploadSelection.observe(local, excluding: [], retaining: UUID())
        let history = SeafileUploadHistory(stateDirectory: fixture)
        let root = Self.libraryRootRows("")
        let foreign = Step(Self.uploadLinkRoute, "\"https://foreign.example:8443\(Self.uploadPath)\"")
        let unsafe = Step(Self.uploadLinkRoute, "\"\(Self.serverOrigin)\(Self.uploadPath)?replace=1\"")
        let ticket = Step(Self.uploadLinkRoute, "\"\(Self.serverOrigin)\(Self.uploadPath)\"")
        let phases: [[Step]] = [Self.connection, root, root, root, [foreign], root, root, [unsafe],
            root, root, [ticket], Self.libraryRootRows("", version: Self.directoryOID)]
        let script = Script(Array(phases.joined()))
        let session = Self.session(script)
        let start = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner,
            password: "generated-password", allowingUploads: true)
        let page = try await session.openFolder(try #require(start.items.first), in: start)
        for _ in 0..<2 {
            await #expect(throws: SeafileFailure.unexpectedUploadLink) {
                try await session.uploadNewFile(source, named: "Notes.txt", in: page, excluding: [], history: history) { true }
            }
        }
        await #expect(throws: SeafileFailure.changed) {
            try await session.uploadNewFile(source, named: "Notes.txt", in: page, excluding: [], history: history) { true }
        }
        #expect(try await session.pendingUploads(in: page, history: history).isEmpty)
        #expect(await script.uploads == 0)
        #expect(await script.remaining == 0)
    }

    enum NewItemRoute: CaseIterable, Sendable { case folder, file, occupied, numberedLocation, foreignLocation, uploadOnly, parentChanged }

    enum FolderUploadRoute: CaseIterable, Sendable { case complete, empty, changedChild, changedSource, lostSecondReply }

    @Test(arguments: FolderUploadRoute.allCases)
    func uploadsOnlyIntoTheVerifiedNewSeafileFolder(_ route: FolderUploadRoute) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let directory = area.appendingPathComponent("Generated Local Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let names = ["First.txt", "Second.txt"], name = "Collected"
        if route != .empty {
            for file in names { try Data(Self.contents.utf8).write(to: directory.appendingPathComponent(file), options: .withoutOverwriting) }
        }
        let source = try await SeafileUploadFolder.observe(directory, excluding: [], retaining: UUID())
        if route == .changedSource {
            try Data(Self.contents.utf8).write(to: directory.appendingPathComponent("Added.txt"), options: .withoutOverwriting)
        }
        let history = SeafileUploadHistory(stateDirectory: area)
        let folderEndpoint = "api2/repos/\(Self.libraryID)/dir/", childPath = folderEndpoint + "?p=/Collected&recursive=0"
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let before = Self.libraryRootRows("")
        let folderURL = Self.installation + folderEndpoint + "?p=//Collected"
        let create = Step(folderEndpoint + "?p=/Collected", #""success""#, status: 201, headers: ["Location": folderURL],
            creating: "operation=mkdir&create_parents=false")
        let ticket = Step("api2/repos/\(Self.libraryID)/upload-link/?p=/Collected&from=api&replace=0", "\"\(Self.serverOrigin)\(Self.uploadPath)\"")
        func fileRow(_ file: String) -> String { Self.fileDetail.replacingOccurrences(of: Self.fileName, with: file) }
        func snapshot(_ files: [String]) -> (root: [Step], child: [Step], resolved: [Step]) {
            let version = String(repeating: ["1", "2", "3"][files.count], count: 40)
            let root = Self.libraryRootRows(#"{"type":"dir","name":"Collected","id":"\#(version)"}"#,
                version: String(repeating: ["7", "8", "9"][files.count], count: 40))
            let entries = files.map(fileRow).joined(separator: ",")
            let child = [library, Step(childPath, "[\(entries)]", headers: ["oid": version, "dir_perm": "rw"])]
            return (root, child, root + child + root)
        }
        func submitted(_ file: String, status: Int) -> Step {
            let reply = #"[{"id":"\#(Self.fileID)","name":"\#(file)","size":\#(Self.contents.utf8.count)}]"#
            return Step(Self.uploadPath + "?ret-json=1", status == 200 ? reply : "", status: status, uploading: file, uploadParent: "/Collected")
        }
        let empty = snapshot([]), first = snapshot([names[0]]), after = snapshot(names)
        let firstRead = Self.readGeneratedCopy(names[0], metadata: fileRow(names[0]), encodedDirectory: name)
        let secondRead = Self.readGeneratedCopy(names[1], metadata: fileRow(names[1]), encodedDirectory: name)
        var steps = Self.connection + before
        if route != .changedSource { steps += before + [create] + empty.root + empty.child + empty.root }
        switch route {
        case .changedSource, .empty: break
        case .changedChild: steps += first.resolved
        case .complete, .lostSecondReply:
            let firstUpload: [[Step]] = [empty.resolved, empty.resolved, empty.resolved, [ticket],
                empty.resolved, [submitted(names[0], status: 200)]]
            steps.append(contentsOf: firstUpload.joined())
            steps += first.resolved + firstRead + first.resolved
            let secondUpload: [[Step]] = [first.resolved, first.resolved, [ticket], first.resolved,
                [submitted(names[1], status: route == .complete ? 200 : 503)]]
            steps.append(contentsOf: secondUpload.joined())
            if route == .complete { steps += after.resolved + secondRead + after.resolved }
        }
        let wire = Script(steps), session = Self.session(wire), server = try SeafileServer(address: Self.installation)
        let start = try await session.connect(to: server, username: Self.owner, password: "generated-password",
            allowingUploads: true, allowingNewItems: true)
        let page = try await session.openFolder(try #require(start.items.first), in: start)
        if route == .changedSource {
            await #expect(throws: SeafileFailure.localUploadChanged) {
                try await session.uploadLocalFolder(source, named: name, in: page, excluding: [], history: history,
                    confirming: { true }, reporting: { _, _ in })
            }
        } else {
            let result = try await session.uploadLocalFolder(source, named: name, in: page, excluding: [], history: history,
                confirming: { true }, reporting: { _, _ in })
            #expect(result.folder == .created(name: name, localRecordRetained: false))
            switch route {
            case .complete: #expect(result.files?.verified == names.count && result.files?.stop == nil)
            case .empty: #expect(result.files == nil)
            case .changedChild:
                guard case .refused = result.files?.stop else { Issue.record("The changed child must refuse publication"); return }
                #expect(result.files?.verified == 0)
            case .lostSecondReply:
                guard case .unconfirmed(let file) = result.files?.stop else { Issue.record("The second upload needs review"); return }
                #expect(result.files?.verified == 1 && file == names[1])
            case .changedSource: break
            }
        }
        #expect(await wire.remaining == 0)
        #expect(await wire.creates == (route == .changedSource ? 0 : 1))
        #expect(await wire.uploads == (route == .complete || route == .lostSecondReply ? 2 : 0))
        let pending = try await session.pendingUploads(in: page, history: history)
        if route == .lostSecondReply {
            #expect(pending.map(\.title) == ["Notes / Collected / Second.txt"])
            await session.disconnect()
            let recoveryWire = Script(Self.connection + after.resolved + secondRead)
            let cold = Self.session(recoveryWire)
            let reopened = try await cold.connect(to: server, username: Self.owner, password: "generated-password")
            let record = try #require((try await cold.pendingUploads(in: reopened, history: history)).first)
            #expect(try await cold.checkUpload(record, in: reopened, history: history) == .matchingCopy(name: names[1]))
            #expect(await recoveryWire.remaining == 0)
            #expect(await recoveryWire.uploads == 0)
        } else { #expect(pending.isEmpty) }
        for file in source.fileNames { #expect(try Data(contentsOf: directory.appendingPathComponent(file)) == Data(Self.contents.utf8)) }
    }

    @Test(arguments: NewItemRoute.allCases, [false, true])
    func newItemsRequireExplicitConsentAndAnExactCreatedLocation(_ route: NewItemRoute, nested: Bool) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let kind: SeafileNewItemKind = route == .file ? .textFile : .folder
        let name = kind == .folder ? "Work" : "Blank.txt"
        let folderPath = "api2/repos/\(Self.libraryID)/dir/"
        let address = kind == .folder ? folderPath : Self.fileRoute + "/"
        let parent = nested ? "Work%2BPlans" : ""
        let requested = (nested ? "/" + parent + "/" : "/") + name
        let headers = ["oid": Self.fileID, "dir_perm": "rw"]
        let row: String
        if kind == .folder { row = #"{"type":"dir","name":"Work","id":"\#(Self.fileID)"}"# }
        else {
            row = Self.fileDetail.replacingOccurrences(of: Self.fileName, with: name)
                .replacingOccurrences(of: "\"size\":\(Self.contents.utf8.count)", with: "\"size\":0")
        }
        let library = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let child = [library, Step(folderPath + "?p=" + requested + "&recursive=0", "[]", headers: headers)]
        func snapshot(_ rows: String, published: Bool) -> (enter: [Step], check: [Step]) {
            let version = published ? Self.directoryOID : Self.rootOID
            guard nested else {
                let listing = Self.libraryRootRows(rows, version: version)
                return (listing, listing)
            }
            let root = Self.libraryRootRows(#"{"type":"dir","name":"Work+Plans","id":"\#(version)"}"#,
                version: String(repeating: published ? "f" : "e", count: 40))
            let existing = #"{"type":"dir","name":"Checked Sibling","id":"\#(Self.fileID)"}"#
            let contents = rows.isEmpty ? existing : existing + "," + rows
            let folder = Step(folderPath + "?p=/" + parent + "&recursive=0", "[\(contents)]", headers: ["oid": version, "dir_perm": "rw"])
            let enter = root + [library, folder]
            return (enter, enter + root)
        }
        let before = snapshot(route == .occupied ? row : "", published: false)
        let after = snapshot(row, published: true).check
        var steps = Self.connection + before.enter
        if route != .occupied && route != .uploadOnly {
            let prefix = route == .foreignLocation ? "https://foreign.example:8443/team/" : Self.installation
            let returned = route == .numberedLocation ? "Work%20(1)" : name
            let location = prefix + address + "?p=" + (nested ? "/" + parent + "/" : kind == .folder ? "//" : "/") + returned
            let form = kind == .folder ? "operation=mkdir&create_parents=false" : "operation=create"
            let request = Step(address + "?p=" + requested, #""success""#, status: 201, headers: ["Location": location], creating: form)
            switch route {
            case .folder: steps += before.check + [request] + after + child + after
            case .file: steps += before.check + [request] + after + Self.readGeneratedCopy(name, metadata: row, body: "", encodedDirectory: parent) + after
            case .numberedLocation, .foreignLocation: steps += before.check + [request]
            case .parentChanged: steps += after
            case .occupied, .uploadOnly: break
            }
        }
        let script = Script(steps)
        let session = Self.session(script)
        let start = try await session.connect(to: SeafileServer(address: Self.installation), username: Self.owner,
            password: "generated-password", allowingUploads: true, allowingNewItems: route != .uploadOnly)
        let root = try await session.openFolder(try #require(start.items.first), in: start)
        let page = if nested { try await session.openFolder(try #require(root.items.first), in: root) } else { root }
        let history = SeafileUploadHistory(stateDirectory: fixture)
        #expect(!start.canCreateNewItem && page.canUploadNewFile && page.canCreateNewItem == (route != .uploadOnly))
        if route == .occupied || route == .uploadOnly || route == .parentChanged {
            let expected: SeafileFailure = switch route {
            case .occupied: .nameInUse
            case .uploadOnly: .uploadUnavailable
            default: .changed
            }
            await #expect(throws: expected) { try await session.createNewItem(kind, named: name, in: page, history: history) { true } }
            #expect(await script.creates == 0)
            #expect(try await session.pendingUploads(in: page, history: history).isEmpty)
        } else {
            let outcome = try await session.createNewItem(kind, named: name, in: page, history: history) { true }
            #expect(await script.creates == 1)
            if route == .folder || route == .file {
                #expect(outcome == .created(name: name, localRecordRetained: false))
                #expect(try await session.pendingUploads(in: page, history: history).isEmpty)
            } else {
                #expect(outcome == .needsReview)
                await session.disconnect()
                let coldScript = Script(Self.connection + after + child + after)
                let cold = Self.session(coldScript)
                let page = try await cold.connect(to: SeafileServer(address: Self.installation), username: Self.owner, password: "generated-password")
                let records = try await cold.pendingUploads(in: page, history: history)
                #expect(records.map(\.title) == [nested ? "Notes / Work+Plans / Work" : "Notes / Work"])
                #expect(try await cold.checkUpload(try #require(records.first), in: page, history: history) == .matchingCopy(name: name))
                #expect(await coldScript.creates == 0)
                #expect(await coldScript.remaining == 0)
            }
        }
        #expect(await script.remaining == 0)
    }

    enum LibraryCreation: CaseIterable, Sendable { case created, noOptIn, stopped, occupiedBeforeSubmit, lostReply, existingID }

    @Test(arguments: LibraryCreation.allCases)
    func createsOneSeafileLibraryAndKeepsUnconfirmedNamesInActivity(_ mode: LibraryCreation) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = SeafileUploadHistory(stateDirectory: fixture)
        let name = "QA Library"
        let newID = "98b4630b-d201-4719-b2d5-a99df3360241"
        let row = Self.libraryJSON.replacingOccurrences(of: Self.libraryID, with: newID).replacingOccurrences(of: "Notes", with: name)
        let catalog = Step("api2/repos/?type=mine", "[\(Self.libraryJSON)]")
        let updated = Step("api2/repos/?type=mine", "[\(Self.libraryJSON),\(row)]")
        let account = Step("api2/account/info/", #"{"email":"\#(Self.owner)"}"#)
        let empty = Step("api2/repos/\(newID)/dir/?p=/&recursive=0", "[]", headers: ["oid": Self.rootOID, "dir_perm": "rw"])
        let reported = mode == .existingID ? Self.libraryID : newID
        let receipt = #"{"repo_id":"\#(reported)","repo_name":"\#(name)","repo_size":0,"email":"\#(Self.owner)","permission":"rw","encrypted":""}"#
        let didSend = [.created, .lostReply, .existingID].contains(mode)
        var steps = Self.connection
        if didSend || mode == .occupiedBeforeSubmit {
            steps += [account, catalog, account, mode == .occupiedBeforeSubmit ? updated : catalog]
        }
        if didSend {
            steps.append(.init("api2/repos/?from=web", receipt, status: mode == .lostReply ? 503 : 200,
                creating: #"{"name":"QA Library"}"#))
        }
        if mode == .created { steps += [account, updated, updated, empty, account] }
        let wire = Script(steps), session = Self.session(wire)
        let server = try SeafileServer(address: Self.installation)
        let page = try await session.connect(to: server, username: Self.owner, password: "generated-password",
            allowingUploads: true, allowingNewItems: true, allowingLibraryCreation: mode != .noOptIn)
        #expect(page.canCreateLibrary == (mode != .noOptIn))
        if didSend {
            let outcome = try await session.createLibrary(named: name, in: page, history: history) { true }
            #expect(outcome == (mode == .created ? .created(name: name, localRecordRetained: false) : .needsReview))
            #expect(try await session.pendingLibraryCreations(in: page, history: history).count == (mode == .created ? 0 : 1))
        } else {
            let failure: SeafileFailure = switch mode {
            case .noOptIn: .uploadUnavailable
            case .occupiedBeforeSubmit: .nameInUse
            default: .changed
            }
            await #expect(throws: failure) { try await session.createLibrary(named: name, in: page, history: history) { mode != .stopped } }
            #expect(try await session.pendingLibraryCreations(in: page, history: history).isEmpty)
        }
        #expect(await wire.creates == (didSend ? 1 : 0))
        #expect(await wire.remaining == 0)
        #expect(try await session.pendingUploads(in: page, history: history).isEmpty)
        await session.disconnect()
        if mode == .lostReply {
            let coldWire = Script(Array(Self.connection.prefix(2)) + [updated, account, updated, updated, empty, account])
            let cold = Self.session(coldWire)
            let sameAccount = try await cold.connect(to: server, username: Self.owner, password: "generated-password")
            let records = try await cold.pendingLibraryCreations(in: sameAccount, history: history)
            let review = try #require(records.first)
            #expect(records.count == 1 && review.name == name && !sameAccount.canCreateLibrary)
            #expect(try await cold.checkLibraryCreation(review, in: sameAccount, history: history) == .matchingEmptyLibrary)
            #expect(try await cold.pendingLibraryCreations(in: sameAccount, history: history).count == 1)
            #expect(await coldWire.creates == 0)
            #expect(await coldWire.remaining == 0)
            try await cold.clearLibraryCreation(review, in: sameAccount, history: history)
            #expect(try await cold.pendingLibraryCreations(in: sameAccount, history: history).isEmpty)
        }
    }

    enum LibraryRename: CaseIterable, Sendable { case verified, noOptIn, readOnly, lateOccupied, changedHead, changedRoot, lostReply }

    @Test(arguments: LibraryRename.allCases)
    func renamesOnlyOneOwnedSeafileLibraryAndKeepsItsRoot(_ mode: LibraryRename) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = SeafileUploadHistory(stateDirectory: fixture)
        let name = "QA-Renamed"
        let firstHead = String(repeating: "a", count: 40), newHead = String(repeating: "b", count: 40)
        let path = "api2/repos/\(Self.libraryID)/", catalogPath = "api2/repos/?type=mine"
        let catalog = Step(catalogPath, "[\(Self.libraryJSON)]")
        let renamedRow = Self.libraryJSON.replacingOccurrences(of: "Notes", with: name)
        let renamed = Step(catalogPath, "[\(renamedRow)]")
        let occupied = renamedRow.replacingOccurrences(of: Self.libraryID, with: "98b4630b-d201-4719-b2d5-a99df3360241")
        let account = Step("api2/account/info/", #"{"email":"\#(Self.owner)"}"#)
        func details(_ name: String, head: String, root: String = Self.rootOID) -> Step {
            .init(path, #"{"type":"repo","id":"\#(Self.libraryID)","name":"\#(name)","owner":"self","permission":"rw","encrypted":false,"root":"\#(root)","head_commit_id":"\#(head)"}"#)
        }
        let before = details("Notes", head: firstHead)
        let after = details(name, head: newHead, root: mode == .changedRoot ? String(repeating: "c", count: 40) : Self.rootOID)
        let checks = [account, catalog, before]
        let doSubmit = [.verified, .changedRoot, .lostReply].contains(mode)
        var steps = Self.connection
        switch mode {
        case .noOptIn: break
        case .readOnly:
            steps[steps.count - 1] = Step(catalogPath, "[\(Self.libraryJSON.replacingOccurrences(of: #""rw""#, with: #""r""#))]")
        case .lateOccupied:
            steps += checks + [account, .init(catalogPath, "[\(Self.libraryJSON),\(occupied)]")]
        case .changedHead:
            steps += checks + [account, catalog, details("Notes", head: newHead)]
        case .verified, .changedRoot, .lostReply:
            steps += checks + checks + [.init(path + "?op=rename", #""success""#, status: mode == .lostReply ? 503 : 200,
                creating: "repo_name=QA-Renamed")]
            if mode != .lostReply { steps += [account, renamed, after, account] }
        }
        let wire = Script(steps), session = Self.session(wire), server = try SeafileServer(address: Self.installation)
        let page = try await session.connect(to: server, username: Self.owner, password: "generated-password",
            allowingLibraryRename: mode != .noOptIn)
        let library = try #require(page.items.first)
        #expect(page.canRenameLibrary(library) == (mode != .noOptIn && mode != .readOnly))
        #expect(!page.canCreateLibrary)
        if doSubmit {
            let outcome = try await session.renameLibrary(library, to: name, in: page, history: history) { true }
            #expect(outcome == (mode == .verified ? .created(name: name, localRecordRetained: false) : .needsReview))
            #expect(try await session.pendingLibraryChanges(in: page, history: history).count == (mode == .verified ? 0 : 1))
        } else {
            let failure: SeafileFailure = switch mode {
            case .noOptIn, .readOnly: .libraryRenameUnavailable
            case .lateOccupied: .nameInUse
            default: .changed
            }
            await #expect(throws: failure) { try await session.renameLibrary(library, to: name, in: page, history: history) { true } }
            #expect(try await session.pendingLibraryChanges(in: page, history: history).isEmpty)
        }
        #expect(await wire.creates == (doSubmit ? 1 : 0))
        #expect(await wire.remaining == 0)
        #expect(try await session.pendingLibraryCreations(in: page, history: history).isEmpty)
        await session.disconnect()
        if mode == .lostReply {
            let coldWire = Script(Array(Self.connection.prefix(2)) + [renamed, account, renamed, after, account])
            let cold = Self.session(coldWire)
            let current = try await cold.connect(to: server, username: Self.owner, password: "generated-password")
            let reports = try await cold.pendingLibraryChanges(in: current, history: history)
            guard reports.count == 1, case .rename(let review) = reports[0] else { Issue.record("Missing pending library rename"); return }
            #expect(review.name == name && review.originalName == "Notes")
            let firstItem = try #require(current.items.first)
            #expect(!current.canRenameLibrary(firstItem))
            #expect(try await cold.checkLibraryRename(review, in: current, history: history) == .newNameVisible)
            #expect(try await cold.pendingLibraryChanges(in: current, history: history).count == 1)
            #expect(await coldWire.creates == 0)
            #expect(await coldWire.remaining == 0)
            try await cold.clearLibraryRename(review, in: current, history: history)
            #expect(try await cold.pendingLibraryChanges(in: current, history: history).isEmpty)
        }
    }

    private static let serverOrigin = "https://seafile.example:8443"
    private static let fileID = String(repeating: "d", count: 40)
    private static let fileName = "Notes+One.txt"
    private static let contents = "Read only on the server.\n"
    private static let mediaPath = "/seafhttp/files/generated-onetime-token/Notes%2BOne.txt"
    private static let uploadPath = "/seafhttp/upload-api/7029b7e2-04da-4971-b0ca-2ad65eb716bc"
    private static var uploadLinkRoute: String { "api2/repos/\(libraryID)/upload-link/?p=/&from=api&replace=0" }
    private static var fileRoute: String { "api2/repos/\(libraryID)/file" }
    private static var detailRoute: String { fileRoute + "/detail/?p=/Notes%2BOne.txt" }
    private static var fileDetail: String {
        #"{"type":"file","id":"\#(fileID)","name":"\#(fileName)","size":\#(contents.utf8.count),"mtime":1712345580,"permission":"rw"}"#
    }
    private static var withFile: [Step] {
        connection + [.init("api2/repos/?type=mine", "[\(libraryJSON)]"),
            .init("api2/repos/\(libraryID)/dir/?p=/&recursive=0", "[\(fileDetail)]", headers: ["oid": rootOID, "dir_perm": "rw"])]
    }
    private static func ticket(_ address: String) -> Step {
        .init(fileRoute + "/?p=/Notes%2BOne.txt&op=download&reuse=0", "\"\(address)\"", headers: ["oid": fileID])
    }
    private static var fileRead: [Step] {
        let library = Step("api2/repos/?type=mine", "[\(libraryJSON)]")
        let metadata = Step(detailRoute, fileDetail)
        return [library, metadata, ticket(serverOrigin + mediaPath), .init(mediaPath, contents, media: true), library, metadata]
    }

    private static func libraryRootRows(_ rows: String, version: String = rootOID) -> [Step] {
        [.init("api2/repos/?type=mine", "[\(libraryJSON)]"),
         .init("api2/repos/\(libraryID)/dir/?p=/&recursive=0", "[\(rows)]", headers: ["oid": version, "dir_perm": "rw"])]
    }

    private static func readGeneratedCopy(_ name: String, metadata: String, body: String = contents, objectID: String = fileID,
                                          encodedDirectory: String = "") -> [Step] {
        let library = Step("api2/repos/?type=mine", "[\(libraryJSON)]")
        let segment = name.replacingOccurrences(of: " ", with: "%20")
        let path = "/seafhttp/files/generated-onetime-token/" + segment
        let query = segment.replacingOccurrences(of: "+", with: "%2B")
        let selected = (encodedDirectory.isEmpty ? "" : encodedDirectory + "/") + query
        let detail = Step(fileRoute + "/detail/?p=/" + selected, metadata)
        let token = Step(fileRoute + "/?p=/\(selected)&op=download&reuse=0", "\"\(serverOrigin)\(path)\"", headers: ["oid": objectID])
        return [library, detail, token, .init(path, body, media: true), library, detail]
    }

    private static func openFile(in session: SeafileSession) async throws -> (SeafilePage, SeafileItem) {
        let initial = try await session.connect(to: SeafileServer(address: installation), username: owner, password: "generated-password")
        let page = try await session.openFolder(try #require(initial.items.first), in: initial)
        return (page, try #require(page.items.first))
    }

    private static var connection: [Step] {
        [.init("api2/auth-token/", #"{"token":"\#(token)"}"#), .init("api2/account/info/", #"{"email":"\#(owner)"}"#),
         .init("api2/repos/?type=mine", "[\(libraryJSON)]")]
    }

    private static func activityAccount(_ login: String = SeafileTests.owner) -> Step {
        .init("api2/account/info/", #"{"email":"\#(login)"}"#)
    }

    private static func session(_ script: Script, allowingServerChanges: Bool = true) -> SeafileSession {
        SeafileSession(allowingServerChanges: allowingServerChanges, generatedRequest: { request, limit in try await script.send(request, limit: limit) })
    }

    private struct Step: Sendable {
        let route: String
        let body: String
        let status: Int
        let headers: [String: String]
        let code: String?
        let media: Bool
        let uploading: String?
        let uploadBody: String?
        let uploadParent: String
        let creating: String?

        init(_ route: String, _ body: String, status: Int = 200, headers: [String: String] = [:], code: String? = nil,
             media: Bool = false, uploading: String? = nil, uploadBody: String? = nil, creating: String? = nil, uploadParent: String = "/") {
            self.route = route
            self.body = body
            self.status = status
            self.headers = headers
            self.code = code
            self.media = media
            self.uploading = uploading
            self.uploadBody = uploadBody
            self.uploadParent = uploadParent
            self.creating = creating
        }
    }

    private actor Script {
        private var steps: [Step]
        private let loginName: String
        private let token: String
        private var device: String?
        private(set) var uploads = 0
        private(set) var creates = 0
        private(set) var starRemovals = 0
        var remaining: Int { steps.count }
        init(_ steps: [Step], loginName: String = SeafileTests.owner, token: String = SeafileTests.token) {
            self.steps = steps
            self.loginName = loginName
            self.token = token
        }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let step = try #require(steps.first)
            steps.removeFirst()
            if let name = step.uploading {
                uploads += 1
                #expect(request.url?.absoluteString == SeafileTests.serverOrigin + step.route)
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil && request.value(forHTTPHeaderField: "Cookie") == nil)
                let type = try #require(request.value(forHTTPHeaderField: "Content-Type"))
                let boundary = type.replacingOccurrences(of: "multipart/form-data; boundary=", with: "")
                let exact = "--\(boundary)\r\nContent-Disposition: form-data; name=\"parent_dir\"\r\n\r\n\(step.uploadParent)\r\n"
                    + "--\(boundary)\r\nContent-Disposition: form-data; name=\"replace\"\r\n\r\n0\r\n"
                    + "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\n"
                    + "Content-Type: application/octet-stream\r\n\r\n\(step.uploadBody ?? SeafileTests.contents)\r\n--\(boundary)--\r\n"
                #expect(request.httpBody == Data(exact.utf8))
                return (step.status, Data(step.body.utf8), step.headers)
            }
            if step.media {
                #expect(request.url?.absoluteString == SeafileTests.serverOrigin + step.route)
                #expect(request.httpMethod == "GET" && request.httpBody == nil)
                #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil && request.value(forHTTPHeaderField: "Cookie") == nil)
                let data = Data(step.body.utf8)
                #expect((step.headers["Content-Length"].flatMap(Int.init) ?? data.count) == limit)
                return (step.status, data, step.headers)
            }
            if let form = step.creating {
                creates += 1
                #expect(request.url?.absoluteString == SeafileTests.installation + step.route)
                #expect(request.httpMethod == "POST" && request.httpBody == Data(form.utf8))
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token)
                let content = step.route == "api2/repos/?from=web" ? "application/json" : "application/x-www-form-urlencoded"
                #expect(request.value(forHTTPHeaderField: "Content-Type") == content)
                #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
                return (step.status, Data(step.body.utf8), step.headers)
            }
            if step.route.hasPrefix("api/v2.1/starred-items/?repo_id=") {
                starRemovals += 1
                #expect(request.url?.absoluteString == SeafileTests.installation + step.route)
                #expect(request.httpMethod == "DELETE" && request.httpBody == nil && limit == 16 << 10)
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token)
                return (step.status, Data(step.body.utf8), step.headers)
            }
            #expect(request.url?.absoluteString == SeafileTests.installation + step.route)
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
            let login = step.route == "api2/auth-token/"
            let serverCheck = step.route == "api2/server-info/"
            #expect(request.httpMethod == (login ? "POST" : "GET"))
            #expect(request.value(forHTTPHeaderField: "Authorization") == (login || serverCheck ? nil : "Bearer " + token))
            if serverCheck { #expect(limit == 16 << 10) }
            #expect(request.value(forHTTPHeaderField: "X-Seafile-OTP") == step.code)
            #expect(request.value(forHTTPHeaderField: "X-Seafile-2FA-Trust-Device") == nil)
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
            if login {
                let data = try #require(request.httpBody)
                let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: String])
                let observedDevice = try #require(fields["device_id"])
                #expect(fields.count == 5 && fields["username"] == loginName && fields["password"] == "generated-password")
                #expect(fields["platform"] == "mac" && fields["device_name"] == "Traverse")
                #expect(UUID(uuidString: observedDevice) != nil)
                if let device { #expect(device == observedDevice) }
                else { device = observedDevice }
            } else { #expect(request.httpBody == nil) }
            let data = Data(step.body.utf8)
            #expect(data.count <= limit)
            return (step.status, data, step.headers)
        }
    }
    #endif
}
