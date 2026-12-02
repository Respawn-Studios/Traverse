import Darwin
import Foundation

extension RecoverableFileOperations {
    /// Verify the current spelling of the recorded APFS entry. This updates
    /// history only and does not inspect the contents, rerun Rename, or Undo it.
    public func verifyCompletedRecoveryRename(_ request: OperationRecoveryLocationRequest, keepingOriginalName: Bool = false,
                                              excluding chosenCloudRoots: [URL]) async throws {
        try await worker(preventingMaterialization: true) { cancellation in
            let observedHistory = try SelectionGroupHistoryIdentity(self.directory)
            let history = try OperationJournal(self.directory, hooks: self.hooks.journalHooks, cancellation: cancellation,
                existingHistory: observedHistory)
            guard let edit = try history.openEdit(request.recordID), request.matches(edit.snapshot),
                  edit.snapshot.version == 4, ["preparing", "mutating", "needsReview"].contains(edit.state),
                  let rename = edit.nameRename,
                  keepingOriginalName ? rename.canKeepOriginalName : rename.canKeepNewName else {
                throw FileOperationFailure.sourceChanged
            }
            let cloud = OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots, refusal: .cloudRenameUnsupported)
            try cloud.requirePath(rename.parent)
            let (parent, currentVolume) = try rename.recoveryAnchor()
            let protection = try HistoryProtection(self.directory, cancellation: cancellation, protecting: self.protectedLocations)
            try protection.historyOpened(history.anchor)
            let oldName = String(decoding: rename.oldName, as: UTF8.self)
            let newName = String(decoding: rename.newName, as: UTF8.self)

            func checkedEntry() throws -> NativeRenameEntry {
                try cancellation.check()
                try parent.validate(); try rename.validateVolume(in: parent, currentVolume: currentVolume)
                try cloud.requireDirectory(parent)
                try protection.requireEntry(parent: parent, name: oldName)
                try protection.requireEntry(parent: parent, name: newName)
                let entry = try rename.requireLocation(keepingOriginalName ? rename.oldName : rename.newName,
                    other: keepingOriginalName ? rename.newName : rename.oldName, in: parent, currentVolume: currentVolume)
                try cloud.requireItem(in: parent, name: entry.name, matching: entry.identity)
                return entry
            }

            let entry = try checkedEntry()
            let pin = try pinEntry(parent: parent.fd, name: entry.name, matching: entry.identity)
            defer { close(pin) }
            try syncDirectory(parent)
            let confirmed = try checkedEntry()
            guard confirmed.sameEntry(as: entry), try EntrySnapshot(fd: pin).sameObject(as: confirmed.identity) else {
                throw FileOperationFailure.sourceChanged
            }
            try cancellation.check()
            if keepingOriginalName {
                try edit.setNameRenamePhase(.notApplied)
                edit.setFailureStage(JournalRecord.renameOriginalNameVerifiedStage)
                edit.setState("undone")
            } else {
                try edit.setNameRenamePhase(.forwardApplied)
                edit.setFailureStage(nil)
                edit.setState("committed")
            }
            try history.save(edit)
        }
    }
}
