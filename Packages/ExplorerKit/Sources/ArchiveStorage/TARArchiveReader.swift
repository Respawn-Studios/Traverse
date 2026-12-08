import ExplorerCore
@_spi(ArchiveProduction) import FileOperations
import Foundation

internal struct TARSourceBinding: Sendable {
    let source: URL
    let stamp: PinnedLocalFileSource.Stamp
    let witness: Data
    let compressed: TARCompressedSpoolLease?
    init(source: URL, stamp: PinnedLocalFileSource.Stamp, witness: Data,
         compressed: TARCompressedSpoolLease? = nil) {
        self.source = source; self.stamp = stamp; self.witness = witness; self.compressed = compressed
    }
}

public struct TARContentReport: Sendable {
    public let archiveBytes: UInt64
    public let tarBytes: UInt64
    public let verifiedCompression: Bool
}

/// Concrete local plain-TAR reader. All opening, positioned I/O, parsing and
/// hierarchy construction and explicit selected previews share one serial queue.
public final class TARArchiveReader: @unchecked Sendable {
    private let queue = DispatchQueue(label:"Traverse.TARDirectory",qos:.userInitiated)
    private let admission = NSLock()
    private var submitted = false
    private var drainWaiters = [CheckedContinuation<Void, Never>]()
    private let activity: FileActivityGate?, excludedRoots: [URL]
    private let compressedPool: TARCompressedPreparationPool?
    private let allowsXZTextCopy: Bool
    private let allowsXZOriginalUpdate: Bool
    private let limits: TARReadLimits
    private let previewLimits:TARTextPreviewLimits
    internal enum Stage: Sendable {
        case opened, metadata, parsed, previewing, previewPayload, previewTransform, previewFinalMetadata, previewComplete
        case checkingContents
    }
    private let probe: (@Sendable (Stage,UInt64,Int) throws -> Void)?
    public init(activity: FileActivityGate? = nil, excludedRoots: [URL] = [],
                compressedPool: TARCompressedPreparationPool? = nil, allowsXZTextCopy: Bool = false,
                allowsXZOriginalUpdate: Bool = false) {
        self.activity=activity;self.excludedRoots=excludedRoots;self.compressedPool=compressedPool
        self.allowsXZTextCopy = allowsXZTextCopy
        self.allowsXZOriginalUpdate = allowsXZOriginalUpdate
        limits = .init();previewLimits = .init();probe=nil
    }
    internal init(activity: FileActivityGate? = nil, excludedRoots: [URL] = [], limits: TARReadLimits = .init(),
                  previewLimits:TARTextPreviewLimits = .init(),
                  probe: @escaping @Sendable (Stage,UInt64,Int) throws -> Void) {
        self.activity=activity;self.excludedRoots=excludedRoots;self.compressedPool=nil
        allowsXZTextCopy = false
        allowsXZOriginalUpdate = false
        self.limits=limits;self.previewLimits=previewLimits;self.probe=probe
    }
    public func open(_ url: URL, retaining lifetime: (any Sendable)? = nil) async throws -> TARArchiveSession {
        let output=try await perform(retaining:lifetime){try self.read(url,cancellation:$0)}
        return TARArchiveSession(output.storage,binding:output.binding)
    }

    /// Read the exact archive behind a catalog without opening members as files.
    /// Plain TAR has header checksums; only a supported wrapper adds a stream check.
    public func checkContents(in session: TARArchiveSession, retaining lifetime: (any Sendable)? = nil) async throws -> TARContentReport {
        let binding = try await session.contentCheckBinding()
        return try await perform(retaining: lifetime) { [self] cancellation in
            let deadline = ProcessInfo.processInfo.systemUptime + 120
            @Sendable func check() throws {
                try cancellation.check()
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw TARArchiveFailure.limited }
            }
            try check()
            let source = try PinnedLocalFileSource(binding.source, excluding: excludedRoots)
            guard source.observed == binding.stamp else { throw TARArchiveFailure.changed }
            let bytes = UInt64(source.observed.size)
            let tarBytes: UInt64
            if let prepared = binding.compressed {
                guard prepared.original.source == source.url, prepared.original.stamp == source.observed,
                      bytes <= TARCompressedDecoder.maximumBytes,
                      prepared.decodedBytes <= TARCompressedDecoder.maximumBytes else { throw TARArchiveFailure.changed }
                try prepared.validate()
                do {
                    _ = try CompressedArchiveEncoder.verify(source.descriptor, codec: prepared.original.codec,
                        rawBytes: prepared.decodedBytes, encodedBytes: bytes, expected: prepared.digest,
                        maximumMembers: TARCompressedDecoder.maximumMembers, check: check)
                } catch TAROutputStream.Failure.limit {
                    throw TARArchiveFailure.limited
                } catch TAROutputStream.Failure.mismatch {
                    try source.validate()
                    throw TARArchiveFailure.malformed
                } catch FileOperationFailure.destinationChanged {
                    throw TARArchiveFailure.changed
                }
                try prepared.validate()
                tarBytes = prepared.decodedBytes
            } else {
                guard bytes <= 1 << 30 else { throw TARArchiveFailure.limited }
                guard try TARSourceCatalog.parse(source, limits: limits, check: check).witness == binding.witness else {
                    throw TARArchiveFailure.changed
                }
                var offset: UInt64 = 0
                while offset < bytes {
                    let count = Int(min(65_536, bytes - offset))
                    try probe?(.checkingContents, offset, count)
                    _ = try source.read(offset, count, maximum: 65_536, check: check)
                    offset += UInt64(count)
                }
                tarBytes = bytes
            }
            try check()
            try source.validate()
            return .init(archiveBytes: bytes, tarBytes: tarBytes, verifiedCompression: binding.compressed != nil)
        }
    }
    /// Explicit full-body preparation; plain `open` remains metadata-only.
    public func prepareCompressed(_ original: URL, retaining lifetime: (any Sendable)? = nil,
        publicQuarantineSource: Bool = false,
        progress: @escaping @Sendable (TARCompressedPreparationProgress) -> Void = { _ in }) async throws -> TARArchiveSession {
        try await prepareCompressed(original, retaining: lifetime,
            publicQuarantineSource: publicQuarantineSource, verifying: nil, progress: progress)
    }
    private func prepareCompressed(_ original: URL, retaining lifetime: (any Sendable)?,
        publicQuarantineSource: Bool, verifying publication: ArchiveFilePublication?,
        progress: @escaping @Sendable (TARCompressedPreparationProgress) -> Void = { _ in }) async throws -> TARArchiveSession {
        guard let compressedPool else { throw TARArchiveFailure.unsupported }
        guard admission.withLock({ if submitted { return false }; submitted = true; return true }) else {
            throw TARArchiveFailure.busy
        }
        defer { finishSubmission() }
        let prepared = try await compressedPool.prepare(original, excluding: excludedRoots,
                                                        publicQuarantineSource: publicQuarantineSource,
                                                        verifying: publication,
                                                        retaining: lifetime, progress: progress)
        if Task.isCancelled { throw TARArchiveFailure.stopped }
        return TARArchiveSession(prepared.catalog, binding: prepared.binding, allowsXZOriginalUpdate: allowsXZOriginalUpdate)
    }
    public func previewText(_ selection:TARTextPreviewSelection,retaining lifetime:(any Sendable)?=nil)async throws->TARTextPreview {
        try await perform(retaining:lifetime){cancellation in
            try TARTextPreviewReader.readChecked(selection,excluding:self.excludedRoots,limits:self.limits,
                previewLimits:self.previewLimits,check:cancellation.check,probe:self.probe){bytes,check in
                    try TARTextPreview.decode(bytes,check:check)
                }
        }
    }

    /// Uses the checked preview reader for both selections, including its
    /// retained compressed-source and metadata validation when applicable.
    public func readTextComparison(left: TARTextPreviewSelection, right: TARTextPreviewSelection,
                                   retaining lifetime: (any Sendable)? = nil) async throws -> TextComparisonDocuments {
        guard left.binding.source == right.binding.source, left.binding.stamp == right.binding.stamp,
              left.binding.witness == right.binding.witness,
              left.record.ordinal != right.record.ordinal else { throw TARTextPreviewFailure.unsupported }
        return try await perform(retaining: lifetime) { [self] cancellation in
            .init(left: try comparisonText(left, cancellation: cancellation), right: try comparisonText(right, cancellation: cancellation))
        }
    }

    @_spi(ArchiveProduction)
    public func readComparisonText(_ selection: TARTextPreviewSelection,
                                   retaining lifetime: (any Sendable)? = nil) async throws -> TextDocumentValue {
        try await perform(retaining: lifetime) { [self] cancellation in
            try withoutMaterialization { try comparisonText(selection, cancellation: cancellation) }
        }
    }

    private func comparisonText(_ selection: TARTextPreviewSelection, cancellation: Cancellation) throws -> TextDocumentValue {
        try TARTextPreviewReader.readChecked(selection, excluding: excludedRoots, limits: limits,
            previewLimits: previewLimits, check: cancellation.check, probe: probe) { bytes, check in
            _ = try TARTextPreview.decode(bytes, check: check)
            return try .original(bytes)
        }
    }

    public func openTextForEdit(_ selection: TARTextPreviewSelection,
        retaining lifetime: (any Sendable)? = nil) async throws -> TARTextEditDocument {
        try await openText(selection, access: .original, verifying: nil, retaining: lifetime)
    }
    @_spi(ArchiveProduction) public func openXZTextForCopy(_ selection: TARTextPreviewSelection,
        retaining lifetime: (any Sendable)? = nil) async throws -> TARTextEditDocument {
        try await openText(selection, access: .xzCopy, verifying: nil, retaining: lifetime)
    }
    private func openText(_ selection: TARTextPreviewSelection, access: TARTextEditDocument.Access,
        verifying publication: ArchiveFilePublication?, retaining lifetime: (any Sendable)?) async throws -> TARTextEditDocument {
        switch access {
        case .original:
            guard !selection.binding.usesXZ || allowsXZOriginalUpdate else { throw TARMemberEditFailure.unsupportedArchive }
        case .xzCopy:
            guard selection.binding.usesXZ, allowsXZTextCopy else { throw TARMemberEditFailure.unsupportedArchive }
        }
        return try await perform(retaining: lifetime) { cancellation in
            var confirmedSource: TARMutationSource?
            if selection.binding.compressed != nil {
                let source = try TARMutationSource(selection.binding, check: cancellation.check)
                if let publication {
                    try publication.requireIdentity(of: source.original.descriptor, at: source.original.url)
                    confirmedSource = source
                }
            }
            let value = try TARTextPreviewReader.readChecked(selection, excluding: self.excludedRoots,
                limits: self.limits, previewLimits: self.previewLimits,
                check: cancellation.check, probe: self.probe) { bytes, check in
                try check()
                return try TARTextEditDocument(selection: selection, bytes: bytes, access: access)
            }
            if let publication, let confirmedSource {
                try confirmedSource.validate()
                try publication.requireIdentity(of: confirmedSource.original.descriptor, at: confirmedSource.original.url)
            }
            return value
        }
    }
    public func reopenTextForEdit(_ previous: TARTextEditDocument, at archive: URL? = nil,
        expecting contents: TextDocumentValue? = nil,
        retaining lifetime: (any Sendable)? = nil) async throws -> TARTextEditDocument {
        try await reopenTextForEdit(previous, at: archive, expecting: contents, verifying: nil, retaining: lifetime)
    }
    @_spi(ArchiveProduction) public func reopenTextForEdit(_ previous: TARTextEditDocument, at archive: URL?,
        expecting contents: TextDocumentValue?, verifying publication: ArchiveFilePublication?,
        retaining lifetime: (any Sendable)?) async throws -> TARTextEditDocument {
        let url = archive ?? previous.archiveURL
        let needsPublication = previous.access == .xzCopy && archive != nil
        guard needsPublication == (publication != nil),
              publication.map({ $0.destination.path.utf8.elementsEqual(url.path.utf8)
                  && $0.source.path.utf8.elementsEqual(previous.archiveURL.path.utf8) }) ?? true else {
            throw TARArchiveFailure.invalidSelection
        }
        let compressed = previous.selection.binding.compressed != nil
        guard (compressed ? TARCompressedCodec.filename(url.lastPathComponent) == previous.selection.binding.compressed?.original.codec
            : url.pathExtension.lowercased() == "tar"),
              url == previous.archiveURL || (contents != nil
                && url.deletingLastPathComponent() == previous.archiveURL.deletingLastPathComponent()) else {
            throw TARArchiveFailure.invalidSelection
        }
        if compressed {
            // A user-requested Save/Reload may prepare the new generation. Tab
            // restoration and ordinary metadata browsing still never decode.
            let session = try await prepareCompressed(url, retaining: lifetime,
                publicQuarantineSource: previous.selection.binding.compressed?.original.security.publicWitness != nil,
                verifying: publication)
            let selected: TARTextPreviewSelection
            do { selected = try await session.selectionForTextPreview(atPath: previous.archivePath) }
            catch { await session.close(); throw error }
            await session.close()
            let document = try await openText(selected, access: previous.access, verifying: publication, retaining: lifetime)
            guard contents == nil || document.contents.encoded == contents?.encoded else { throw TARArchiveFailure.changed }
            return document
        }
        return try await perform(retaining: lifetime) { cancellation in
            let output = try self.read(url, cancellation: cancellation)
            var index = 0
            for part in previous.archivePath.split(separator: "/") {
                try cancellation.check()
                guard let next = output.storage.nodes[index].children.first(where: {
                    output.storage.nodes[$0].name.utf8.elementsEqual(part.utf8)
                }) else { throw TARArchiveFailure.changed }
                index = next
            }
            guard let record = output.storage.nodes[index].record, record.kind == .file else {
                throw TARArchiveFailure.changed
            }
            let selection = TARTextPreviewSelection(binding: output.binding, record: record)
            let document = try TARTextPreviewReader.readChecked(selection, excluding: self.excludedRoots,
                limits: self.limits, previewLimits: self.previewLimits,
                check: cancellation.check, probe: self.probe) { bytes, check in
                try check(); return try TARTextEditDocument(selection: selection, bytes: bytes)
            }
            guard contents == nil || document.contents.encoded == contents?.encoded else { throw TARArchiveFailure.changed }
            return document
        }
    }
    public func previewBytes(_ selection:TARTextPreviewSelection,retaining lifetime:(any Sendable)?=nil)async throws->TARBytePreview {
        try await perform(retaining:lifetime){cancellation in
            try TARTextPreviewReader.readChecked(selection,excluding:self.excludedRoots,limits:self.limits,
                previewLimits:self.previewLimits,check:cancellation.check,probe:self.probe){bytes,check in
                    .init(hexadecimalText:try TARBytePreview.render(bytes,check:check),byteCount:UInt64(bytes.count))
                }
        }
    }
    public func previewImage(_ selection: TARTextPreviewSelection,
        retaining lifetime: (any Sendable)? = nil) async throws -> ArchiveImagePreview {
        guard ArchiveImagePreview.supportsFilename(selection.displayName) else { throw ArchiveImagePreviewFailure.invalidImage }
        return try await perform(retaining: lifetime) { [self] cancellation in
            try TARTextPreviewReader.readChecked(selection, excluding: excludedRoots, limits: limits,
                previewLimits: .image, check: cancellation.check, probe: probe) { bytes, check in
                    try ArchiveImagePreview.decode(bytes, filename: selection.displayName, check: check)
                }
        }
    }
    /// Bounded raw member read (up to 24 MiB) for native Quick Look staging.
    public func readBoundedMemberBytes(_ selection: TARTextPreviewSelection,
        retaining lifetime: (any Sendable)? = nil) async throws -> Data {
        try await perform(retaining: lifetime) { [self] cancellation in
            try TARTextPreviewReader.readChecked(selection, excluding: excludedRoots, limits: limits,
                previewLimits: .quickLook, check: cancellation.check, probe: probe) { bytes, check in
                    try check()
                    return bytes
                }
        }
    }
    private func perform<Value:Sendable>(retaining lifetime:(any Sendable)?,
        body:@escaping @Sendable(Cancellation)throws->Value)async throws->Value {
        guard admission.withLock({ if submitted { return false };submitted=true;return true })else{throw TARArchiveFailure.busy}
        let cancellation=Cancellation()
        let output: Value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    let result: Result<Value,Error> = Result {
                        defer { withExtendedLifetime(lifetime){} }
                        try cancellation.check()
                        let lease=try activity?.begin();defer{withExtendedLifetime(lease){}}
                        do{return try body(cancellation)}catch let error as ZIPArchiveFailure{throw Self.failure(error)}
                    }
                    finishSubmission();continuation.resume(with:result)
                }
            }
        } onCancel:{ cancellation.cancel() }
        try cancellation.check()
        return output
    }
    public func drain() async {
        await withCheckedContinuation { continuation in
            let immediate = admission.withLock { () -> Bool in
                if submitted { drainWaiters.append(continuation); return false }
                return true
            }
            if immediate { continuation.resume() }
        }
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
    private func finishSubmission() {
        let waiters = admission.withLock { () -> [CheckedContinuation<Void, Never>] in
            submitted = false
            let current = drainWaiters; drainWaiters.removeAll()
            return current
        }
        waiters.forEach { $0.resume() }
    }
    private struct Output: Sendable { let storage: TARCatalogStorage;let binding:TARSourceBinding }
    private func read(_ url:URL,cancellation:Cancellation)throws->Output {
        let started=ProcessInfo.processInfo.systemUptime
        func check()throws{
            try cancellation.check()
            guard ProcessInfo.processInfo.systemUptime-started<limits.seconds else{throw TARArchiveFailure.limited}
        }
        do {
            try check();let source=try PinnedLocalFileSource(url,excluding:excludedRoots)
            try probe?(.opened,0,0);try check()
            let storage=try TARSourceCatalog.read(source,limits:limits,check:check,didRead:{try self.probe?(.metadata,$0,$1)})
            try probe?(.parsed,0,0);try check();try source.validate()
            return .init(storage:storage,binding:.init(source:source.url,stamp:source.observed,witness:storage.witness))
        } catch let error as ZIPArchiveFailure {
            throw Self.failure(error)
        }
    }
    private static func failure(_ error:ZIPArchiveFailure)->TARArchiveFailure {
            switch error {
            case .changed:return .changed
            case .stopped:return .stopped
            case .unsupported:return .unsupported
            case .limited:return .limited
            case .malformed:return .malformed
            default:return .unavailable
            }
    }
    private final class Cancellation: @unchecked Sendable {
        private let lock=NSLock();private var cancelled=false
        func cancel(){lock.withLock{cancelled=true}}
        func check()throws{if lock.withLock({cancelled}){throw TARArchiveFailure.stopped}}
    }
}
