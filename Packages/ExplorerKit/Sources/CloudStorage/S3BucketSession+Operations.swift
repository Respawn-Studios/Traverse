import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
import ExplorerCore
import FileOperations
import Foundation

/// The same signed route may reopen in its original tab. The key secret and

extension S3BucketSession {
    /// Recheck an existing editor's captured bytes and validator at the point
    /// of choosing the R2 original-save action.
    public func readR2OriginalTextDraft(matching editor: S3EditorDraft, in expected: S3BucketPage) async throws
        -> R2OriginalTextDraft {
        let (_, item) = try checkedDraft(editor, in: expected)
        let draft = try await readR2OriginalTextDraft(item, in: expected)
        guard let key = editor.item.key, draft.key == Data(key.utf8), draft.observed.tag == editor.version.tag,
              Int64(draft.contents.encoded.count) == editor.version.size, draft.contents.encoded == editor.contents.encoded
        else { throw R2OriginalTextSaveFailure.changed }
        return draft
    }

    public func readR2OriginalTextDraft(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> R2OriginalTextDraft {
        let (client, page, account) = try r2OriginalTextPage(expected)
        guard client.permitsR2OriginalTextSave, !page.isIncomplete else { throw R2OriginalTextSaveFailure.unavailable }
        let (_, selected) = try checkedObject(item, in: page)
        let key = try client.r2OriginalTextKey(selected, in: page)
        let observed = try await run {
            guard let sample = try await client.readR2OriginalText(key, matching: selected.tag),
                  Int64(sample.contents.encoded.count) == selected.byteCount else { throw R2OriginalTextSaveFailure.changed }
            return sample
        }
        _ = try r2OriginalTextPage(page)
        return .init(name: selected.name, account: account, page: page.id, item: selected.id,
                     key: Data(key.utf8), observed: observed)
    }

    public func saveR2OriginalText(_ contents: TextDocumentValue, from draft: R2OriginalTextDraft, in expected: S3BucketPage,
        history: R2OriginalTextSaveHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> R2OriginalTextSaveOutcome {
        let (client, page, account) = try r2OriginalTextPage(expected)
        guard client.permitsR2OriginalTextSave, !page.isIncomplete else { throw R2OriginalTextSaveFailure.unavailable }
        guard draft.account == account, draft.page == page.id,
              let selected = page.items.first(where: { $0.id == draft.item }),
              Data(try client.r2OriginalTextKey(selected, in: page).utf8) == draft.key else { throw R2OriginalTextSaveFailure.changed }
        guard contents.format.encoding == .utf8, contents.format.bom == draft.contents.format.bom,
              contents.encoded.count <= Self.maximumTextBytes,
              let reread = try? TextDocumentValue.original(contents.encoded), reread.format.bom == contents.format.bom,
              reread.text.utf8.elementsEqual(contents.text.utf8) else { throw S3Failure.invalidDraft }
        guard contents.encoded != draft.contents.encoded else { throw R2OriginalTextSaveFailure.unchanged }

        return try await run(deliveringSettlement: true) {
            guard await current() else { throw R2OriginalTextSaveFailure.changed }
            try Task.checkCancellation()
            let key = String(decoding: draft.key, as: UTF8.self)
            guard let before = try await client.readR2OriginalText(key, matching: draft.observed.tag), before == draft.observed,
                  await current() else { throw R2OriginalTextSaveFailure.changed }
            try Task.checkCancellation()
            let original = before.contents.encoded
            let intent = R2OriginalTextSaveIntent(version: 1, id: UUID(), account: account,
                root: client.target.root.map { Data($0.utf8) }, parent: page.folder.components.map { Data($0.utf8) },
                name: Data(selected.name.utf8), originalTag: before.tag.value, originalMetadata: before.metadata,
                original: original, originalDigest: R2OriginalTextSaveIntent.digest(original),
                submittedSize: contents.encoded.count, submittedDigest: R2OriginalTextSaveIntent.digest(contents.encoded))
            let held = try await history.add(intent)
            defer { withExtendedLifetime(held) {} }
            let review = R2OriginalTextSaveReview(intent: held.intent)
            let request: URLRequest
            do {
                guard try await client.readR2OriginalText(key, matching: before.tag) == before else {
                    return .notSubmitted(review)
                }
                try await history.revalidate(held)
                guard await current() else { return .notSubmitted(review) }
                request = try client.makeR2OriginalTextPut(held.intent, bytes: contents.encoded)
                try Task.checkCancellation()
            } catch { return .notSubmitted(review) }

            // One application submission. Once this boundary is crossed, even a
            // lost or cancelled reply leaves a reviewable before-image.
            do {
                let reply = try await client.send(request, 0, nil, .ordinary)
                try Task.checkCancellation()
                if reply.status == 412 { return .sawPreconditionFailure(review) }
                guard reply.status == 200, reply.body.isEmpty,
                      let tag = reply.headers["ETag"].flatMap(R2OriginalTextObservation.strongTag),
                      let observed = try await client.readR2OriginalText(key, matching: tag),
                      held.intent.matchesSubmission(observed) else { return .needsReview(review) }
                try await history.revalidate(held)
                let archived = try? await history.archive(held, verified: observed, in: page.folder)
                return .verified(archived ?? review)
            } catch { return .needsReview(review) }
        }
    }

    public func rebindR2OriginalTextDraft(_ receipt: R2OriginalTextSaveReview, in expected: S3BucketPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> S3EditorDraft {
        let (client, page, account) = try r2OriginalTextPage(expected)
        guard client.permitsR2OriginalTextSave, !page.isIncomplete, account == receipt.intent.account,
              let continuation = receipt.continuation, continuation.folder == page.folder else { throw R2OriginalTextSaveFailure.changed }
        let observed = continuation.observed
        let size = Int64(observed.contents.encoded.count)
        guard let row = page.items.first(where: {
            $0.key?.utf8.elementsEqual(receipt.intent.key.utf8) == true && $0.tag == observed.tag && $0.byteCount == size
        }), try client.r2OriginalTextKey(row, in: page).utf8.elementsEqual(receipt.intent.key.utf8)
        else { throw R2OriginalTextSaveFailure.changed }
        let (_, item) = try checkedObject(row, in: page)
        try await run {
            guard await current(), try await client.readR2OriginalText(receipt.intent.key, matching: observed.tag) == observed,
                  await current() else { throw R2OriginalTextSaveFailure.changed }
        }
        _ = try checkedObject(item, in: page)
        let version = S3BucketClient.ObjectVersion(tag: observed.tag, size: size, version: nil)
        return .init(contents: observed.contents, item: item, version: version, folder: page.folder, account: page.reconnectIdentity)
    }

    public func pendingR2OriginalTextSaves(in expected: S3BucketPage,
                                          history: R2OriginalTextSaveHistory) async throws -> [R2OriginalTextSaveReview] {
        try await r2OriginalTextSaveActivity(in: expected, history: history).entries
    }

    public func r2OriginalTextSaveActivity(in expected: S3BucketPage,
                                           history: R2OriginalTextSaveHistory) async throws -> R2OriginalTextSaveActivity {
        let (client, page, account) = try r2OriginalTextPage(expected)
        let activity = try await history.activity(account: account)
        _ = try r2OriginalTextPage(page)
        return .init(entries: activity.entries.filter { $0.intent.visible(from: client.target.root, under: page.folder.components) },
                     verifiedBackupsUnavailable: activity.verifiedBackupsUnavailable)
    }

    public func checkR2OriginalTextSave(_ review: R2OriginalTextSaveReview, in expected: S3BucketPage,
                                       history: R2OriginalTextSaveHistory) async throws -> R2OriginalTextSaveStatus {
        let (client, page, account) = try r2OriginalTextPage(expected)
        guard review.intent.account == account, review.intent.visible(from: client.target.root, under: page.folder.components)
        else { throw R2OriginalTextSaveFailure.changed }
        return try await run {
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            let status: R2OriginalTextSaveStatus
            do {
                if let result = try await client.readR2OriginalText(held.intent.key) {
                    if held.intent.matchesSubmission(result) { status = .matchingSubmission }
                    else if held.intent.matchesOriginal(result) { status = .matchingOriginal }
                    else { status = .differentObject }
                } else { status = .missingObject }
            } catch R2OriginalTextSaveFailure.unsupportedMetadata { status = .differentObject }
            try await history.revalidate(held)
            return status
        }
    }

    /// Release only the selected local before-image after explicit review.
    /// This makes no request to R2 and does not settle an uncertain submission.
    public func retireR2OriginalTextSaveBackup(_ review: R2OriginalTextSaveReview, in expected: S3BucketPage,
        history: R2OriginalTextSaveHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        let (client, page, account) = try r2OriginalTextPage(expected)
        guard review.intent.account == account, review.intent.visible(from: client.target.root, under: page.folder.components)
        else { throw R2OriginalTextSaveFailure.changed }
        try await run(deliveringSettlement: true) {
            guard await current() else { throw R2OriginalTextSaveFailure.changed }
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            guard await current() else { throw R2OriginalTextSaveFailure.changed }
            try await history.retire(held)
        }
    }

    func r2OriginalTextPage(_ expected: S3BucketPage) throws -> (S3BucketClient, S3BucketPage, Data) {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id else { throw R2OriginalTextSaveFailure.changed }
        guard allowsR2OriginalTextSave, page.folder.nameSearch == nil, let account = client.r2OriginalTextAccount
        else { throw R2OriginalTextSaveFailure.unavailable }
        return (client, page, account)
    }
}


extension S3BucketSession {
    /// A project in a manual Scaleway session is explicit for both reads and writes.
    public func connectScaleway(to target: S3BucketTarget, using access: S3AccessKey, projectID: UUID,
                                permittingFileCreation: Bool = false, matching expected: S3ReconnectIdentity? = nil)
        async throws -> S3BucketPage {
        guard client == nil, page == nil else { throw S3Failure.changed }
        guard target.service == .scaleway, !permittingFileCreation || allowsScalewaySingleFileCreation
        else { throw S3Failure.uploadUnavailable }
        let project = ScalewayProjectScope(id: projectID, permitsFileCreation: permittingFileCreation)
        let connected = S3BucketClient(target: target, access: access, permitsNewObjects: false,
            allowsArchiveRestoreRequests: false, send: send, receive: receive,
            scalewayProject: project)
        if let expected {
            guard expected.scalewayProjectID == projectID, target == expected.target,
                  target.firstPrefix.utf8.elementsEqual(expected.target.firstPrefix.utf8), !permittingFileCreation
            else { throw S3Failure.changed }
            guard expected.permitsReadOnlyScalewayReconnect(to: connected.reconnectIdentity)
            else { throw S3Failure.reconnectKeyChanged }
        }
        let first = try await run {
            try await connected.checkScalewayProjectAccess()
            return try await connected.list(connected.root)
        }
        client = connected
        page = first
        return first
    }

    func uploadScalewayLocalFiles(_ sources: [S3UploadSource], in expected: S3BucketPage, excluding roots: [URL],
                                          history: S3UploadHistory,
                                          confirming current: @escaping @MainActor @Sendable () -> Bool,
                                          reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> CloudUploadGroupReport {
        let (client, page, binding) = try checkedScalewayUploadPage(expected)
        guard allowsScalewaySingleFileCreation, page.canUploadScalewayFile else { throw S3Failure.uploadUnavailable }
        let files = sources.map { CloudUploadGroup.File(name: $0.name, bytes: $0.byteCount, source: $0) }
        guard files.allSatisfy({ $0.bytes > 0 }),
              CloudUploadGroup.valid(files, acceptsName: S3UploadIntent.acceptsName, matches: S3UploadIntent.namesMatch)
        else { throw S3Failure.invalidUploadGroup }
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw S3Failure.changed }
            let listed = try await client.list(page.folder)
            return await CloudUploadGroup.perform(files, checkingSlot: { file in
                guard await current() else { throw CancellationError() }
                try client.requireScalewayVacancy(file.name, in: page)
                try client.requireScalewayVacancy(file.name, in: listed)
                try await file.source.validate(excluding: roots)
            }, reporting: progress, writing: { file in
                guard await current() else { throw CancellationError() }
                let outcome = try await Self.publishCheckedScalewayCopy(named: file.name, in: listed, client: client,
                    binding: binding, byteCount: file.bytes, history: history, confirming: current, loading: {
                        try await file.source.read(excluding: roots)
                    }, rechecking: { bytes in
                        guard try await file.source.read(excluding: roots) == bytes else { throw S3Failure.localUploadChanged }
                    })
                return try outcome.groupOutcome()
            }, message: { ($0 as? S3Failure ?? .unavailable).userMessage })
        }
    }

    public func uploadScalewayFile(_ source: S3UploadSource, named name: String, in expected: S3BucketPage,
                                   excluding roots: [URL], history: S3UploadHistory,
                                   confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        try await publishScalewayCopy(named: name, in: expected, byteCount: source.byteCount, history: history,
            confirming: current, loading: { try await source.read(excluding: roots) }, rechecking: { bytes in
                guard try await source.read(excluding: roots) == bytes else { throw S3Failure.localUploadChanged }
            })
    }

    func publishScalewayCopy(named name: String, in expected: S3BucketPage, byteCount: Int, emptyItem: S3EmptyItemKind? = nil,
        history: S3UploadHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool, loading load: @escaping @Sendable () async throws -> Data,
        rechecking recheck: @escaping @Sendable (Data) async throws -> Void) async throws -> S3UploadOutcome {
        let (client, page, binding) = try checkedScalewayUploadPage(expected)
        guard allowsScalewaySingleFileCreation, page.canUploadScalewayFile else { throw S3Failure.uploadUnavailable }
        guard emptyItem == .textFile && byteCount == 0
            || emptyItem == nil && (1...Self.maximumScalewayUploadBytes).contains(byteCount)
        else { throw S3Failure.localUploadUnavailable }
        return try await run(deliveringSettlement: true) {
            try await Self.publishCheckedScalewayCopy(named: name, in: page, client: client, binding: binding,
                byteCount: byteCount, emptyItem: emptyItem, history: history, confirming: current, loading: load, rechecking: recheck)
        }
    }

    static func publishCheckedScalewayCopy(named name: String, in page: S3BucketPage, client: S3BucketClient,
        binding: Data, byteCount: Int, emptyItem: S3EmptyItemKind? = nil, history: S3UploadHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool, loading load: @escaping @Sendable () async throws -> Data,
        rechecking recheck: @escaping @Sendable (Data) async throws -> Void) async throws -> S3UploadOutcome {
        try client.requireScalewayVacancy(name, in: page)
        guard await current() else { throw S3Failure.changed }
        try await client.requireScalewayVacancy(name, in: client.list(page.folder))
        let bytes = try await load()
        guard bytes.count == byteCount else { throw S3Failure.localUploadChanged }
        let intent = NewObjectPayload.upload(bytes).intent(named: name, in: page.folder, boundTo: binding, emptyItem: emptyItem)
        let record = try await history.add(intent)
        defer { withExtendedLifetime(record) {} }
        let prepared: S3BucketClient.PreparedScalewayUpload
        do {
            try await client.requireScalewayVacancy(name, in: client.list(page.folder))
            try await client.requireScalewayProjectBucket()
            try await client.requireScalewayVersioning()
            try await recheck(bytes)
            prepared = try client.prepareScalewayUpload(intent, bytes: bytes)
            try await history.revalidate(record)
            guard await current() else { throw S3Failure.changed }
            try Task.checkCancellation()
        } catch {
            guard await Self.retire(record, from: history) else { return .stoppedWithLocalRecord }
            throw error
        }
        // After submission, retain a private receipt when the result cannot be verified.
        let outcome: S3UploadOutcome
        do { outcome = try await client.submitScalewayUpload(prepared) }
        catch { return .needsReview }
        switch outcome {
        case .created:
            return await Self.retire(record, from: history) ? .created : .createdWithLocalRecord
        case .nameInUse:
            return await Self.retire(record, from: history) ? .nameInUse : .stoppedWithLocalRecord
        default: return outcome
        }
    }

    public func pendingScalewayUploads(in expected: S3BucketPage, history: S3UploadHistory) async throws -> [S3UploadReview] {
        let (_, page, binding) = try checkedScalewayUploadPage(expected)
        let entries = try await history.pending(account: binding)
        _ = try checkedScalewayUploadPage(expected)
        return entries.filter { $0.intent.isVisible(in: page.folder) }
    }

    public func checkScalewayUpload(_ item: S3UploadReview, in expected: S3BucketPage,
                                    history: S3UploadHistory) async throws -> S3UploadStatus {
        let (client, page, binding) = try checkedScalewayUploadPage(expected)
        guard item.intent.account == binding, item.intent.isVisible(in: page.folder) else { throw S3Failure.changed }
        return try await run {
            let record = try await history.reserve(item)
            defer { withExtendedLifetime(record) {} }
            try await client.requireScalewayProjectBucket()
            return try await client.checkScalewayUpload(item.intent)
        }
    }

    public func clearScalewayUpload(_ item: S3UploadReview, in expected: S3BucketPage, history: S3UploadHistory) async throws {
        let (_, page, binding) = try checkedScalewayUploadPage(expected)
        guard item.intent.account == binding, item.intent.isVisible(in: page.folder) else { throw S3Failure.changed }
        try await run {
            let record = try await history.reserve(item)
            try Task.checkCancellation()
            try await history.retire(record)
        }
    }

    func checkedScalewayUploadPage(_ expected: S3BucketPage) throws -> (S3BucketClient, S3BucketPage, Data) {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard page.canReviewScalewayUploads, let binding = client.scalewayUploadBinding else { throw S3Failure.uploadUnavailable }
        return (client, page, binding)
    }
}


extension S3BucketSession {
    #if DEBUG
    func checkAWSOriginalTextBucketForVerification(in expected: S3BucketPage) async throws -> String {
        guard let client, page?.id == expected.id else { throw S3Failure.changed }
        let owner = try await run { try await client.checkAWSOriginalTextBucket() }
        guard page?.id == expected.id else { throw S3Failure.changed }
        return owner
    }
    #endif

    /// Observes whether the two reviewed versions fit the plain-text promotion contract.
    /// A successful observation grants no mutation authority.
    public func checkEarlierTextPromotionEligibility(_ id: UUID, from history: S3VersionHistory, in expected: S3BucketPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        let (client, key, earlier) = try earlierTextSelection(id, from: history, in: expected)
        _ = try await run {
            try await client.inspectEarlierTextPair(key, before: history.current, earlier: earlier, confirming: current)
        }
        _ = try checkedVersion(id, from: history, in: expected)
    }

    public func prepareEarlierTextPromotion(_ id: UUID, from history: S3VersionHistory, in expected: S3BucketPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3EarlierTextPromotionPlan {
        let (client, key, earlier) = try earlierTextSelection(id, from: history, in: expected)
        guard allowsAWSVersionPromotion, client.permitsAWSVersionPromotion, history.canOfferEarlierTextPromotion(id),
              let account = client.earlierTextPromotionAccount else { throw S3EarlierTextPromotionFailure.unavailable }
        offeredEarlierTextPromotion = nil
        let intent = try await run {
            let checked = try await client.inspectEarlierTextPair(key, before: history.current, earlier: earlier, confirming: current)
            try await client.requirePromotionRetention(key, earlier: earlier, before: history.current, latest: history.current)
            guard await current(), let beforeID = history.current.version, let earlierID = earlier.version
            else { throw S3EarlierTextPromotionFailure.changed }
            let intent = try S3EarlierTextPromotionIntent(version: 1, id: UUID(), account: account,
                root: client.target.root.map { Data($0.utf8) }, parent: expected.folder.components.map { Data($0.utf8) },
                name: Data(history.item.name.utf8),
                before: .init(id: beforeID, tag: history.current.tag.value, bytes: checked.previous),
                source: .init(id: earlierID, tag: earlier.tag.value, bytes: checked.earlier), owner: checked.owner, mime: checked.mime,
                backup: checked.previous)
            try intent.validate()
            return intent
        }
        _ = try checkedVersion(id, from: history, in: expected)
        offeredEarlierTextPromotion = intent.id
        return .init(history: history, selection: id, page: expected.id, intent: intent)
    }

    public func promoteEarlierTextVersion(_ plan: S3EarlierTextPromotionPlan, in expected: S3BucketPage,
        history: S3EarlierTextPromotionHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> S3EarlierTextPromotionOutcome {
        let (client, key, earlier) = try earlierTextSelection(plan.selection, from: plan.history, in: expected)
        let intent = plan.intent
        guard allowsAWSVersionPromotion, client.permitsAWSVersionPromotion, client.earlierTextPromotionAccount == intent.account,
              plan.page == expected.id, offeredEarlierTextPromotion == intent.id, key.utf8.elementsEqual(intent.key.utf8)
        else { throw S3EarlierTextPromotionFailure.changed }
        offeredEarlierTextPromotion = nil
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw S3EarlierTextPromotionFailure.changed }
            try Task.checkCancellation()
            let held = try await history.add(intent)
            defer { withExtendedLifetime(held) {} }
            let review = S3EarlierTextPromotionReview(intent: held.intent)
            let request: URLRequest
            do {
                let checked = try await client.inspectEarlierTextPair(key, before: plan.history.current, earlier: earlier, confirming: current)
                guard checked.previous == held.intent.backup, held.intent.source.matches(checked.earlier),
                      checked.owner == held.intent.owner, checked.mime == held.intent.mime else { return .notSubmitted(review) }
                try await client.requirePromotionRetention(key, earlier: earlier, before: plan.history.current, latest: plan.history.current)
                guard await current(), try await client.currentPromotionVersion(key, matching: plan.history.current.tag) == plan.history.current
                else { return .notSubmitted(review) }
                request = try client.makeEarlierTextPromotion(held.intent)
                try await history.revalidate(held)
                guard await current() else { return .notSubmitted(review) }
                try Task.checkCancellation()
            } catch { return .notSubmitted(review) }

            // One application submission. Once sent, any uncertainty keeps
            // the before-image and never triggers another write.
            do {
                let response = try await client.send(request, S3EarlierTextPromotionEligibility.xmlLimit, nil, .ordinary)
                try Task.checkCancellation()
                if response.status == 412 { return .sawPreconditionFailure(review) }
                guard response.headers["x-amz-copy-source-version-id"] == held.intent.source.id,
                      let newID = response.headers["x-amz-version-id"], S3EarlierTextPromotionVersion.numbered(newID),
                      newID != held.intent.before.id, newID != held.intent.source.id,
                      try S3EarlierTextPromotionEligibility.copyTag(response).value == held.intent.source.tag,
                      try await client.verifyEarlierTextPromotion(held.intent, requiring: newID) == .matchingCurrentVersion(newID)
                else { return .needsReview(review) }
                try await history.revalidate(held)
                return .verified(review, versionID: newID)
            } catch { return .needsReview(review) }
        }
    }

    public func pendingEarlierTextPromotions(in expected: S3BucketPage, history: S3EarlierTextPromotionHistory) async throws
        -> [S3EarlierTextPromotionReview] {
        try await earlierTextPromotionActivity(in: expected, history: history).entries
    }

    public func earlierTextPromotionActivity(in expected: S3BucketPage, history: S3EarlierTextPromotionHistory) async throws
        -> S3EarlierTextPromotionActivity {
        let (client, page, account) = try earlierTextActivityPage(expected)
        let report = try await history.activity(account: account)
        _ = try earlierTextActivityPage(page)
        return .init(entries: report.entries.filter { $0.intent.visible(from: client.target.root, under: page.folder.components) },
                     isAtCapacity: report.isAtCapacity)
    }

    public func clearEarlierTextPromotionBackup(_ review: S3EarlierTextPromotionReview, in expected: S3BucketPage,
        history: S3EarlierTextPromotionHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        let (client, page, account) = try earlierTextActivityPage(expected)
        guard review.intent.account == account, review.intent.visible(from: client.target.root, under: page.folder.components)
        else { throw S3EarlierTextPromotionFailure.changed }
        try await run(deliveringSettlement: true) {
            let held = try await history.reserve(review)
            guard await current() else { throw S3EarlierTextPromotionFailure.changed }
            try await history.retire(held)
        }
    }

    public func checkEarlierTextPromotion(_ review: S3EarlierTextPromotionReview, in expected: S3BucketPage,
                                          history: S3EarlierTextPromotionHistory) async throws -> S3EarlierTextPromotionStatus {
        let (client, page, account) = try earlierTextActivityPage(expected)
        guard review.intent.account == account, review.intent.visible(from: client.target.root, under: page.folder.components)
        else { throw S3EarlierTextPromotionFailure.changed }
        return try await run {
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            let status: S3EarlierTextPromotionStatus
            do { status = try await client.verifyEarlierTextPromotion(held.intent) }
            catch is CancellationError { throw CancellationError() }
            catch { status = .needsReview }
            try await history.revalidate(held)
            return status
        }
    }

    public func readEarlierTextPromotionBackup(_ review: S3EarlierTextPromotionReview, in expected: S3BucketPage,
                                               history: S3EarlierTextPromotionHistory) async throws -> TextDocumentValue {
        let (client, page, account) = try earlierTextActivityPage(expected)
        guard review.intent.account == account, review.intent.visible(from: client.target.root, under: page.folder.components)
        else { throw S3EarlierTextPromotionFailure.changed }
        let held = try await history.reserve(review)
        defer { withExtendedLifetime(held) {} }
        try await history.revalidate(held)
        _ = try earlierTextActivityPage(page)
        return try TextDocumentValue.original(held.intent.backup)
    }

    func earlierTextActivityPage(_ expected: S3BucketPage) throws -> (S3BucketClient, S3BucketPage, Data) {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id, page.folder.connectionID == expected.folder.connectionID
        else { throw S3EarlierTextPromotionFailure.changed }
        guard page.folder.nameSearch == nil, let account = client.earlierTextPromotionAccount
        else { throw S3EarlierTextPromotionFailure.unavailable }
        return (client, page, account)
    }

    func earlierTextSelection(_ id: UUID, from history: S3VersionHistory, in expected: S3BucketPage) throws
        -> (S3BucketClient, String, S3BucketClient.ObjectVersion) {
        let (client, earlier) = try checkedVersion(id, from: history, in: expected)
        guard client.target.service == .amazon, client.target.expectedBucketOwner != nil,
              expected.folder.nameSearch == nil, !expected.isIncomplete, !history.isIncomplete,
              history.currentStorageClass == .standard,
              history.entries.first(where: { $0.id == id })?.storageClass == .standard,
              let oldID = history.current.version, let earlierID = earlier.version,
              oldID != "null", earlierID != "null", oldID != earlierID, history.current.tag != earlier.tag,
              (0...Int64(Self.maximumTextBytes)).contains(history.current.size),
              (0...Int64(Self.maximumTextBytes)).contains(earlier.size),
              let key = history.item.key,
              key.utf8.elementsEqual((S3BucketTarget.prefix(client.target.root + expected.folder.components) + history.item.name).utf8)
        else { throw S3EarlierTextPromotionFailure.unavailable }
        return (client, key, earlier)
    }
}


extension S3BucketSession {
    public func readAWSOriginalTextDraft(matching draft: S3EditorDraft, in expected: S3BucketPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3AWSOriginalTextDraft {
        let (client, item) = try checkedDraft(draft, in: expected)
        guard allowsAWSOriginalTextSave, client.permitsAWSOriginalTextSave, !expected.isIncomplete,
              expected.folder.nameSearch == nil, let key = item.key, let account = client.awsOriginalTextAccount,
              let versionID = draft.version.version, draft.contents.format.encoding == .utf8
        else { throw S3AWSOriginalTextSaveFailure.unavailable }
        let previous = try S3EarlierTextPromotionVersion(id: versionID, tag: draft.version.tag.value, bytes: draft.contents.encoded)
        let checked = try await run {
            try await client.observeAWSOriginalText(key, before: draft.version, bytes: draft.contents.encoded, confirming: current)
        }
        _ = try checkedDraft(draft, in: expected)
        return .init(origin: draft, page: expected.id, account: account, key: Data(key.utf8), owner: checked.owner,
                     mime: checked.mime, previous: previous, previousMarker: checked.marker, priorVersions: checked.versions)
    }

    public func saveAWSOriginalText(_ contents: TextDocumentValue, from draft: S3AWSOriginalTextDraft, in expected: S3BucketPage,
        history: S3AWSOriginalTextSaveHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> S3AWSOriginalTextSaveOutcome {
        let (client, item) = try checkedDraft(draft.origin, in: expected)
        guard client.permitsAWSOriginalTextSave, allowsAWSOriginalTextSave, expected.id == draft.page, !expected.isIncomplete,
              expected.folder.nameSearch == nil, client.awsOriginalTextAccount == draft.account,
              let bucketBinding = client.awsOriginalTextBucketBinding, let key = item.key, Data(key.utf8) == draft.key,
              contents.format.encoding == .utf8,
              contents.encoded.count <= Self.maximumTextBytes else { throw S3AWSOriginalTextSaveFailure.changed }
        let original = draft.origin.contents.encoded, desired = contents.encoded
        guard desired != original else { throw S3AWSOriginalTextSaveFailure.unchanged }
        let intent = S3AWSOriginalTextSaveIntent(version: 1, id: UUID(), account: draft.account,
            bucketBinding: bucketBinding, root: client.target.root.map { Data($0.utf8) },
            parent: expected.folder.components.map { Data($0.utf8) }, name: Data(item.name.utf8), previous: draft.previous,
            previousMarker: draft.previousMarker, priorVersions: draft.priorVersions, owner: draft.owner, mime: draft.mime, original: original,
            submittedBytes: desired.count, submittedDigest: S3EarlierTextPromotionVersion.sha256(desired),
            submittedTag: S3EarlierTextPromotionVersion.dataTag(desired))
        try intent.validate()
        guard intent.key.utf8.elementsEqual(key.utf8) else { throw S3AWSOriginalTextSaveFailure.changed }
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw S3AWSOriginalTextSaveFailure.changed }
            let held = try await history.add(intent)
            defer { withExtendedLifetime(held) {} }
            let request: URLRequest
            do {
                let checked = try await client.observeAWSOriginalText(key, before: draft.origin.version, bytes: original, confirming: current)
                guard checked.mime == intent.mime, checked.owner == intent.owner, checked.marker == intent.previousMarker,
                      checked.versions == intent.priorVersions
                else { throw S3AWSOriginalTextSaveFailure.changed }
                try await history.revalidate(held)
                guard await current() else { throw S3AWSOriginalTextSaveFailure.changed }
                request = try client.makeAWSOriginalTextSave(intent, bytes: desired)
                try Task.checkCancellation()
            } catch {
                guard await Self.retireAWSOriginalTextSave(held, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
            do {
                let reply = try await client.send(request, S3EarlierTextPromotionEligibility.xmlLimit, nil, .awsOriginalTextWrite)
                try Task.checkCancellation()
                if S3EarlierTextPromotionEligibility.recognizesConditionalWriteRefusal(reply, key: key, bucket: client.target.bucket) {
                    return await Self.retireAWSOriginalTextSave(held, in: history) ? .refused : .stoppedWithLocalRecord
                }
                guard let version = client.acknowledgedAWSOriginalTextSave(reply, intent: intent),
                      try await client.verifyAWSOriginalTextSave(intent, requiring: version) == .verifiedCurrentVersion(version)
                else { return .needsReview }
                try await history.revalidate(held)
                let removed = await Self.retireAWSOriginalTextSave(held, in: history)
                let roomForAnotherVersion = intent.priorVersions.count < S3AWSOriginalTextSaveIntent.maximumPriorVersions
                return .verified(.init(versionID: version, canSaveAnotherVersion: roomForAnotherVersion,
                    account: intent.account, key: draft.key, folder: expected.folder, tag: intent.submittedTag, contents: contents),
                    localRecordRetained: !removed)
            } catch { return .needsReview }
        }
    }

    public func rebindAWSOriginalTextDraft(_ receipt: S3AWSOriginalTextSaveReceipt, in expected: S3BucketPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> S3EditorDraft {
        guard receipt.canSaveAnotherVersion else { throw S3AWSOriginalTextSaveFailure.historyLimit }
        let (client, account) = try awsOriginalTextActivity(in: expected)
        let size = Int64(receipt.contents.encoded.count)
        guard allowsAWSOriginalTextSave, client.permitsAWSOriginalTextSave, account == receipt.account, expected.folder == receipt.folder,
              !expected.isIncomplete, let tag = WebDAVETag(receipt.tag) else { throw S3AWSOriginalTextSaveFailure.changed }
        let match = expected.items.first { item in
            guard let key = item.key, Data(key.utf8) == receipt.key else { return false }
            return item.tag == tag && item.byteCount == size
        }
        guard let item = match, let key = item.key else { throw S3AWSOriginalTextSaveFailure.changed }
        _ = try checkedObject(item, in: expected)
        let version = S3BucketClient.ObjectVersion(tag: tag, size: size, version: receipt.versionID)
        try await run {
            guard await current(), try await client.currentPromotionVersion(key, matching: tag) == version, await current()
            else { throw S3AWSOriginalTextSaveFailure.changed }
        }
        _ = try checkedObject(item, in: expected)
        return .init(contents: receipt.contents, item: item, version: version, folder: expected.folder, account: expected.reconnectIdentity)
    }

    public func pendingAWSOriginalTextSaves(in expected: S3BucketPage, history: S3AWSOriginalTextSaveHistory) async throws
        -> [S3AWSOriginalTextSaveReview] {
        let (client, account) = try awsOriginalTextActivity(in: expected)
        let records = try await history.pending(account: account)
        _ = try awsOriginalTextActivity(in: expected)
        return records.filter { $0.intent.visible(from: client.target.root, under: expected.folder.components) }
    }

    public func checkAWSOriginalTextSave(_ review: S3AWSOriginalTextSaveReview, in expected: S3BucketPage,
        history: S3AWSOriginalTextSaveHistory) async throws -> S3AWSOriginalTextSaveState {
        let (client, account) = try awsOriginalTextActivity(in: expected)
        guard review.intent.account == account, review.intent.visible(from: client.target.root, under: expected.folder.components)
        else { throw S3AWSOriginalTextSaveFailure.changed }
        return try await run {
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            let state: S3AWSOriginalTextSaveState
            do { state = try await client.verifyAWSOriginalTextSave(held.intent) }
            catch is CancellationError { throw CancellationError() }
            catch { state = .needsReview }
            try await history.revalidate(held)
            return state
        }
    }

    public func readAWSOriginalTextBackup(_ review: S3AWSOriginalTextSaveReview, in expected: S3BucketPage,
        history: S3AWSOriginalTextSaveHistory) async throws -> TextDocumentValue {
        let (client, account) = try awsOriginalTextActivity(in: expected)
        guard review.intent.account == account, review.intent.visible(from: client.target.root, under: expected.folder.components)
        else { throw S3AWSOriginalTextSaveFailure.changed }
        let held = try await history.reserve(review)
        defer { withExtendedLifetime(held) {} }
        try await history.revalidate(held)
        _ = try awsOriginalTextActivity(in: expected)
        return try TextDocumentValue.original(held.intent.original)
    }

    public func clearAWSOriginalTextRecord(_ review: S3AWSOriginalTextSaveReview, in expected: S3BucketPage,
        history: S3AWSOriginalTextSaveHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        let (client, account) = try awsOriginalTextActivity(in: expected)
        guard review.intent.account == account, review.intent.visible(from: client.target.root, under: expected.folder.components)
        else { throw S3AWSOriginalTextSaveFailure.changed }
        try await run(deliveringSettlement: true) {
            let held = try await history.reserve(review)
            guard await current() else { throw S3AWSOriginalTextSaveFailure.changed }
            try await history.retire(held)
        }
    }

    func awsOriginalTextActivity(in expected: S3BucketPage) throws -> (S3BucketClient, Data) {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id, page.folder.nameSearch == nil,
              let account = client.awsOriginalTextAccount else { throw S3AWSOriginalTextSaveFailure.changed }
        return (client, account)
    }

    static func retireAWSOriginalTextSave(_ held: S3AWSOriginalTextSaveHistory.Reservation,
        in history: S3AWSOriginalTextSaveHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(held); return true }
            catch { return false }
        }.value
    }
}

