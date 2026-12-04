import CryptoKit
import Darwin
import Foundation
import SQLite3

/// One connection, owned by OperationJournal's serial invocation and OS writer lock.
/// SQLite transactions cover metadata only; filesystem intents remain explicit.
internal final class SQLiteJournalStore {
    static let name = "operations-v2.sqlite"
    static let maximumRowBytes = 65_536
    static let maximumStoreBytes: Int64 = 1_073_741_824
    var db: OpaquePointer?
    let anchor: DirectoryAnchor
    let identity: EntrySnapshot
    var fileIdentity: EntrySnapshot { identity }
    var localUndoCatalog: LocalUndoCatalogIdentity {
        .init(owner: owner, directory: anchor.identity.listedIdentity, database: identity.listedIdentity)
    }
    let owner: UUID
    let hooks: JournalStorageHooks
    final class EditCache {
        let session: JournalEditSession
        var rows: [[Data]]
        var rowBytes: Int
        var revision: Int
        init(session: JournalEditSession, rows: [[Data]]) {
            self.session = session; self.rows = rows; revision = session.revision
            rowBytes = rows.reduce(0) { $0 + $1.reduce(0) { $0 + $1.count } }
        }
    }
    var editCache: EditCache?
    var cachedRows: [UUID: [[Data]]] = [:]
    var cachedRecords: [UUID: JournalRecord] = [:]
    var epochGraphCache10:[RevisionDigest:EpochGraph10] = [:]
    var epochCacheDataVersion10:Int64?
    var observingTextRecordStart = false
    var catalogVersion = 3
    var validatedDataVersion: Int64?
    var selectionCached: SelectionGroupRecord?
    var selectionCachedHead: Data?

    /// OS writer lock plus SQLite data_version binds this invocation cache.
    /// External commits invalidate it; every cold connection validates all rows.
    func validateWriteCatalog(cancellation: OperationCancellation) throws {
        try validateFiles()
        let before = try integer("PRAGMA data_version")
        if validatedDataVersion == before { return }
        if catalogVersion == 10 { try validateEpochEnvelope10() }
        else { try validateCatalog(cancellation: cancellation) }
        guard try integer("PRAGMA data_version") == before else { throw FileOperationFailure.sourceChanged }
        validatedDataVersion = before; selectionCached = nil; selectionCachedHead = nil
    }

    internal var inspectedCatalogVersion: Int { catalogVersion }
    var isReadOnlyInspection = false
    var inspectionBudget: OperationHistoryReadBudget?
    final class GroupedEditCache {
        let session: GroupedCopyEditSession
        var groups: [Data]
        var members: [Data]
        var bytes: Int
        var revision: Int
        init(session: GroupedCopyEditSession, groups: [Data], members: [Data]) {
            self.session = session; self.groups = groups; self.members = members
            bytes = (groups + members).reduce(0) { $0 + $1.count }; revision = session.revision
        }
    }
    var groupedEditCache: GroupedEditCache?
    let encoder: JSONEncoder = {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; return encoder
    }()
    static let schema: [String] = [
        "CREATE TABLE metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
        "CREATE TABLE jobs (id TEXT PRIMARY KEY, revision INTEGER NOT NULL, created_at REAL NOT NULL, state TEXT NOT NULL, head BLOB NOT NULL, checksum TEXT NOT NULL, bytes INTEGER NOT NULL)",
        "CREATE INDEX jobs_order ON jobs(created_at DESC, id DESC)",
        "CREATE TABLE steps (job TEXT NOT NULL REFERENCES jobs(id), ordinal INTEGER NOT NULL, payload BLOB NOT NULL, checksum TEXT NOT NULL, PRIMARY KEY(job, ordinal))",
        "CREATE TABLE areas (job TEXT NOT NULL REFERENCES jobs(id), ordinal INTEGER NOT NULL, payload BLOB NOT NULL, checksum TEXT NOT NULL, PRIMARY KEY(job, ordinal))",
        "CREATE TABLE locations (job TEXT NOT NULL REFERENCES jobs(id), ordinal INTEGER NOT NULL, payload BLOB NOT NULL, checksum TEXT NOT NULL, PRIMARY KEY(job, ordinal))",
        "CREATE TABLE trash_intents (job TEXT NOT NULL REFERENCES jobs(id), ordinal INTEGER NOT NULL, payload BLOB NOT NULL, checksum TEXT NOT NULL, PRIMARY KEY(job, ordinal))",
        "CREATE TABLE events (job TEXT NOT NULL REFERENCES jobs(id), revision INTEGER NOT NULL, state TEXT NOT NULL, PRIMARY KEY(job, revision))",
        "CREATE TABLE legacy_imports (job TEXT PRIMARY KEY REFERENCES jobs(id), revision INTEGER NOT NULL, digest TEXT NOT NULL, last_name TEXT NOT NULL)"
    ]
    static let tables = ["steps", "areas", "locations", "trash_intents"]
    static let groupedSchema: [String] = [
        "CREATE TABLE job_protocols (job TEXT PRIMARY KEY REFERENCES jobs(id), kind TEXT NOT NULL, version INTEGER NOT NULL)",
        "CREATE TABLE grouped_groups (job TEXT NOT NULL REFERENCES jobs(id), ordinal INTEGER NOT NULL, phase TEXT NOT NULL, payload BLOB NOT NULL, checksum TEXT NOT NULL, PRIMARY KEY(job, ordinal))",
        "CREATE TABLE grouped_members (job TEXT NOT NULL REFERENCES jobs(id), ordinal INTEGER NOT NULL, group_ordinal INTEGER, phase TEXT NOT NULL, payload BLOB NOT NULL, checksum TEXT NOT NULL, PRIMARY KEY(job, ordinal))",
        "CREATE TABLE grouped_revision_heads (job TEXT NOT NULL REFERENCES jobs(id), revision INTEGER NOT NULL, head_checksum TEXT NOT NULL, PRIMARY KEY(job, revision))"
    ]

    struct Head: Codable {
        let version: Int
        let revision: Int
        let owner: UUID
        let id: UUID
        let operation: String
        let createdAt: Date
        let state: String
        let failureStage: String?
        let counts: [Int]
        let allTrashKnown: Bool
        let nameRename: JournalNameRename?
        let downloadAdoption: JournalDownloadAdoption?
        let persistentVolumes: PersistentVolumeBindings?
        let ownedTrash: JournalOwnedTrashHead?
        let producedTreeV16: PublicProducedTreePurposeV16?
        let selectedTrashRestore: Int?
        init(_ record: JournalRecord, allTrashKnown known: Bool? = nil) {
            version = record.version; revision = record.revision; owner = record.owner; id = record.id; operation = record.operation
            createdAt = record.createdAt; state = record.state; failureStage = record.failureStage
            nameRename = record.nameRename
            downloadAdoption = record.downloadAdoption
            persistentVolumes = record.persistentVolumes
            ownedTrash = record.ownedTrash
            producedTreeV16 = record.producedTreeV16
            selectedTrashRestore = record.selectedTrashRestore
            counts = [record.steps.count, record.areas.count, record.locations.count, record.trashIntents.count]
            if let known { allTrashKnown = known }
            else {
                let knownSources = Set(record.steps.filter { $0.after != nil }.map(\.source))
                allTrashKnown = record.trashIntents.allSatisfy { knownSources.contains($0.source) }
            }
        }
    }

    init(anchor: DirectoryAnchor, owner: UUID, hooks: JournalStorageHooks, cancellation: OperationCancellation,
         expectedIdentity: EntrySnapshot? = nil, requiresGroupedCatalog: Bool = false, requiresSelectionCatalog: Bool = false,
         groupedCatalogOnCreation: Bool = false) throws {
        self.anchor = anchor; self.owner = owner; self.hooks = hooks
        try anchor.validate()
        if requiresGroupedCatalog || requiresSelectionCatalog {
            guard let expectedIdentity else { throw FileOperationFailure.invalidRequest }
            let inspection = try SQLiteJournalStore(readOnly: anchor, owner: owner,
                budget: OperationHistoryReadBudget(cancellation: cancellation))
            guard (requiresSelectionCatalog ? [7, 9, 10] : [4, 7, 9, 10]).contains(inspection.inspectedCatalogVersion),
                  inspection.fileIdentity.sameObject(as: expectedIdentity) else { throw FileOperationFailure.recoveryUncertain }
            // A bounded history page and terminal-state count validate heads,
            // not every older payload. Validate all rows on this fresh session
            // before a writable connection can make any catalog change.
            try inspection.validateCatalog(cancellation: cancellation)
            try inspection.validateFiles(); try anchor.validate()
        }
        var attributes = statfs()
        guard fstatfs(anchor.fd, &attributes) == 0 else { throw posixFailure() }
        guard attributes.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw FileOperationFailure.unsupported
        }
        // The private creation token makes an interrupted empty-database initialization
        // distinguishable from an unrelated existing file. No pre-existing file is adopted.
        let token = ".mac-explorer-sqlite-v2"
        let existing = try Self.optionalSnapshot(Self.name, anchor: anchor)
        let tokenExists = try Self.optionalSnapshot(token, anchor: anchor) != nil
        if let expectedIdentity {
            guard let existing, existing.sameObject(as: expectedIdentity), tokenExists,
                  try Self.optionalSnapshot(".mac-explorer-sqlite-ready-v2", anchor: anchor) != nil else { throw FileOperationFailure.recoveryUncertain }
        }
        if !tokenExists {
            guard existing == nil else { throw FileOperationFailure.recoveryUncertain }
            try OperationJournal.writeExclusive(Data(owner.uuidString.utf8), name: token, anchor: anchor)
        }
        guard try OperationJournal.read(name: token, anchor: anchor) == Data(owner.uuidString.utf8) else {
            throw FileOperationFailure.recoveryUncertain
        }
        if existing == nil {
            guard try Self.optionalSnapshot(".mac-explorer-sqlite-ready-v2", anchor: anchor) == nil else { throw FileOperationFailure.recoveryUncertain }
            let fd = openat(anchor.fd, Self.name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw posixFailure() }
            close(fd); try syncDirectory(anchor)
        }
        identity = try Self.checkedFile(Self.name, anchor: anchor)
        if let expectedIdentity, !identity.sameObject(as: expectedIdentity) { throw FileOperationFailure.recoveryUncertain }
        try Self.checkSidecars(anchor)
        let path = anchor.url.appendingPathComponent(Self.name).path
        let result = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK else { if let db { sqlite3_close(db) }; db = nil; throw Self.failure(result) }
        do {
            try validateFiles()
            sqlite3_limit(db, SQLITE_LIMIT_LENGTH, Int32(Self.maximumRowBytes))
            sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, 100_000)
            try exec("PRAGMA trusted_schema=OFF")
            try exec("PRAGMA foreign_keys=ON")
            try exec("PRAGMA synchronous=EXTRA")
            try exec("PRAGMA fullfsync=ON")
            guard try integer("PRAGMA synchronous") == 3, try integer("PRAGMA fullfsync") == 1 else {
                throw FileOperationFailure.unsupported
            }
            try exec("PRAGMA temp_store=MEMORY")
            try exec("PRAGMA cache_size=-2048")
            let present = try texts("SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name LIMIT 65")
            if present.isEmpty {
                guard try Self.optionalSnapshot(".mac-explorer-sqlite-ready-v2", anchor: anchor) == nil else {
                    throw FileOperationFailure.recoveryUncertain
                }
                // Initialization after an interrupted or prior creation retains the original default.
                let version = groupedCatalogOnCreation && existing == nil && !tokenExists ? 4 : 3
                try exec("PRAGMA auto_vacuum=INCREMENTAL")
                try transaction {
                    for sql in Self.schema { try exec(sql) }
                    if version == 4 {
                        for sql in Self.groupedSchema { try exec(sql) }
                    }
                    try run("INSERT INTO metadata VALUES ('owner', ?)", [.text(owner.uuidString)])
                    try run("INSERT INTO metadata VALUES ('version', ?)", [.text(String(version))])
                    try exec("PRAGMA user_version=\(version)")
                }
                catalogVersion = version
            } else {
                guard try texts("SELECT value FROM metadata WHERE key='owner'") == [owner.uuidString] else { throw FileOperationFailure.recoveryUncertain }
                let metadataVersion = try texts("SELECT value FROM metadata WHERE key='version'")
                let version = try integer("PRAGMA user_version")
                guard (metadataVersion == ["2"] && version == 2) || (metadataVersion == ["3"] && version == 3) ||
                      (metadataVersion == ["4"] && version == 4) || (metadataVersion == ["7"] && version == 7) || (metadataVersion == ["9"] && version == 9) || (metadataVersion == ["10"] && version == 10) else {
                    throw FileOperationFailure.recoveryUncertain
                }
                let expected = Self.catalogBaseSchema10(version) + ([4, 7, 9, 10].contains(version) ? Self.groupedSchema : []) + ([7, 9, 10].contains(version) ? Self.selectionSchema : []) + ([9,10].contains(version) ? Self.textSchemaV2 : []) + (version == 10 ? Self.epochSchema10 : [])
                guard Set(present) == Set(expected), present.count == expected.count else { throw FileOperationFailure.recoveryUncertain }
                catalogVersion = Int(version)
                if version == 2 {
                    // Keep the same catalog path and creation tokens. Older builds
                    // reject these versions instead of ignoring a parallel new store.
                    guard try texts("PRAGMA quick_check") == ["ok"] else { throw FileOperationFailure.recoveryUncertain }
                    try transaction {
                        try validateLegacyCatalogForUpgrade(cancellation: cancellation)
                        try run("UPDATE metadata SET value='3' WHERE key='version'")
                        try exec("PRAGMA user_version=3")
                        try hooks.beforeCatalogUpgradeCommit?()
                    }
                    try hooks.afterCatalogUpgradeCommit?()
                    catalogVersion = 3
                }
            }
            if catalogVersion != 10 { guard try texts("PRAGMA quick_check") == ["ok"] else {throw FileOperationFailure.recoveryUncertain} }
            guard try texts("PRAGMA journal_mode=DELETE") == ["delete"] else { throw FileOperationFailure.unsupported }
            let pageSize = try integer("PRAGMA page_size")
            let maximumPages = Self.maximumStoreBytes / pageSize
            let pageLimit = hooks.maximumPageCount ?? maximumPages
            guard pageLimit > 0, pageLimit <= maximumPages else { throw FileOperationFailure.invalidRequest }
            try exec("PRAGMA max_page_count=\(pageLimit)")
            if hooks.maximumPageCount != nil {
                guard try integer("PRAGMA max_page_count") == pageLimit else { throw FileOperationFailure.invalidRequest }
            }
            if try Self.optionalSnapshot(".mac-explorer-sqlite-ready-v2", anchor: anchor) == nil {
                try OperationJournal.writeExclusive(Data(owner.uuidString.utf8), name: ".mac-explorer-sqlite-ready-v2", anchor: anchor)
            }
            guard try OperationJournal.read(name: ".mac-explorer-sqlite-ready-v2", anchor: anchor) == Data(owner.uuidString.utf8) else {
                throw FileOperationFailure.recoveryUncertain
            }
            try validateFiles()
        } catch { sqlite3_close(db); db = nil; throw error }
    }

    /// Separate construction path: no creation tokens, migration, recovery,
    /// journal-mode assignment or durability settings are written here.
    init(readOnly anchor: DirectoryAnchor, owner: UUID, budget: OperationHistoryReadBudget,metrics:JournalMetrics? = nil) throws {
        self.anchor = anchor; self.owner = owner;var observations = JournalStorageHooks();observations.metrics=metrics;hooks=observations
        identity = try Self.checkedFile(Self.name, anchor: anchor)
        isReadOnlyInspection = true; inspectionBudget = budget
        try budget.check(); try anchor.validate(); try Self.checkSidecars(anchor)
        var volume = statfs()
        guard fstatfs(anchor.fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw FileOperationFailure.unsupported
        }
        let fd = openat(anchor.fd, Self.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw posixFailure() }; defer { close(fd) }
        var header = [UInt8](repeating: 0, count: 100)
        let count = pread(fd, &header, header.count, 0)
        // Reject WAL mode before SQLite can consider creating WAL/SHM files.
        guard count == 100, Array(header.prefix(16)) == Array("SQLite format 3\0".utf8),
              header[18] == 1, header[19] == 1,
              try EntrySnapshot(fd: fd) == identity,
              try Self.checkedFile(Self.name, anchor: anchor) == identity else {
            throw FileOperationFailure.recoveryUncertain
        }
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_PRIVATECACHE
        let status = sqlite3_open_v2(anchor.url.appendingPathComponent(Self.name).path, &db, flags, nil)
        guard status == SQLITE_OK, sqlite3_db_readonly(db, "main") == 1 else {
            if let db { sqlite3_close(db) }; db = nil; throw Self.failure(status)
        }
        do {
            sqlite3_progress_handler(db, 1_000, { context in
                guard let context else { return 1 }
                return Unmanaged<OperationHistoryReadBudget>.fromOpaque(context).takeUnretainedValue().advance() ? 0 : 1
            }, Unmanaged.passUnretained(budget).toOpaque())
            sqlite3_limit(db, SQLITE_LIMIT_LENGTH, Int32(Self.maximumRowBytes))
            sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, 100_000)
            try exec("PRAGMA trusted_schema=OFF")
            try exec("PRAGMA query_only=ON")
            try exec("PRAGMA temp_store=MEMORY")
            try exec("PRAGMA cache_size=-2048")
            guard try integer("PRAGMA query_only") == 1,
                  try texts("PRAGMA journal_mode") == ["delete"],
                  try texts("SELECT value FROM metadata WHERE key='owner'") == [owner.uuidString] else {
                throw FileOperationFailure.recoveryUncertain
            }
            let version = try integer("PRAGMA user_version")
            guard [2, 3, 4, 7, 9, 10].contains(version),
                  try texts("SELECT value FROM metadata WHERE key='version'") == [String(version)] else {
                throw FileOperationFailure.recoveryUncertain
            }
            let present = try texts("SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name LIMIT 65")
            let expected = Self.catalogBaseSchema10(version) + ([4, 7, 9, 10].contains(version) ? Self.groupedSchema : []) + ([7, 9, 10].contains(version) ? Self.selectionSchema : []) + ([9,10].contains(version) ? Self.textSchemaV2 : []) + (version == 10 ? Self.epochSchema10 : [])
            guard present.count == expected.count, Set(present) == Set(expected),
                  try integer("SELECT count(*) FROM jobs") <= 10_000 else { throw FileOperationFailure.recoveryUncertain }
            catalogVersion = Int(version)
            try validateFiles(); if [7, 9].contains(catalogVersion) { try validateCatalog(cancellation: OperationCancellation()) }; if catalogVersion == 10 { try validateEpochEnvelope10() }; try budget.check()
        } catch { sqlite3_close(db); db = nil; throw error }
    }

    deinit { groupedEditCache?.session.invalidate(); if let db { sqlite3_close(db) } }

    /// Validate authoritative legacy payloads before the first upgrade write.
    /// Keyset pages bound the ID list; the existing loader bounds one record and
    /// checks checksums, counts, byte accounting, latest events and semantics.
    /// No history payload or cache is rewritten or retained across iterations.
    func validateLegacyCatalogForUpgrade(cancellation: OperationCancellation) throws {
        try cancellation.check()
        let foreignKeys = try prepare("PRAGMA foreign_key_check", [])
        defer { sqlite3_finalize(foreignKeys) }
        // Same 10,000-job ceiling already enforced by save/saveSnapshot.
        guard sqlite3_step(foreignKeys) == SQLITE_DONE,
              try integer("SELECT count(*) FROM jobs") <= 10_000 else { throw FileOperationFailure.recoveryUncertain }
        var previous: String?
        while true {
            let ids = try previous.map { try texts("SELECT id FROM jobs WHERE id > ? ORDER BY id LIMIT 64", [.text($0)]) }
                ?? texts("SELECT id FROM jobs ORDER BY id LIMIT 64")
            guard !ids.isEmpty else { break }
            for id in ids {
                try cancellation.check()
                let record = try loadedRecord(id).record
                guard record.version == 1, record.nameRename == nil else { throw FileOperationFailure.recoveryUncertain }
            }
            previous = ids.last
        }
        try cancellation.check()
    }

    func validateFiles() throws {
        try inspectionBudget?.check()
        try anchor.validate()
        let current = try Self.checkedFile(Self.name, anchor: anchor)
        guard isReadOnlyInspection ? current == identity : current.sameObject(as: identity) else { throw FileOperationFailure.recoveryUncertain }
        try Self.checkSidecars(anchor)
    }

    static func optionalSnapshot(_ name: String, anchor: DirectoryAnchor) throws -> EntrySnapshot? {
        do { return try EntrySnapshot(parent: anchor.fd, name: name) }
        catch FileOperationFailure.notFound { return nil }
    }
    static func checkedFile(_ name: String, anchor: DirectoryAnchor) throws -> EntrySnapshot {
        let fd = openat(anchor.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ELOOP ? FileOperationFailure.recoveryUncertain : posixFailure() }
        defer { close(fd) }
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw posixFailure() }
        guard value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1,
              value.st_uid == geteuid(), value.st_mode & 0o077 == 0,
              value.st_size >= 0, value.st_size <= maximumStoreBytes else { throw FileOperationFailure.recoveryUncertain }
        let result = try EntrySnapshot(fd: fd)
        guard try EntrySnapshot(parent: anchor.fd, name: name).sameObject(as: result) else { throw FileOperationFailure.recoveryUncertain }
        return result
    }
    static func checkSidecars(_ anchor: DirectoryAnchor) throws {
        for suffix in ["-journal", "-wal", "-shm"] {
            guard try optionalSnapshot(name + suffix, anchor: anchor) != nil else { continue }
            _ = try checkedFile(name + suffix, anchor: anchor)
            // This store has always used rollback journals. WAL/SHM are foreign here.
            guard suffix == "-journal" else { throw FileOperationFailure.recoveryUncertain }
            let fd = openat(anchor.fd, name + suffix, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw errno == ELOOP ? FileOperationFailure.recoveryUncertain : posixFailure() }
            defer { close(fd) }
            var header = [UInt8](repeating: 0, count: 8)
            let size = read(fd, &header, header.count)
            guard size >= 0 else { throw posixFailure() }
            // SQLite's inactive/incomplete journal starts with zero bytes; a hot
            // journal has its documented magic. Never let SQLite adopt arbitrary data.
            guard size == 0 || (size == 8 && (header.allSatisfy { $0 == 0 } || header == [0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7])) else {
                throw FileOperationFailure.recoveryUncertain
            }
        }
    }

    func beginEdit(operation: String, nameRename: JournalNameRename? = nil, reservedID: UUID? = nil) throws -> JournalEditSession {
        try beginEdit(operation: operation, nameRename: nameRename, reservedID: reservedID,
                      version: nameRename == nil ? 3 : 4)
    }

    func beginArchiveUpdateEdit(protocolKind: OperationCatalogProtocol) throws -> JournalEditSession {
        guard let title = ArchiveUpdateProfile.title(version: protocolKind.version) else {
            throw FileOperationFailure.recoveryUncertain
        }
        return try beginEdit(operation: title, nameRename: nil, reservedID: nil,
                             version: protocolKind.version)
    }

    func beginDownloadAdoptionEdit() throws -> JournalEditSession {
        try beginEdit(operation: "Download", nameRename: nil, reservedID: nil, version: 7)
    }

    func beginReceivedPublicDownloadEdit() throws -> JournalEditSession {
        try beginEdit(operation: "Download", nameRename: nil, reservedID: nil, version: 14)
    }

    func beginPublicZIPExtractionEdit() throws -> JournalEditSession {
        try beginEdit(operation: "Extract ZIP", nameRename: nil, reservedID: nil, version: 15)
    }

    func beginPublicTARExtractionEdit() throws -> JournalEditSession {
        try beginEdit(operation: "Extract TAR", nameRename: nil, reservedID: nil, version: 17)
    }

    func beginProducedTreeV16Edit(purpose: PublicProducedTreePurposeV16) throws -> JournalEditSession {
        try beginEdit(operation: purpose.historyTitle, nameRename: nil, reservedID: nil,
                      version: 16, producedTreeV16: purpose)
    }

    func beginAdditiveRootTrashEdit() throws -> JournalEditSession {
        try beginEdit(operation: "Move to Trash", nameRename: nil, reservedID: nil, version: 9)
    }

    func beginNativeTrashEdit() throws -> JournalEditSession {
        try beginEdit(operation: "Move to Trash", nameRename: nil, reservedID: nil, version: 11)
    }

    func beginNativeDirectoryTrashEdit() throws -> JournalEditSession {
        try beginEdit(operation: "Move to Trash", nameRename: nil, reservedID: nil, version: 12)
    }

    func beginEdit(operation: String, nameRename: JournalNameRename?, reservedID: UUID?,
                           version: Int, producedTreeV16: PublicProducedTreePurposeV16? = nil) throws -> JournalEditSession {
        try validateFiles()
        groupedEditCache?.session.invalidate(); groupedEditCache = nil
        let id = reservedID ?? UUID()
        if reservedID != nil, try catalogRecord(id) != nil { throw FileOperationFailure.recoveryUncertain }
        var record = JournalRecord(version: version, owner: owner, id: id, operation: operation)
        record.nameRename = nameRename
        record.producedTreeV16 = producedTreeV16
        record.persistentVolumes = PersistentVolumeBindings()
        let session = JournalEditSession(record, new: true)
        editCache = EditCache(session: session, rows: [[], [], [], []])
        cachedRows = [:]; cachedRecords = [:]
        return session
    }

    func openEdit(_ id: UUID) throws -> JournalEditSession? {
        try validateFiles()
        guard !(try integers("SELECT revision FROM jobs WHERE id=?", [.text(id.uuidString)])).isEmpty else { return nil }
        let loaded = try loadedRecord(id.uuidString)
        groupedEditCache?.session.invalidate(); groupedEditCache = nil
        let session = JournalEditSession(loaded.record, new: false)
        editCache = EditCache(session: session, rows: loaded.rows)
        cachedRows = [:]; cachedRecords = [:]
        return session
    }

    func save(_ session: JournalEditSession) throws {
        let measurementStart = hooks.metrics?.start()
        defer { if let measurementStart { hooks.metrics?.finish(.save, since: measurementStart) } }
        guard let cache = editCache, cache.session === session, cache.revision == session.revision else {
            throw FileOperationFailure.recoveryUncertain
        }
        let record = session.snapshot
        try measureJournal(hooks.metrics, .validation) {
            try validateFiles(); try OperationJournal.validateHeader(record)
            if ArchiveUpdateProfile.isUpdate(record.version) { try OperationJournal.validateArchiveUpdate(record) }
            if record.version == 7 { try OperationJournal.validateDownloadAdoption(record) }
            if record.version == 14 { try OperationJournal.validateReceivedPublicDownload(record) }
            if record.version == 15 { try OperationJournal.validatePublicZIPExtraction(record) }
            if record.version == 16 { try OperationJournal.validateProducedTreeV16(record) }
            if record.version == 17 { try OperationJournal.validatePublicTARExtraction(record) }
            try OperationJournal.validateTrashRootAddition(record)
            try OwnedTrashPolicy.validateRestoreState(record)
            if [8, 10].contains(record.version) { try OwnedTrashPolicy.validate(record) }
        }
        let id = record.id.uuidString
        let revisions = try integers("SELECT revision FROM jobs WHERE id=?", [.text(id)])
        guard revisions.isEmpty ? record.revision == 0 : revisions == [Int64(record.revision - 1)] else {
            throw FileOperationFailure.recoveryUncertain
        }
        if revisions.isEmpty { guard try integer("SELECT count(*) FROM jobs") < 10_000 else { throw FileOperationFailure.unsupported } }
        let counts = [record.steps.count, record.areas.count, record.locations.count, record.trashIntents.count]
        guard zip(counts, cache.rows).allSatisfy({ $0.0 >= $0.1.count }) else { throw FileOperationFailure.recoveryUncertain }
        var updates: [(table: Int, ordinal: Int, data: Data)] = []
        var rowBytes = cache.rowBytes
        try measureJournal(hooks.metrics, .compareEncode) {
            for table in Self.tables.indices {
                for ordinal in session.changed[table].sorted() {
                    guard ordinal >= 0, ordinal < counts[table] else { throw FileOperationFailure.recoveryUncertain }
                    hooks.metrics?.add(.comparedRows, 1)
                    try measureJournal(hooks.metrics, .validation) {
                        hooks.metrics?.add(.validatedRows, 1)
                        switch table {
                        case 0: try OperationJournal.validateStep(record.steps[ordinal])
                        case 1: try OperationJournal.validateArea(record.areas[ordinal], stepCount: record.steps.count)
                        case 2: try OperationJournal.validateLocation(record.locations[ordinal])
                        default: try OperationJournal.validateTrashIntent(record.trashIntents[ordinal])
                        }
                    }
                    let data: Data
                    switch table {
                    case 0: data = try encode(record.steps[ordinal])
                    case 1: data = try encode(record.areas[ordinal])
                    case 2: data = try encode(record.locations[ordinal])
                    default: data = try encode(record.trashIntents[ordinal])
                    }
                    let old = ordinal < cache.rows[table].count ? cache.rows[table][ordinal] : nil
                    if data != old {
                        let (next, overflow) = rowBytes.addingReportingOverflow(data.count - (old?.count ?? 0))
                        guard !overflow else { throw FileOperationFailure.unsupported }
                        rowBytes = next; updates.append((table, ordinal, data))
                    }
                }
            }
        }
        let head = try encode(Head(record, allTrashKnown: session.allTrashKnown))
        let (size, overflow) = rowBytes.addingReportingOverflow(head.count)
        guard !overflow, size <= OperationJournal.maximumRecordBytes else { throw FileOperationFailure.unsupported }
        var committed = false
        do {
            try transaction {
                let rowMeasurementStart = hooks.metrics?.start()
                defer { if let rowMeasurementStart { hooks.metrics?.finish(.rowScanSQL, since: rowMeasurementStart) } }
                hooks.metrics?.add(.rowScanCandidates, updates.count)
                try run("INSERT INTO jobs (id,revision,created_at,state,head,checksum,bytes) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision,created_at=excluded.created_at,state=excluded.state,head=excluded.head,checksum=excluded.checksum,bytes=excluded.bytes",
                        [.text(id), .int(Int64(record.revision)), .double(record.createdAt.timeIntervalSinceReferenceDate), .text(record.state), .blob(head), .text(Self.digest(head)), .int(Int64(size))])
                for update in updates {
                    hooks.metrics?.add(.writtenRows, 1)
                    try run("INSERT INTO \(Self.tables[update.table]) VALUES (?, ?, ?, ?) ON CONFLICT(job,ordinal) DO UPDATE SET payload=excluded.payload,checksum=excluded.checksum",
                            [.text(id), .int(Int64(update.ordinal)), .blob(update.data), .text(Self.digest(update.data))])
                }
                try writeLegacyProtocol(record, promotingOwnedTrash: session.ownedTrashPromotionPending)
                try run("INSERT INTO events VALUES (?, ?, ?)", [.text(id), .int(Int64(record.revision)), .text(record.state)])
                try hooks.beforeSaveCommit?()
            }
            committed = true
            try hooks.afterSaveCommit?()
            try validateFiles()
        } catch {
            // A returned COMMIT followed by a failed file guard is not a rollback.
            // Retry only if the checked durable revision still equals our old base.
            if committed || sqlite3_get_autocommit(db) == 0 || (try? integers("SELECT revision FROM jobs WHERE id=?", [.text(id)])) != revisions {
                editCache = nil
            }
            throw error
        }
        for update in updates {
            if update.ordinal == cache.rows[update.table].count { cache.rows[update.table].append(update.data) }
            else { cache.rows[update.table][update.ordinal] = update.data }
        }
        cache.rowBytes = rowBytes
        session.didCommit(); cache.revision = session.revision
    }

    func saveSnapshot(_ record: JournalRecord, imported: Bool = false, migration: (String, String)? = nil) throws {
        editCache = nil
        groupedEditCache?.session.invalidate(); groupedEditCache = nil
        let measurementStart = hooks.metrics?.start()
        defer { if let measurementStart { hooks.metrics?.finish(.save, since: measurementStart) } }
        try measureJournal(hooks.metrics, .validation) {
            try validateFiles()
            try OperationJournal.validateHeader(record)
            if ArchiveUpdateProfile.isUpdate(record.version) { try OperationJournal.validateArchiveUpdate(record) }
            if record.version == 7 { try OperationJournal.validateDownloadAdoption(record) }
            if record.version == 14 { try OperationJournal.validateReceivedPublicDownload(record) }
            if record.version == 15 { try OperationJournal.validatePublicZIPExtraction(record) }
            if record.version == 16 { try OperationJournal.validateProducedTreeV16(record) }
            if record.version == 17 { try OperationJournal.validatePublicTARExtraction(record) }
            try OperationJournal.validateTrashRootAddition(record)
            try OwnedTrashPolicy.validateRestoreState(record)
            if [8, 10].contains(record.version) { try OwnedTrashPolicy.validate(record) }
        }
        let id = record.id.uuidString
        let revisions = try integers("SELECT revision FROM jobs WHERE id=?", [.text(id)])
        guard revisions.isEmpty ? (record.revision == 0 || imported) : revisions == [Int64(record.revision - 1)] else {
            throw FileOperationFailure.recoveryUncertain
        }
        if revisions.isEmpty { guard try integer("SELECT count(*) FROM jobs") < 10_000 else { throw FileOperationFailure.unsupported } }
        let previous: [[Data]]
        let prior: JournalRecord?
        if let cached = cachedRows[record.id] { previous = cached; prior = cachedRecords[record.id] }
        else if !revisions.isEmpty {
            previous = try Self.tables.map { try payloads(table: $0, id: id, limit: 16_384) }
            prior = try self.record(id)
        } else { previous = [[], [], [], []]; prior = nil }
        func updating<T: Encodable>(_ values: [T], _ old: [T], _ encoded: [Data],
                                    unchanged: (T, T) -> Bool, validate: (T) throws -> Void) throws -> [Data] {
            guard values.count >= old.count, old.count == encoded.count else { throw FileOperationFailure.recoveryUncertain }
            var updated = encoded
            hooks.metrics?.add(.comparedRows, values.count)
            for index in values.indices {
                if index < old.count, unchanged(values[index], old[index]) { continue }
                try measureJournal(hooks.metrics, .validation) {
                    hooks.metrics?.add(.validatedRows, 1)
                    try validate(values[index])
                }
                let data = try encode(values[index])
                if index >= old.count { updated.append(data) } else { updated[index] = data }
            }
            return updated
        }
        // Every cached row came from a successful save or a fully checked disk read.
        // Counts cannot shrink, so an unchanged staging proof's step bound stays valid.
        let rows = try measureJournal(hooks.metrics, .compareEncode) {
            try [updating(record.steps, prior?.steps ?? [], previous[0], unchanged: {
                    $0 == $1 && OperationJournal.sameURLRepresentation($0.source, $1.source) &&
                    OperationJournal.sameURLRepresentation($0.destination, $1.destination)
                 }, validate: OperationJournal.validateStep),
                 updating(record.areas, prior?.areas ?? [], previous[1], unchanged: {
                    $0 == $1 && OperationJournal.sameURLRepresentation($0.url, $1.url)
                 }, validate: { try OperationJournal.validateArea($0, stepCount: record.steps.count) }),
                 updating(record.locations, prior?.locations ?? [], previous[2],
                          unchanged: OperationJournal.sameURLRepresentation, validate: OperationJournal.validateLocation),
                 updating(record.trashIntents, prior?.trashIntents ?? [], previous[3], unchanged: {
                    $0 == $1 && OperationJournal.sameURLRepresentation($0.source, $1.source)
                 }, validate: OperationJournal.validateTrashIntent)]
        }
        let head = try encode(Head(record))
        let size = measureJournal(hooks.metrics, .sizeScan) {
            rows.reduce(head.count) { $0 + $1.reduce(0) { $0 + $1.count } }
        }
        guard size <= OperationJournal.maximumRecordBytes else { throw FileOperationFailure.unsupported }
        // Only appended or changed outcome/Undo rows are encoded and written.
        try transaction {
            let rowMeasurementStart = hooks.metrics?.start()
            defer { if let rowMeasurementStart { hooks.metrics?.finish(.rowScanSQL, since: rowMeasurementStart) } }
            hooks.metrics?.add(.rowScanCandidates, rows.reduce(0) { $0 + $1.count })
            try run("INSERT INTO jobs (id,revision,created_at,state,head,checksum,bytes) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision,created_at=excluded.created_at,state=excluded.state,head=excluded.head,checksum=excluded.checksum,bytes=excluded.bytes",
                    [.text(id), .int(Int64(record.revision)), .double(record.createdAt.timeIntervalSinceReferenceDate), .text(record.state), .blob(head), .text(Self.digest(head)), .int(Int64(size))])
            for index in Self.tables.indices {
                for ordinal in rows[index].indices where ordinal >= previous[index].count || rows[index][ordinal] != previous[index][ordinal] {
                    let data = rows[index][ordinal]
                    hooks.metrics?.add(.writtenRows, 1)
                    try run("INSERT INTO \(Self.tables[index]) VALUES (?, ?, ?, ?) ON CONFLICT(job,ordinal) DO UPDATE SET payload=excluded.payload,checksum=excluded.checksum",
                            [.text(id), .int(Int64(ordinal)), .blob(data), .text(Self.digest(data))])
                }
            }
            try writeLegacyProtocol(record)
            try run("INSERT INTO events VALUES (?, ?, ?)", [.text(id), .int(Int64(record.revision)), .text(record.state)])
            if let migration {
                try run("INSERT INTO legacy_imports VALUES (?, ?, ?, ?)", [.text(id), .int(Int64(record.revision)), .text(migration.0), .text(migration.1)])
            }
            try hooks.beforeSaveCommit?()
        }
        // One active job cache: migration/history must never retain all job bodies.
        cachedRows = [record.id: rows]
        cachedRecords = [record.id: record]
        try validateFiles()
    }

    /// Compatibility full-record inspection is explicitly bounded to one page. Production
    /// history browsing uses summaries; mutation/recovery looks up exactly one record.
    func records(excluding: Set<UUID>) throws -> [JournalRecord] {
        let page = try summaries(after: nil, limit: 64, excluding: excluding)
        return try page.records.map { try record($0.id.uuidString) }
    }

    func recordIfPresent(_ id: UUID) throws -> JournalRecord? {
        try validateFiles()
        guard !(try integers("SELECT revision FROM jobs WHERE id=?", [.text(id.uuidString)])).isEmpty else { return nil }
        return try record(id.uuidString)
    }

    func unfinishedCount(cancellation: OperationCancellation = OperationCancellation()) throws -> Int {
        try validateFiles()
        try cancellation.check()
        if [4, 7, 9, 10].contains(catalogVersion) {
            var count = 0
            try eachJobID { id in
                try cancellation.check()
                if try catalogProtocol(id) == .textRevisionV3 {
                    if ![LocalTextRevisionState.committed, .undone, .notApplied].contains(try loadedTextRevisionV2(id).project().state) { count += 1 }
                } else if try catalogProtocol(id) == .selectionGroupV2 {
                    if try !loadSelectionGroup(id).project().isTerminal { count += 1 }
                } else if try catalogProtocol(id) == .groupedCopyV1 {
                    if try !readGroupedHead(id).head.state.isTerminal { count += 1 }
                } else {
                    let head = try readHead(id).head
                    if !["committed", "undone", "cleaned", "trashDeleted"].contains(head.state),
                       try unsubmittedOperation(head) == nil { count += 1 }
                }
            }
            return count
        }
        let unfinished = Int(try integer("SELECT count(*) FROM jobs WHERE state NOT IN ('committed','undone','cleaned','trashDeleted')"))
        guard unfinished > 0 else { return 0 }
        var unpublished = 0
        for id in try texts("""
            SELECT id FROM jobs WHERE state='preparing'
              AND (revision=0 OR json_extract(CAST(head AS TEXT),'$.failureStage')=?)
            """, [.text(JournalRecord.singlePrivateCopyStage)]) {
            try cancellation.check()
            guard let head = try? readHead(id).head, (try? unsubmittedOperation(head)) != nil else { continue }
            unpublished += 1
        }
        return unfinished - unpublished
    }

    enum UnsubmittedOperation { case transferBeforeStaging, checkedPrivateStage, preparedRename }

    func unsubmittedOperation(_ head: Head) throws -> UnsubmittedOperation? {
        guard head.state == "preparing" else { return nil }
        if head.version == 4, head.operation == "Rename", head.revision == 0, head.failureStage == nil,
           head.counts == [0, 0, 2, 0], let rename = head.nameRename, rename.phase == .prepared {
            let saved = try loadedRecord(head.id.uuidString).record
            guard OperationJournal.sameURLRepresentation(saved.locations[0], rename.source),
                  OperationJournal.sameURLRepresentation(saved.locations[1], rename.destination) else { return nil }
            return .preparedRename
        }
        guard head.version == 3, head.operation == "Copy" || head.operation == "Move" else { return nil }
        if head.revision == 0, head.failureStage == nil, head.counts.allSatisfy({ $0 == 0 }),
           head.persistentVolumes?.entries.isEmpty == true {
            _ = try loadedRecord(head.id.uuidString)
            return .transferBeforeStaging
        }
        // The single-file writer has saved a full private stage proof, and
        // it still has no forward intent. Any recorded rename stays in Review.
        guard head.operation == "Copy", head.failureStage == JournalRecord.singlePrivateCopyStage,
              head.counts == [0, 1, 1, 0] else { return nil }
        let saved = try loadedRecord(head.id.uuidString).record
        guard let area = saved.areas.first, let location = saved.locations.first,
              OperationJournal.sameURLRepresentation(location, area.url),
              recoveryAreaID(for: area.url.lastPathComponent) != nil,
              let proof = area.stagingProof, proof.version == 2, proof.stepCount == 0, proof.nodeCount == 1,
              proof.payload.identity.type == S_IFREG, proof.payload.identity.device == area.identity.device,
              let volume = saved.persistentVolumes?.binding(for: area.identity.device), volume.uuid == proof.volumeUUID
        else { return nil }
        guard OperationJournal.sameURLRepresentation(area.url.deletingLastPathComponent(), PrivateTransferStorage.url(for: anchor.url))
            || ExternalCopyStorage.registeredAreaLocation(area, owner: owner, volume: volume, journalDirectory: anchor.url)
        else { return nil }
        return .checkedPrivateStage
    }

    func currentAcknowledgements(_ acknowledgements: Set<OperationReviewAcknowledgement>, cancellation: OperationCancellation)
        throws -> Set<OperationReviewAcknowledgement> {
        var current: Set<OperationReviewAcknowledgement> = []
        // This also matches records outside the browsed page. It reads heads
        // only, and never opens a retained file or changes a journal state.
        for acknowledgement in acknowledgements where acknowledgement.catalogOwner == owner {
            try cancellation.check()
            guard let head = try? readHead(acknowledgement.recordID.uuidString).head,
                  reviewAcknowledgement(for: head) == acknowledgement else { continue }
            current.insert(acknowledgement)
        }
        return current
    }

    func dismissibleReminders(acknowledging saved: Set<OperationReviewAcknowledgement>,
                              current: Set<OperationReviewAcknowledgement>, cancellation: OperationCancellation)
        throws -> OperationRecoveryReminderBatch {
        let obsolete = saved.filter { $0.catalogOwner == owner && !current.contains($0) }
        // The dialog merges into live preferences and checks the global limit at delivery.
        let capacity = OperationReviewAcknowledgement.limit - current.count
        guard capacity >= 0 else { throw FileOperationFailure.invalidRequest }
        let ignored = current.map { Value.text($0.recordID.uuidString) }
        let excludeCurrent = ignored.isEmpty ? "" : " AND id NOT IN (\(ignored.map { _ in "?" }.joined(separator: ",")))"
        let states = Self.dismissibleStates.map { _ in "?" }.joined(separator: ",")
        let usesProtocols = [4, 7, 9, 10].contains(catalogVersion)
        let ordinary = usesProtocols ? " AND id NOT IN (SELECT job FROM job_protocols WHERE kind IN (?,?,?))" : ""
        let otherProtocols: [OperationCatalogProtocol] = [.groupedCopyV1, .selectionGroupV2, .textRevisionV3]
        let bindings = Self.dismissibleStates.map(Value.text) + (usesProtocols ? otherProtocols.map { .text($0.rawValue) } : [])
            + ignored + [.int(Int64(capacity + 1))]
        let ids = try texts("SELECT id FROM jobs WHERE state IN (\(states))\(ordinary)\(excludeCurrent) ORDER BY created_at DESC,id DESC LIMIT ?", bindings)
        guard ids.count <= capacity else {
            return .init(catalogOwner: owner, records: [], obsolete: obsolete, exceedsCapacity: true)
        }
        var records = Set<OperationReviewAcknowledgement>()
        for id in ids {
            try cancellation.check()
            guard let token = try reviewAcknowledgement(for: readHead(id).head) else { throw FileOperationFailure.recoveryUncertain }
            records.insert(token)
        }
        return .init(catalogOwner: owner, records: records, obsolete: obsolete, exceedsCapacity: false)
    }

    static let dismissibleStates = ["needsReview", "cleanupReview", "mutating", "undoing"]

    func reviewAcknowledgement(for head: Head) -> OperationReviewAcknowledgement? {
        // The passive inspector only returns these heads after acquiring the
        // catalog lease. An interrupted forward or inverse can have stopped
        // before it recorded a separate transition to review.
        guard Self.dismissibleStates.contains(head.state) else { return nil }
        return .init(recordID: head.id, catalogOwner: owner, revision: head.revision)
    }

    func summaries(after: UUID?, limit: Int, excluding: Set<UUID>, ownedTrashOnly: Bool = false, attentionOnly: Bool = false,
        recordID: UUID? = nil,
        allowDownloadAdoptionUndoHint: Bool = false,
        nativeArchiveUpdateVersions: Set<Int> = [],
        allowPublicDownloadUndoHint: Bool = false,
        allowPublicZIPExtractionUndoHint: Bool = false,
        allowPublicTARExtractionUndoHint: Bool = false,
        allowReceivedFolderUndoHint: Bool = false,
        allowZIPTreeUndoHint: Bool = false,
        allowTARTreeUndoHint: Bool = false) throws -> (records: [OperationRecoveryRecord], next: UUID?) {
        try validateFiles()
        guard (1...128).contains(limit) else { throw FileOperationFailure.invalidRequest }
        // Filter before pagination, so a run of unrelated jobs cannot hide the
        // newest Trash group. Selected rows still pass the decoded head checks.
        let scope: String
        let scopeBindings: [Value]
        if ownedTrashOnly {
            scope = " AND state IN ('committed','trashDeleteReview','trashDeleted','\(JournalRecord.trashRestoreReviewState)') AND json_extract(CAST(head AS TEXT),'$.operation')='Move to Trash'"
            scopeBindings = []
        } else if attentionOnly {
            // Scope before LIMIT so finished work or acknowledged revisions
            // cannot hide an older unresolved item. Every returned head is
            // still decoded and validated using the ordinary summary path.
            let settled = OperationRecoveryRecord.settledStates.map { _ in "?" }.joined(separator: ",")
            let skip = excluding.isEmpty ? "" : " AND id NOT IN (\(excluding.map { _ in "?" }.joined(separator: ",")))"
            scope = """
                 AND (state NOT IN (\(settled))
                      OR (json_extract(CAST(head AS TEXT),'$.operation')='Move to Trash'
                          AND json_extract(CAST(head AS TEXT),'$.counts[3]') > 0
                          AND json_extract(CAST(head AS TEXT),'$.allTrashKnown') = 0))\(skip)
                """
            scopeBindings = OperationRecoveryRecord.settledStates.map { .text($0) }
                + excluding.map { .text($0.uuidString) }
        } else {
            scope = ""; scopeBindings = []
        }
        let ids: [String]
        if let recordID {
            guard after == nil, !ownedTrashOnly, !attentionOnly else { throw FileOperationFailure.invalidRequest }
            ids = try texts("SELECT id FROM jobs WHERE id=?", [.text(recordID.uuidString)])
        } else if let after {
            let date: Double
            if try catalogProtocol(after.uuidString) == .textRevisionV3 { date = try textRecordV2(after).manifest.createdAt.timeIntervalSinceReferenceDate }
            else if try catalogProtocol(after.uuidString) == .selectionGroupV2 { date = try loadSelectionGroup(after.uuidString).manifest.createdAt.timeIntervalSinceReferenceDate }
            else if try catalogProtocol(after.uuidString) == .groupedCopyV1 { date = try readGroupedHead(after.uuidString).head.createdAt.timeIntervalSinceReferenceDate }
            else { date = try readHead(after.uuidString).head.createdAt.timeIntervalSinceReferenceDate }
            ids = try texts("SELECT id FROM jobs WHERE (created_at < ? OR (created_at = ? AND id < ?))\(scope) ORDER BY created_at DESC,id DESC LIMIT ?",
                            [.double(date), .double(date), .text(after.uuidString)] + scopeBindings + [.int(Int64(limit + 1))])
        } else {
            ids = try texts("SELECT id FROM jobs WHERE 1=1\(scope) ORDER BY created_at DESC,id DESC LIMIT ?",
                            scopeBindings + [.int(Int64(limit + 1))])
        }
        var result: [OperationRecoveryRecord] = []
        var scanned = 0
        var bytes = 0
        for id in ids.prefix(limit) {
            guard let uuid = UUID(uuidString: id) else { throw FileOperationFailure.recoveryUncertain }
            if excluding.contains(uuid) { scanned += 1; continue }
            if try catalogProtocol(id) == .textRevisionV3 {
                let record = try textRecordV2(uuid), projection = try record.project()
                let head = try? textHeadV2(slot: record.manifest.slot)
                result.append(OperationRecoveryRecord(id: record.id, operation: "Save Text", createdAt: record.manifest.createdAt,
                    state: projection.state.rawValue, locations: [record.manifest.target, record.manifest.area],
                    canUndo: try projection.canPrepareInverse && head?.job == record.id && textUndoDisposition10(record.id) == .available,
                    canRecover: false, kind: .textRevision))
                scanned += 1; continue
            }
            if try catalogProtocol(id) == .selectionGroupV2 {
                let record = try loadSelectionGroup(id), state = try record.project()
                result.append(OperationRecoveryRecord(id: record.manifest.id, operation: "New Folder with Selection",
                    createdAt: record.manifest.createdAt, state: state.pending == nil ? state.state.rawValue : "pendingReview",
                    locations: [record.manifest.parent, record.manifest.folder, record.manifest.area],
                    canUndo: false, canRecover: false, kind: .selectionGroup))
                scanned += 1; continue
            }
            if try catalogProtocol(id) == .groupedCopyV1 {
                let head = try readGroupedHead(id).head
                // This is only a bounded summary hint; Undo reclassifies the full
                // selected job. The legacy Restore action never applies to grouped Copy.
                let hasPublication = try integers("SELECT EXISTS(SELECT 1 FROM grouped_members WHERE job=? AND phase='published')", [.text(id)]).first == 1
                let canUndo = !head.undoInvalidated && [.completed, .stoppedSettled].contains(head.state) && hasPublication
                result.append(OperationRecoveryRecord(id: head.id, operation: "Copy", createdAt: head.createdAt,
                    state: head.state.rawValue, locations: [], canUndo: canUndo, canRecover: false, kind: .groupedCopy,
                    canUndoApplicationGroupedCopy: canUndo && head.permitsDirectApplicationUndo))
                scanned += 1
                continue
            }
            let head = try readHead(id).head
            // A v9/v10 summary must not offer Undo or display a deletion barrier
            // from the head alone if its mandatory directory witness is missing.
            let nativeTrashRecord = [11, 12].contains(head.version) ? try loadedRecord(id).record : nil
            if [9, 10].contains(head.version) { _ = try loadedRecord(id).record }
            let encoded = try payloads(table: "locations", id: id, limit: head.counts[2])
            guard encoded.count == head.counts[2] else { throw FileOperationFailure.recoveryUncertain }
            let size = encoded.reduce(0) { $0 + $1.count }
            if scanned > 0, bytes + size > 16_777_216 { break }
            let locations = try encoded.map { try JSONDecoder().decode(URL.self, from: $0) }
            var validation = JournalRecord(version: head.version, owner: head.owner, id: head.id, operation: head.operation)
            validation.state = head.state; validation.locations = locations
            validation.failureStage = head.failureStage
            validation.nameRename = head.nameRename
            validation.downloadAdoption = head.downloadAdoption
            validation.persistentVolumes = head.persistentVolumes
            validation.ownedTrash = head.ownedTrash
            validation.producedTreeV16 = head.producedTreeV16
            validation.selectedTrashRestore = head.selectedTrashRestore
            try OperationJournal.validateHeader(validation)
            for location in validation.locations { try OperationJournal.validateLocation(location) }
            let operation = head.operation == "Rename" ? (head.nameRename == nil ? "Rename (unchanged contents required)" : "Rename (keeps edits)") : head.operation
            let creationDidNotPublish = JournalRecord.isCreationEndingBeforePublication(head.failureStage)
                ? try loadedRecord(id).record.creationDidNotPublish : false
            let settledTransfer = validation.hasSettledTransferBeforePublication
            let hasAction: Bool
            if settledTransfer && head.counts[0] > 0 {
                hasAction = try loadedRecord(id).record.steps.contains { $0.after != nil && !$0.undone }
            } else { hasAction = !creationDidNotPublish && (head.counts[0] > 0 || head.nameRename != nil) }
            let requiresManualTrashReview = head.operation == "Move to Trash" && head.counts[3] > 0 && !head.allTrashKnown
            // The durable rename intent precedes the actual namespace call.
            // Load/validate the complete zero-step record before offering this
            // historical hint; a summary count or disabled Restore is not proof.
            let zipReplacementNotStarted: Bool
            if ArchiveUpdateProfile.isUpdate(head.version), head.operation == ArchiveUpdateProfile.title(version: head.version),
               head.state == "needsReview" || head.failureStage == JournalRecord.archivePreparationStoppedStage,
               head.counts[0] == 0, head.counts[3] == 0 {
                let record = try loadedRecord(id).record
                zipReplacementNotStarted = record.archivePreparationStopped
                    || record.state == "needsReview" && record.steps.isEmpty && record.trashIntents.isEmpty
            } else { zipReplacementNotStarted = false }
            // An engine-qualified UI hint only. Load the one v7 journal record
            // to validate topology; no body or destination is opened here.
            let adoptionUndoHint: Bool
            if allowDownloadAdoptionUndoHint, head.version == 7, head.state == "committed",
               let adoption = try? loadedRecord(id).record {
                adoptionUndoHint = adoption.downloadAdoption?.adoptedStage != nil
                    && adoption.steps.count == 1 && adoption.steps[0].after != nil
                    && !adoption.steps[0].undone
            } else { adoptionUndoHint = false }
            let publicDownloadUndoHint: Bool
            if allowPublicDownloadUndoHint, head.version == 14, head.state == "committed",
               let record = try? loadedRecord(id).record {
                // Metadata-only presentation. The opted-in engine revalidates
                // the body, object and public mark when Undo is requested.
                publicDownloadUndoHint = record.steps.count == 1
                    && record.steps[0].after != nil && !record.steps[0].undone
            } else { publicDownloadUndoHint = false }
            let publicZIPExtractionUndoHint: Bool
            if allowPublicZIPExtractionUndoHint, head.version == 15, head.state == "committed",
               let record = try? loadedRecord(id).record {
                // A full v15 record load validates the one-file private-stage
                // topology and typed mark requirement. Undo reopens the object.
                publicZIPExtractionUndoHint = record.version == 15 && record.state == "committed"
                    && record.operation == "Extract ZIP"
                    && record.areas.count == 1 && record.steps.count == 1
                    && record.steps[0].before.osManagedSecurityV1 == true
                    && record.steps[0].publicZIPExtractionMarkRequired != nil
                    && record.steps[0].after?.osManagedSecurityV1 == true
                    && !record.steps[0].undone
            } else { publicZIPExtractionUndoHint = false }
            let publicTARExtractionUndoHint: Bool
            if allowPublicTARExtractionUndoHint, head.version == 17, head.state == "committed",
               let record = try? loadedRecord(id).record {
                publicTARExtractionUndoHint = record.version == 17 && record.state == "committed"
                    && record.operation == "Extract TAR"
                    && record.areas.count == 1 && record.steps.count == 1
                    && record.steps[0].before.osManagedSecurityV1 == true
                    && record.steps[0].publicTARExtractionMarkRequired != nil
                    && record.steps[0].after?.osManagedSecurityV1 == true
                    && !record.steps[0].undone
            } else { publicTARExtractionUndoHint = false }
            let publicTreeUndoHint: Bool
            if head.version == 16, head.state == "committed",
               let purpose = head.producedTreeV16,
               ({ () -> Bool in
                   switch purpose {
                   case .receivedFolder: allowReceivedFolderUndoHint
                   case .zipExtraction: allowZIPTreeUndoHint
                   case .tarExtraction: allowTARTreeUndoHint
                   }
               }()),
               let record = try? loadedRecord(id).record {
                publicTreeUndoHint = record.producedTreeV16 == purpose
                    && record.steps.count == 1 && record.areas.count == 1
                    && record.steps[0].before.identity.isDirectory
                    && record.steps[0].before.publicTreeQuarantineV16 != nil
                    && record.steps[0].after?.publicTreeQuarantineV16 != nil
                    && !record.steps[0].undone
            } else { publicTreeUndoHint = false }
            let nativeUpdate = ArchiveUpdateProfile.isNativeUpdate(head.version)
            let admitsNativeInverse = nativeUpdate && nativeArchiveUpdateVersions.contains(head.version)
            let nativeArchiveRestoreHint: Bool
            if admitsNativeInverse,
               head.counts[0] == 1, head.counts[1] == 1,
               ["mutating", "needsReview"].contains(head.state) {
                nativeArchiveRestoreHint = OperationJournal.hasRecordedNativeArchiveOriginalOnly(
                    try loadedRecord(id).record)
            } else { nativeArchiveRestoreHint = false }
            let unsubmitted = try unsubmittedOperation(head)
            result.append(OperationRecoveryRecord(id: head.id, operation: operation, createdAt: head.createdAt, state: head.state,
                locations: locations, canUndo: adoptionUndoHint || publicDownloadUndoHint || publicZIPExtractionUndoHint
                    || publicTARExtractionUndoHint || publicTreeUndoHint ||
                    ![7, 8, 10, 14, 15, 16, 17].contains(head.version) && head.state == "committed" && hasAction && head.allTrashKnown
                    && (!nativeUpdate || admitsNativeInverse),
                canRecover: !nativeUpdate && ![7, 8, 10, 12, 14, 15, 16, 17].contains(head.version)
                    && ["preparing", "mutating", "needsReview", "undoing"].contains(head.state) && hasAction && head.allTrashKnown
                    && unsubmitted == nil,
                canRestoreOriginalZIP: nativeArchiveRestoreHint,
                requiresManualTrashReview: requiresManualTrashReview,
                zipReplacementNotStarted: zipReplacementNotStarted,
                transferRefusedBeforePublication: settledTransfer && head.failureStage == JournalRecord.transferRefusedStage,
                transferStoppedBeforePublication: validation.transferStoppedBeforePublication,
                transferPreparationInterrupted: unsubmitted == .transferBeforeStaging,
                stagedCopyInterruptedBeforePublication: unsubmitted == .checkedPrivateStage,
                creationRefusedBeforePublication: creationDidNotPublish && head.failureStage == JournalRecord.creationRefusedStage,
                creationStoppedBeforePublication: creationDidNotPublish && head.failureStage == JournalRecord.creationStoppedStage,
                creationInputsChangedBeforePublication: creationDidNotPublish && head.failureStage == JournalRecord.creationInputsChangedStage,
                renameRefusedBeforePublication: validation.renameWasRefused,
                renameStoppedBeforePublication: validation.renameWasStopped,
                renamePreparationInterrupted: unsubmitted == .preparedRename,
                renameOriginalNameVerified: validation.renameOriginalNameVerified,
                nativeTrashMarkChanged: nativeTrashRecord?.steps.contains(where: { $0.nativeTrashMarkChanged == true }) == true,
                nativeRegularFileTrashContract: head.operation == "Move to Trash" && head.version == 11 && nativeTrashRecord != nil,
                nativeDirectoryTrashContract: head.operation == "Move to Trash" && head.version == 12 && nativeTrashRecord != nil,
                selectedTrashRestoreEntryID: head.selectedTrashRestore,
                acknowledgement: reviewAcknowledgement(for: head),
                locationCheck: JournalRecord.canCheckLocations(version: head.version, operation: head.operation,
                    state: head.state, stepCount: head.counts[0])
                    ? .init(recordID: head.id, owner: owner, revision: head.revision) : nil))
            scanned += 1; bytes += size
        }
        let more = scanned < ids.count
        let catalog = localUndoCatalog
        for index in result.indices { result[index].localUndoCatalog = catalog }
        return (attentionOnly ? result.filter(\.requiresReviewAttention) : result,
                more && scanned > 0 ? UUID(uuidString: ids[scanned - 1]) : nil)
    }

    func readHead(_ id: String) throws -> (head: Head, data: Data, revision: Int64) {
        let statement = try prepare("SELECT revision,head,checksum,state,created_at FROM jobs WHERE id=?", [.text(id)])
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw FileOperationFailure.recoveryUncertain }
        let revision = sqlite3_column_int64(statement, 0)
        let data = try blob(statement, 1)
        guard Self.digest(data) == string(statement, 2) else { throw FileOperationFailure.recoveryUncertain }
        let head = try JSONDecoder().decode(Head.self, from: data)
        if [4, 7, 9, 10].contains(catalogVersion) {
            let expected = try OperationCatalogProtocol.ordinary(version: head.version)
            guard try catalogProtocol(id) == expected,
                  try integers("SELECT count(*) FROM grouped_groups WHERE job=?", [.text(id)]) == [0],
                  try integers("SELECT count(*) FROM grouped_members WHERE job=?", [.text(id)]) == [0],
                  try integers("SELECT count(*) FROM grouped_revision_heads WHERE job=?", [.text(id)]) == [0] else { throw FileOperationFailure.recoveryUncertain }
        }
        guard head.id.uuidString == id, head.owner == owner, head.counts.count == 4,
              head.revision == revision, revision >= 0, revision < Int64(Int.max - 1),
              string(statement, 3) == head.state,
              sqlite3_column_double(statement, 4) == head.createdAt.timeIntervalSinceReferenceDate,
              try integers("SELECT max(revision) FROM events WHERE job=?", [.text(id)]) == [revision],
              try texts("SELECT state FROM events WHERE job=? AND revision=?", [.text(id), .int(revision)]) == [head.state] else {
            throw FileOperationFailure.recoveryUncertain
        }
        try OperationJournal.validateCapacity(steps: head.counts[0], areas: head.counts[1], locations: head.counts[2], trashIntents: head.counts[3])
        // Summaries must not hide malformed mixed-protocol rows behind empty
        // temporary validation arrays. Full loading validates their payloads too.
        var header = JournalRecord(version: head.version, owner: head.owner, id: head.id, operation: head.operation)
        header.revision = head.revision; header.state = head.state; header.failureStage = head.failureStage
        header.nameRename = head.nameRename; header.downloadAdoption = head.downloadAdoption
        header.persistentVolumes = head.persistentVolumes
        header.ownedTrash = head.ownedTrash
        header.producedTreeV16 = head.producedTreeV16
        header.selectedTrashRestore = head.selectedTrashRestore
        try OperationJournal.validateHeader(header)
        if let ordinal = head.selectedTrashRestore, ordinal >= head.counts[0] {
            throw FileOperationFailure.recoveryUncertain
        }
        if head.version == 2 || head.version == 4 {
            guard head.counts[0] == 0, head.counts[1] == 0, head.counts[3] == 0,
                  head.nameRename != nil else { throw FileOperationFailure.recoveryUncertain }
        } else if ArchiveUpdateProfile.isUpdate(head.version) {
            guard head.operation == ArchiveUpdateProfile.title(version: head.version), head.nameRename == nil,
                  head.counts[0] <= (ArchiveUpdateProfile.isNativeUpdate(head.version) ? 2 : 3), head.counts[1] <= 1,
                  head.counts[3] <= (ArchiveUpdateProfile.isNativeUpdate(head.version) ? 0 : 1),
                  (!ArchiveUpdateProfile.isNativeUpdate(head.version) || !["cleanupReview", "cleaned"].contains(head.state)),
                  (head.counts[0] == 0 || head.counts[1] == 1) else {
                throw FileOperationFailure.recoveryUncertain
            }
            if head.failureStage == JournalRecord.archivePreparationStoppedStage {
                guard ArchiveUpdateProfile.isNativeUpdate(head.version), head.state == "committed",
                      head.counts[0] == 0, head.counts[1] == 1, head.counts[3] == 0 else {
                    throw FileOperationFailure.recoveryUncertain
                }
            } else if head.state == "committed" {
                guard head.counts[0] == 2, head.counts[1] == 1, head.counts[3] == 0 else {
                    throw FileOperationFailure.recoveryUncertain
                }
            }
            if head.state == "undone" {
                guard (1...2).contains(head.counts[0]), head.counts[1] == 1,
                      head.counts[3] == 0 else { throw FileOperationFailure.recoveryUncertain }
            }
            if head.state == "cleaned" {
                guard (2...3).contains(head.counts[0]), head.counts[1] == 1, head.counts[3] == 1 else {
                    throw FileOperationFailure.recoveryUncertain
                }
            }
        } else if JournalRecord.isPublicProduction(head.version) {
            let expectedOperation = head.version == 14 ? "Download" : head.version == 15 ? "Extract ZIP"
                : head.version == 17 ? "Extract TAR" : head.producedTreeV16?.historyTitle
            guard head.operation == expectedOperation, head.nameRename == nil,
                  head.downloadAdoption == nil, head.counts[0] <= 1,
                  head.counts[1] <= 1, head.counts[3] == 0 else {
                throw FileOperationFailure.recoveryUncertain
            }
            if ["committed", "undone"].contains(head.state) {
                guard head.counts[0] == 1, head.counts[1] == 1 else { throw FileOperationFailure.recoveryUncertain }
            }
        } else if head.version == 7 {
            guard head.operation == "Download", head.nameRename == nil,
                  head.counts[0] <= 1, head.counts[1] <= 1, head.counts[3] == 0,
                  (head.counts[0] == 0 || head.downloadAdoption?.adoptedStage != nil) else {
                throw FileOperationFailure.recoveryUncertain
            }
            if ["committed", "undone"].contains(head.state) {
                guard head.counts[0] == 1, head.counts[1] == 1 else { throw FileOperationFailure.recoveryUncertain }
            }
        } else if head.version == 8 || head.version == 10 {
            guard head.counts[0] > 0, head.counts[0] <= OperationJournal.maximumTrashIntents,
                  head.counts[1] == 0, head.counts[3] == head.counts[0],
                  head.ownedTrash?.itemCount == head.counts[0] else { throw FileOperationFailure.recoveryUncertain }
        } else if ![1, 3, 9, 11, 12].contains(head.version) || head.nameRename != nil { throw FileOperationFailure.recoveryUncertain }
        return (head, data, revision)
    }

    func record(_ id: String) throws -> JournalRecord { try loadedRecord(id).record }

    func loadedRecord(_ id: String) throws -> (record: JournalRecord, rows: [[Data]]) {
        let (head, data, revision) = try readHead(id)
        try OperationJournal.validateCapacity(steps: head.counts[0], areas: head.counts[1], locations: head.counts[2], trashIntents: head.counts[3])
        var remaining = OperationJournal.maximumRecordBytes - data.count
        var rows: [[Data]] = []
        for (index, table) in Self.tables.enumerated() {
            let values = try payloads(table: table, id: id, limit: head.counts[index], maximumBytes: remaining)
            remaining -= values.reduce(0) { $0 + $1.count }
            rows.append(values)
        }
        guard rows.map(\.count) == head.counts,
              try integers("SELECT bytes FROM jobs WHERE id=?", [.text(id)]) == [Int64(OperationJournal.maximumRecordBytes - remaining)],
              try integers("SELECT max(revision) FROM events WHERE job=?", [.text(id)]) == [revision],
              try texts("SELECT state FROM events WHERE job=? AND revision=?", [.text(id), .int(revision)]) == [head.state] else {
            throw FileOperationFailure.recoveryUncertain
        }
        let decoder = JSONDecoder()
        var record = JournalRecord(version: head.version, owner: head.owner, id: head.id, operation: head.operation)
        record.createdAt = head.createdAt; record.revision = Int(revision) + 1; record.state = head.state; record.failureStage = head.failureStage
        record.nameRename = head.nameRename
        record.downloadAdoption = head.downloadAdoption
        record.persistentVolumes = head.persistentVolumes
        record.ownedTrash = head.ownedTrash
        record.producedTreeV16 = head.producedTreeV16
        record.selectedTrashRestore = head.selectedTrashRestore
        record.steps = try rows[0].map { try decoder.decode(JournalStep.self, from: $0) }
        record.areas = try rows[1].map { try decoder.decode(JournalArea.self, from: $0) }
        record.locations = try rows[2].map { try decoder.decode(URL.self, from: $0) }
        record.trashIntents = try rows[3].map { try decoder.decode(JournalTrashIntent.self, from: $0) }
        try measureJournal(hooks.metrics, .validation) { try OperationJournal.validate(record, metrics: hooks.metrics) }
        return (record, rows)
    }

    func payloads(table: String, id: String, limit: Int, maximumBytes: Int = OperationJournal.maximumRecordBytes) throws -> [Data] {
        let statement = try prepare("SELECT ordinal,payload,checksum FROM \(table) WHERE job=? ORDER BY ordinal LIMIT ?", [.text(id), .int(Int64(limit + 1))])
        defer { sqlite3_finalize(statement) }
        var result: [Data] = []
        var bytes = 0
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw Self.failure(status) }
            guard result.count < limit, sqlite3_column_int64(statement, 0) == Int64(result.count) else { throw FileOperationFailure.recoveryUncertain }
            let data = try blob(statement, 1)
            guard Self.digest(data) == string(statement, 2) else { throw FileOperationFailure.recoveryUncertain }
            bytes += data.count
            guard bytes <= maximumBytes else { throw FileOperationFailure.recoveryUncertain }
            result.append(data)
        }
        return result
    }

    func legacyImports() throws -> [String: (revision: Int, digest: String, name: String)] {
        let statement = try prepare("SELECT job,revision,digest,last_name FROM legacy_imports LIMIT 10001")
        defer { sqlite3_finalize(statement) }
        var result: [String: (Int, String, String)] = [:]
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW, result.count < 10_000 else { throw FileOperationFailure.recoveryUncertain }
            result[string(statement, 0)] = (Int(sqlite3_column_int64(statement, 1)), string(statement, 2), string(statement, 3))
        }
        return result
    }

    func reserve(estimatedBytes: Int) throws {
        try validateFiles()
        guard estimatedBytes >= 0, estimatedBytes <= OperationJournal.maximumRecordBytes else { throw FileOperationFailure.unsupported }
        let pageSize = try integer("PRAGMA page_size")
        let used = (try integer("PRAGMA page_count") - integer("PRAGMA freelist_count")) * pageSize
        // Conservative metadata headroom, not a filesystem space guarantee.
        guard used + Int64(estimatedBytes) * 3 + 1_048_576 < min(Self.maximumStoreBytes, try integer("PRAGMA max_page_count") * pageSize) else { throw FileOperationFailure.unsupported }
        var fs = statfs()
        guard fstatfs(anchor.fd, &fs) == 0 else { throw posixFailure() }
        guard UInt64(fs.f_bavail) * UInt64(fs.f_bsize) >= UInt64(estimatedBytes) * 3 + 1_048_576 else { throw FileOperationFailure.outOfSpace }
    }

    func durabilityConfiguration() throws -> (synchronous: Int64, fullFSync: Int64) {
        (try integer("PRAGMA synchronous"), try integer("PRAGMA fullfsync"))
    }

    struct MaintenanceSummary: Sendable {
        let databaseBytes: Int64
        let eventCount: Int64
        let freePages: Int64
    }
    func maintenance(compact: Bool, cancellation: OperationCancellation = OperationCancellation()) throws -> MaintenanceSummary {
        if [9,10].contains(catalogVersion), try integer("SELECT count(*) FROM job_protocols WHERE kind='textRevisionV3'") > 0 {
            throw FileOperationFailure.unsupported
        }
        if [7, 9, 10].contains(catalogVersion), try integer("SELECT count(*) FROM job_protocols WHERE kind='selectionGroupV2'") > 0 {
            throw FileOperationFailure.unsupported
        }

        try validateFiles()
        try cancellation.check()
        if compact {
            if [4, 7, 9, 10].contains(catalogVersion) { try validateCatalog(cancellation: cancellation) }
            // Events summarize phases only. Complete latest rows remain authoritative.
            // No legacy evidence, retained object, area or recovery row is deleted.
            try transaction {
                try exec("DELETE FROM events WHERE revision < (SELECT revision FROM jobs WHERE jobs.id=events.job) AND job IN (SELECT id FROM jobs WHERE state IN ('committed','undone','cleaned'))")
                if [4, 7, 9, 10].contains(catalogVersion) {
                    try exec("DELETE FROM events WHERE revision < (SELECT revision FROM jobs WHERE jobs.id=events.job) AND job IN (SELECT job FROM job_protocols WHERE kind='groupedCopyV1') AND job IN (SELECT id FROM jobs WHERE state IN ('completed','stoppedSettled','undone','cleaned'))")
                    try exec("DELETE FROM grouped_revision_heads WHERE revision < (SELECT revision FROM jobs WHERE jobs.id=grouped_revision_heads.job) AND job IN (SELECT id FROM jobs WHERE state IN ('completed','stoppedSettled','undone','cleaned'))")
                }
            }
            try exec("PRAGMA incremental_vacuum(256)")
            try validateFiles()
        }
        return MaintenanceSummary(databaseBytes: try integer("PRAGMA page_count") * integer("PRAGMA page_size"),
                                  eventCount: try integer("SELECT count(*) FROM events"), freePages: try integer("PRAGMA freelist_count"))
    }

    func encode<T: Encodable>(_ value: T) throws -> Data {
        let data = try measureJournal(hooks.metrics, .encoding) { try encoder.encode(value) }
        hooks.metrics?.add(.encodedRows, 1)
        hooks.metrics?.add(.encodedBytes, data.count)
        guard data.count <= Self.maximumRowBytes else { throw FileOperationFailure.unsupported }
        return data
    }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).lowercaseHex }
    enum Value { case text(String), int(Int64), double(Double), blob(Data), null }
    func prepare(_ sql: String, _ values: [Value] = []) throws -> OpaquePointer {
        try inspectionBudget?.check()
        var statement: OpaquePointer?
        let status = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard status == SQLITE_OK, let statement else { throw observedFailure(status) }
        do {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (offset, value) in values.enumerated() {
                let index = Int32(offset + 1)
                let result: Int32
                switch value {
                case .text(let text): result = text.withCString { sqlite3_bind_text(statement, index, $0, -1, transient) }
                case .int(let integer): result = sqlite3_bind_int64(statement, index, integer)
                case .double(let number): result = sqlite3_bind_double(statement, index, number)
                case .blob(let bytes): result = bytes.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(bytes.count), transient) }
                case .null: result = sqlite3_bind_null(statement, index)
                }
                guard result == SQLITE_OK else { throw Self.failure(result) }
            }
            return statement
        } catch { sqlite3_finalize(statement); throw error }
    }
    func run(_ sql: String, _ values: [Value] = []) throws {
        guard !isReadOnlyInspection else { throw FileOperationFailure.invalidRequest }
        let measurementStart = hooks.metrics?.start()
        defer { if let measurementStart { hooks.metrics?.finish(.rowSQL, since: measurementStart) } }
        let statement = try prepare(sql, values); defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE else { throw observedFailure(result) }
    }
    func exec(_ sql: String) throws {
        if isReadOnlyInspection {
            guard ["PRAGMA trusted_schema=OFF", "PRAGMA query_only=ON", "PRAGMA temp_store=MEMORY",
                   "PRAGMA cache_size=-2048"].contains(sql) else { throw FileOperationFailure.invalidRequest }
        }
        let result = sqlite3_exec(db, sql, nil, nil, nil)
        guard result == SQLITE_OK else { throw observedFailure(result) }
    }
    func observedFailure(_ code: Int32) -> FileOperationFailure {
        hooks.observedSQLiteFailureCode?(code)
        if observingTextRecordStart, code != SQLITE_OK { FileOperationDiagnostics.sqliteFailure(code) }
        return Self.failure(code)
    }
    func transaction(_ action: () throws -> Void) throws {
        guard !isReadOnlyInspection else { throw FileOperationFailure.invalidRequest }
        try validateFiles(); try exec("BEGIN IMMEDIATE")
        do {
            try action(); try validateFiles()
            try measureJournal(hooks.metrics, .commit) { try exec("COMMIT") }
            // Test-only lost acknowledgement: the transaction committed, but its caller
            // receives an error through exactly the transaction-failure path.
            try hooks.afterCommitBeforeAcknowledgement?()
        } catch {
            let original = error
            do { try hooks.beforeSaveRollback?(); try exec("ROLLBACK") } catch { /* Preserve the original save failure. */ }
            throw original
        }
    }
    func texts(_ sql: String, _ values: [Value] = []) throws -> [String] {
        let statement = try prepare(sql, values); defer { sqlite3_finalize(statement) }
        var result: [String] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { throw Self.failure(status) }
            result.append(string(statement, 0))
        }
    }
    func integers(_ sql: String, _ values: [Value] = []) throws -> [Int64] {
        let statement = try prepare(sql, values); defer { sqlite3_finalize(statement) }
        var result: [Int64] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { throw Self.failure(status) }
            result.append(sqlite3_column_int64(statement, 0))
        }
    }
    func integer(_ sql: String) throws -> Int64 {
        guard let value = try integers(sql).first else { throw FileOperationFailure.recoveryUncertain }; return value
    }
    func string(_ statement: OpaquePointer, _ column: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, column) else { return "" }
        return String(cString: pointer)
    }
    func blob(_ statement: OpaquePointer, _ column: Int32) throws -> Data {
        let count = sqlite3_column_bytes(statement, column)
        guard count >= 0, count <= Self.maximumRowBytes, let pointer = sqlite3_column_blob(statement, column) else { throw FileOperationFailure.recoveryUncertain }
        hooks.metrics?.add(.sqlPayloadReads,1);hooks.metrics?.add(.sqlPayloadBytes,Int(count))
        return Data(bytes: pointer, count: Int(count))
    }
    /// Explicit opt-in migration only. OperationJournal owns the writer lock and
    /// reopens this connection cold before returning successful upgrade authority.
    func upgradeForGroupedCopy(cancellation: OperationCancellation) throws {
        try validateFiles()
        guard editCache == nil, groupedEditCache == nil else { throw FileOperationFailure.unavailable }
        if [4, 7, 9, 10].contains(catalogVersion) { try validateCatalog(cancellation: cancellation); return }
        guard catalogVersion == 3 else { throw FileOperationFailure.recoveryUncertain }
        try validateCatalog(cancellation: cancellation)
        try transaction {
            for sql in Self.groupedSchema { try exec(sql) }
            try eachJobID { id in
                try cancellation.check()
                let record = try loadedRecord(id).record
                let kind = try OperationCatalogProtocol.ordinary(version: record.version)
                try run("INSERT INTO job_protocols VALUES (?, ?, ?)", [.text(id), .text(kind.rawValue), .int(Int64(kind.version))])
            }
            try run("UPDATE metadata SET value='4' WHERE key='version'")
            try exec("PRAGMA user_version=4")
            try hooks.beforeCatalogUpgradeCommit?()
        }
        catalogVersion = 4
        try hooks.afterCatalogUpgradeCommit?()
    }

    func eachJobID(_ body: (String) throws -> Void) throws {
        guard try integer("SELECT count(*) FROM jobs") <= 10_000 else { throw FileOperationFailure.recoveryUncertain }
        var previous: String?
        while true {
            let ids = try previous.map { try texts("SELECT id FROM jobs WHERE id > ? ORDER BY id LIMIT 64", [.text($0)]) }
                ?? texts("SELECT id FROM jobs ORDER BY id LIMIT 64")
            guard !ids.isEmpty else { return }
            for id in ids {
                guard UUID(uuidString: id)?.uuidString == id else { throw FileOperationFailure.recoveryUncertain }
                try body(id)
            }
            previous = ids.last
        }
    }

    func validateCatalog(cancellation: OperationCancellation) throws {
        try validateFiles(); try cancellation.check()
        guard try texts("PRAGMA quick_check") == ["ok"] else { throw FileOperationFailure.recoveryUncertain }
        let foreign = try prepare("PRAGMA foreign_key_check", [])
        defer { sqlite3_finalize(foreign) }
        guard sqlite3_step(foreign) == SQLITE_DONE else { throw FileOperationFailure.recoveryUncertain }
        if [4, 7, 9, 10].contains(catalogVersion) {
            guard try integer("SELECT count(*) FROM job_protocols") == integer("SELECT count(*) FROM jobs") else { throw FileOperationFailure.recoveryUncertain }
        }
        try eachJobID { id in
            hooks.metrics?.add(.fullAuditJobs,1)
            try cancellation.check()
            _ = try catalogRecord(UUID(uuidString: id)!)
        }
        if catalogVersion == 9 { _ = try legacyTextGraph9() }
        if catalogVersion == 10 { try validateEpochCatalog10(cancellation:cancellation) }
        try cancellation.check()
    }

    func catalogProtocol(_ id: String) throws -> OperationCatalogProtocol {
        if ![4, 7, 9, 10].contains(catalogVersion) { return .treeV1 }
        let statement = try prepare("SELECT kind,version FROM job_protocols WHERE job=?", [.text(id)])
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let kind = OperationCatalogProtocol(rawValue: string(statement, 0)),
              sqlite3_column_int64(statement, 1) == Int64(kind.version), sqlite3_step(statement) == SQLITE_DONE else { throw FileOperationFailure.recoveryUncertain }
        return kind
    }

    func writeLegacyProtocol(_ record: JournalRecord, promotingOwnedTrash: Bool = false) throws {
        guard [4, 7, 9, 10].contains(catalogVersion) else { return }
        let kind = try OperationCatalogProtocol.ordinary(version: record.version)
        let existing = try texts("SELECT kind FROM job_protocols WHERE job=?", [.text(record.id.uuidString)])
        if promotingOwnedTrash {
            let from: OperationCatalogProtocol = record.version == 10 ? .treeTrashRootAddV9 : .treeV3
            guard [8, 10].contains(record.version), existing == [from.rawValue] else {
                throw FileOperationFailure.recoveryUncertain
            }
            try run("UPDATE job_protocols SET kind=?,version=? WHERE job=? AND kind=? AND version=?",
                    [.text(kind.rawValue), .int(Int64(kind.version)), .text(record.id.uuidString),
                     .text(from.rawValue), .int(Int64(from.version))])
            guard sqlite3_changes(db) == 1 else { throw FileOperationFailure.recoveryUncertain }
            return
        }
        if [8, 10].contains(record.version) && existing.isEmpty { throw FileOperationFailure.recoveryUncertain }
        guard existing.isEmpty || existing == [kind.rawValue] else { throw FileOperationFailure.recoveryUncertain }
        try run("INSERT INTO job_protocols VALUES (?, ?, ?) ON CONFLICT(job) DO NOTHING",
                [.text(record.id.uuidString), .text(kind.rawValue), .int(Int64(kind.version))])
    }

    func catalogRecord(_ id: UUID) throws -> OperationCatalogRecord? {
        try validateFiles()
        guard sqlite3_get_autocommit(db) != 0 else { throw FileOperationFailure.recoveryUncertain }
        guard !(try integers("SELECT revision FROM jobs WHERE id=?", [.text(id.uuidString)])).isEmpty else { return nil }
        if try catalogProtocol(id.uuidString) == .textRevisionV3 { return .textRevisionV3(try textRecordV2(id)) }
        if [9,10].contains(catalogVersion) {
            for table in ["text_revision_events", "text_revision_heads", "text_revision_exports"] {
                guard try integers("SELECT count(*) FROM \(table) WHERE job=?", [.text(id.uuidString)]) == [0] else { throw FileOperationFailure.recoveryUncertain }
            }
        }
        if catalogVersion == 10 {
            guard try integers("SELECT text_slot10 IS NULL FROM jobs WHERE id=?",[.text(id.uuidString)]) == [1] else {throw FileOperationFailure.recoveryUncertain}
            for table in ["text_members10","text_epoch_edges10","text_mutation_guards10"] {
                guard try integers("SELECT count(*) FROM \(table) WHERE job=?",[.text(id.uuidString)]) == [0] else {throw FileOperationFailure.recoveryUncertain}
            }
        }
        if try catalogProtocol(id.uuidString) == .selectionGroupV2 { return .selectionGroupV2(try loadSelectionGroup(id.uuidString)) }
        if [7, 9, 10].contains(catalogVersion) {
            guard try integers("SELECT count(*) FROM selection_members WHERE job=?", [.text(id.uuidString)]) == [0],
                  try integers("SELECT count(*) FROM selection_events WHERE job=?", [.text(id.uuidString)]) == [0] else { throw FileOperationFailure.recoveryUncertain }
        }
        if try catalogProtocol(id.uuidString) == .groupedCopyV1 { return .groupedCopyV1(try loadedGroupedRecord(id.uuidString).record) }
        let record = try loadedRecord(id.uuidString).record
        if ArchiveUpdateProfile.isNativeUpdate(record.version) { return .nativeArchiveUpdate(record) }
        switch record.version {
        case 1: return .treeV1(record)
        case 2: return .nameRenameV2(record)
        case 3: return .treeV3(record)
        case 4: return .nameRenameV4(record)
        case 5: return .archiveUpdateV5(record)
        case 6: return .archiveStrictCloneV6(record)
        case 7: return .downloadAdoptionV7(record)
        case 8: return .ownedTrashV8(record)
        case 9: return .treeTrashRootAddV9(record)
        case 10: return .ownedTrashRootAddDeleteV10(record)
        case 11: return .treeNativeTrashV11(record)
        case 12: return .treeNativeTrashV12(record)
        case 14: return .receivedPublicDownloadV14(record)
        case 15: return .publicZIPExtractionFileV15(record)
        case 16: return .publicProducedTreeV16(record)
        case 17: return .publicTARExtractionFileV17(record)
        default: throw FileOperationFailure.recoveryUncertain
        }
    }

    func beginGroupedEdit(members: [GroupedCopyManifestMember], groupSize: Int,
                          metadataPolicy: TransferMetadataPolicy, privateStage: GroupedCopyPrivateStage?) throws -> GroupedCopyEditSession {
        try validateFiles()
        guard [4, 7, 9, 10].contains(catalogVersion) else { throw FileOperationFailure.unsupported }
        guard sqlite3_get_autocommit(db) != 0 else { throw FileOperationFailure.recoveryUncertain }
        let id = UUID()
        let head = GroupedCopyHead(protocolKind: .groupedCopyV1, protocolVersion: privateStage?.protocolVersion ?? 1, owner: owner, id: id,
            createdAt: Date(), metadataPolicy: metadataPolicy, groupSize: groupSize, admittedCount: members.count,
            groupCount: 0, revision: 0, state: .preparing, undoInvalidated: false, reviewIntent: nil, privateStage: privateStage)
        let record = GroupedCopyRecord(head: head, groups: [], members: members.enumerated().map {
            GroupedCopyMember(owner: owner, job: id, ordinal: $0.offset, manifest: $0.element, progress: .notDeclared)
        })
        try record.validate()
        var estimate = 16_384 + members.count * 4096 + ((members.count + groupSize - 1) / groupSize) * 1024
        for member in members {
            let pathBytes = member.source.url.path.utf8.count + member.destination.url.path.utf8.count
            guard pathBytes <= Self.maximumRowBytes else { throw FileOperationFailure.unsupported }
            let (next, overflow) = estimate.addingReportingOverflow(pathBytes * 8)
            guard !overflow, next <= OperationJournal.maximumRecordBytes else { throw FileOperationFailure.unsupported }
            estimate = next
        }
        try reserve(estimatedBytes: estimate)
        let session = GroupedCopyEditSession(record, new: true)
        groupedEditCache?.session.invalidate()
        groupedEditCache = GroupedEditCache(session: session, groups: [], members: [])
        editCache = nil; cachedRows = [:]; cachedRecords = [:]
        return session
    }

    func openGroupedEdit(_ id: UUID) throws -> GroupedCopyEditSession? {
        try validateFiles()
        guard [4, 7, 9, 10].contains(catalogVersion) else { throw FileOperationFailure.unsupported }
        guard sqlite3_get_autocommit(db) != 0 else { throw FileOperationFailure.recoveryUncertain }
        guard !(try integers("SELECT revision FROM jobs WHERE id=?", [.text(id.uuidString)])).isEmpty else { return nil }
        let loaded = try loadedGroupedRecord(id.uuidString)
        let session = GroupedCopyEditSession(loaded.record, new: false)
        groupedEditCache?.session.invalidate()
        groupedEditCache = GroupedEditCache(session: session, groups: loaded.groups, members: loaded.members)
        editCache = nil; cachedRows = [:]; cachedRecords = [:]
        return session
    }

    func save(_ session: GroupedCopyEditSession) throws {
        let started = hooks.metrics?.start()
        defer { if let started { hooks.metrics?.finish(.save, since: started) } }
        do { try saveGrouped(session) }
        catch {
            // Even a pre-commit failure retires grouped authority. No caller can
            // confuse its in-memory filesystem observations with a committed subset.
            session.invalidate()
            if groupedEditCache?.session === session { groupedEditCache = nil }
            throw error
        }
    }

    func saveGrouped(_ session: GroupedCopyEditSession) throws {
        guard [4, 7, 9, 10].contains(catalogVersion), session.valid, let cache = groupedEditCache,
              cache.session === session, cache.revision == session.revision else { throw FileOperationFailure.recoveryUncertain }
        try validateFiles()
        let record = session.snapshot, id = session.id.uuidString
        try GroupedCopyRecord.validateHead(record.head)
        let revisions = try integers("SELECT revision FROM jobs WHERE id=?", [.text(id)])
        guard revisions.isEmpty ? session.revision == 0 : revisions == [Int64(session.revision - 1)],
              record.groups.count == record.head.groupCount, record.members.count == record.head.admittedCount,
              record.groups.count >= cache.groups.count, record.members.count >= cache.members.count else { throw FileOperationFailure.recoveryUncertain }
        if revisions.isEmpty {
            guard try integer("SELECT count(*) FROM jobs") < 10_000 else { throw FileOperationFailure.unsupported }
        } else { guard try catalogProtocol(id) == .groupedCopyV1 else { throw FileOperationFailure.recoveryUncertain } }
        var groupChanges: [(Int, Data)] = [], memberChanges: [(Int, Data)] = []
        var bytes = cache.bytes
        for index in session.changedGroups.sorted() {
            guard record.groups.indices.contains(index) else { throw FileOperationFailure.recoveryUncertain }
            hooks.metrics?.add(.comparedRows, 1); hooks.metrics?.add(.validatedRows, 1)
            try record.validateGroup(at: index)
            let encoded = try encode(record.groups[index])
            let prior = index < cache.groups.count ? cache.groups[index] : nil
            if encoded != prior { bytes += encoded.count - (prior?.count ?? 0); groupChanges.append((index, encoded)) }
        }
        for index in session.changedMembers.sorted() {
            guard record.members.indices.contains(index) else { throw FileOperationFailure.recoveryUncertain }
            hooks.metrics?.add(.comparedRows, 1); hooks.metrics?.add(.validatedRows, 1)
            try GroupedCopyRecord.validateMember(record.members[index], head: record.head)
            let encoded = try encode(record.members[index])
            let prior = index < cache.members.count ? cache.members[index] : nil
            if encoded != prior { bytes += encoded.count - (prior?.count ?? 0); memberChanges.append((index, encoded)) }
        }
        let head = try encode(record.head), checksum = Self.digest(head)
        let (size, overflow) = bytes.addingReportingOverflow(head.count)
        guard !overflow, size <= OperationJournal.maximumRecordBytes else { throw FileOperationFailure.unsupported }
        try transaction {
            try run("INSERT INTO jobs (id,revision,created_at,state,head,checksum,bytes) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision,created_at=excluded.created_at,state=excluded.state,head=excluded.head,checksum=excluded.checksum,bytes=excluded.bytes",
                [.text(id), .int(Int64(session.revision)), .double(record.head.createdAt.timeIntervalSinceReferenceDate), .text(record.head.state.rawValue), .blob(head), .text(checksum), .int(Int64(size))])
            try run("INSERT INTO job_protocols VALUES (?, ?, 1) ON CONFLICT(job) DO NOTHING", [.text(id), .text(OperationCatalogProtocol.groupedCopyV1.rawValue)])
            hooks.metrics?.add(.rowScanCandidates, groupChanges.count + memberChanges.count)
            for (index, data) in groupChanges {
                hooks.metrics?.add(.writtenRows, 1)
                try run("INSERT INTO grouped_groups VALUES (?, ?, ?, ?, ?) ON CONFLICT(job,ordinal) DO UPDATE SET phase=excluded.phase,payload=excluded.payload,checksum=excluded.checksum",
                    [.text(id), .int(Int64(index)), .text(record.groups[index].phase.rawValue + ":" + record.groups[index].cleanup.phase), .blob(data), .text(Self.digest(data))])
            }
            for (index, data) in memberChanges {
                hooks.metrics?.add(.writtenRows, 1)
                let member = record.members[index]
                try run("INSERT INTO grouped_members VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(job,ordinal) DO UPDATE SET group_ordinal=excluded.group_ordinal,phase=excluded.phase,payload=excluded.payload,checksum=excluded.checksum",
                    [.text(id), .int(Int64(index)), member.progress.declaration.map { .int(Int64($0.groupOrdinal)) } ?? .null,
                     .text(member.progress.phase), .blob(data), .text(Self.digest(data))])
            }
            try run("INSERT INTO events VALUES (?, ?, ?)", [.text(id), .int(Int64(session.revision)), .text(record.head.state.rawValue)])
            try run("INSERT INTO grouped_revision_heads VALUES (?, ?, ?)", [.text(id), .int(Int64(session.revision)), .text(checksum)])
            try hooks.beforeSaveCommit?()
        }
        try hooks.afterSaveCommit?(); try validateFiles()
        for (index, data) in groupChanges {
            if index == cache.groups.count { cache.groups.append(data) } else { cache.groups[index] = data }
        }
        for (index, data) in memberChanges {
            if index == cache.members.count { cache.members.append(data) } else { cache.members[index] = data }
        }
        cache.bytes = bytes; session.didCommit(); cache.revision = session.revision
    }

    func readGroupedHead(_ id: String) throws -> (head: GroupedCopyHead, data: Data, bytes: Int) {
        guard [4, 7, 9, 10].contains(catalogVersion), try catalogProtocol(id) == .groupedCopyV1 else { throw FileOperationFailure.recoveryUncertain }
        let statement = try prepare("SELECT revision,head,checksum,state,created_at,bytes FROM jobs WHERE id=?", [.text(id)])
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw FileOperationFailure.recoveryUncertain }
        let data = try blob(statement, 1), checksum = Self.digest(data)
        guard checksum == string(statement, 2) else { throw FileOperationFailure.recoveryUncertain }
        let head = try JSONDecoder().decode(GroupedCopyHead.self, from: data)
        try GroupedCopyRecord.validateHead(head)
        let revision = Int64(head.revision), bytes = sqlite3_column_int64(statement, 5)
        guard head.owner == owner, head.id.uuidString == id, sqlite3_column_int64(statement, 0) == revision,
              string(statement, 3) == head.state.rawValue, sqlite3_column_double(statement, 4) == head.createdAt.timeIntervalSinceReferenceDate,
              bytes >= Int64(data.count), bytes <= Int64(OperationJournal.maximumRecordBytes),
              try integers("SELECT max(revision) FROM events WHERE job=?", [.text(id)]) == [revision],
              try texts("SELECT state FROM events WHERE job=? AND revision=?", [.text(id), .int(revision)]) == [head.state.rawValue],
              try integers("SELECT max(revision) FROM grouped_revision_heads WHERE job=?", [.text(id)]) == [revision],
              try texts("SELECT head_checksum FROM grouped_revision_heads WHERE job=? AND revision=?", [.text(id), .int(revision)]) == [checksum],
              try integers("SELECT count(*) FROM grouped_groups WHERE job=?", [.text(id)]) == [Int64(head.groupCount)],
              try integers("SELECT count(*) FROM grouped_members WHERE job=?", [.text(id)]) == [Int64(head.admittedCount)] else { throw FileOperationFailure.recoveryUncertain }
        for table in Self.tables {
            guard try integers("SELECT count(*) FROM \(table) WHERE job=?", [.text(id)]) == [0] else { throw FileOperationFailure.recoveryUncertain }
        }
        guard try integers("SELECT count(*) FROM legacy_imports WHERE job=?", [.text(id)]) == [0] else { throw FileOperationFailure.recoveryUncertain }
        return (head, data, Int(bytes))
    }

    func hasExactFirstGroupedManifest(_ manifest: GroupedCopyRecord) throws -> Bool {
        guard manifest.isInitialManifest, manifest.head.owner == owner else { return false }
        try validateFiles()
        let stored = try loadedGroupedRecord(manifest.head.id.uuidString)
        guard stored.groups.isEmpty, stored.members.count == manifest.members.count,
              stored.headBytes == (try encode(manifest.head)) else { return false }
        for (bytes, member) in zip(stored.members, manifest.members) {
            guard bytes == (try encode(member)) else { return false }
        }
        try validateFiles()
        return true
    }

    func loadedGroupedRecord(_ id: String) throws
        -> (record: GroupedCopyRecord, groups: [Data], members: [Data], headBytes: Data) {
        let loaded = try readGroupedHead(id)
        var remaining = OperationJournal.maximumRecordBytes - loaded.data.count
        let groupData = try payloads(table: "grouped_groups", id: id, limit: loaded.head.groupCount, maximumBytes: remaining)
        remaining -= groupData.reduce(0) { $0 + $1.count }
        let memberData = try payloads(table: "grouped_members", id: id, limit: loaded.head.admittedCount, maximumBytes: remaining)
        remaining -= memberData.reduce(0) { $0 + $1.count }
        guard OperationJournal.maximumRecordBytes - remaining == loaded.bytes else { throw FileOperationFailure.recoveryUncertain }
        let decoder = JSONDecoder()
        var record = GroupedCopyRecord(head: loaded.head,
            groups: try groupData.map { try decoder.decode(GroupedCopyGroup.self, from: $0) },
            members: try memberData.map { try decoder.decode(GroupedCopyMember.self, from: $0) })
        try record.validate()
        for group in record.groups {
            guard try texts("SELECT phase FROM grouped_groups WHERE job=? AND ordinal=?", [.text(id), .int(Int64(group.ordinal))]) == [group.phase.rawValue + ":" + group.cleanup.phase] else { throw FileOperationFailure.recoveryUncertain }
        }
        for member in record.members {
            let statement = try prepare("SELECT group_ordinal,phase FROM grouped_members WHERE job=? AND ordinal=?", [.text(id), .int(Int64(member.ordinal))])
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW, string(statement, 1) == member.progress.phase else { throw FileOperationFailure.recoveryUncertain }
            if let declaration = member.progress.declaration {
                guard sqlite3_column_type(statement, 0) == SQLITE_INTEGER, sqlite3_column_int64(statement, 0) == Int64(declaration.groupOrdinal) else { throw FileOperationFailure.recoveryUncertain }
            } else { guard sqlite3_column_type(statement, 0) == SQLITE_NULL else { throw FileOperationFailure.recoveryUncertain } }
        }
        hooks.metrics?.add(.validatedRows, groupData.count + memberData.count)
        record.head.revision += 1
        return (record, groupData, memberData, loaded.data)
    }

    internal static func failure(_ code: Int32) -> FileOperationFailure {
        switch code & 0xff {
        case SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_SCHEMA, SQLITE_CONSTRAINT: .recoveryUncertain
        case SQLITE_BUSY, SQLITE_LOCKED, SQLITE_CANTOPEN: .unavailable
        case SQLITE_READONLY, SQLITE_PERM, SQLITE_AUTH: .accessDenied
        case SQLITE_FULL: .outOfSpace
        default: .ioFailure
        }
    }
}
