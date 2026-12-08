import AppKit
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations

enum BrowserLocalFileOpenIntent: Sendable, Equatable { case ordinary, systemDefault }

@MainActor
extension BrowserViewController {
    var canOpenLocalFileSelection: Bool {
        !isBrowserSuspended && !isLoading && !isOfflineCurrentFolder && !isMetadataAccessQualification
            && !isRemoteLocation && !isArchiveLocation && !showsComputerVolumes && hasFileCommandFocus
            && view.window?.attachedSheet == nil && !(view.window?.firstResponder is NSTextView)
    }

    var canOpenSelectedFileInDefaultApp: Bool {
        guard canOpenLocalFileSelection, !metadataSearch.showsChosenCloudResults, selectedItemCount == 1, let url = orderedSelectedURLs.first,
              let row = rowsByURL[url], displayedEntries.indices.contains(row) else { return false }
        return displayedEntries[row].kind == .file || displayedEntries[row].kind == .package
    }

    @objc func openSelectedFileInDefaultApp(_ sender: Any?) {
        guard canOpenSelectedFileInDefaultApp, let url = orderedSelectedURLs.first,
              let row = rowsByURL[url], displayedEntries.indices.contains(row) else { return }
        let entry = displayedEntries[row]
        if metadataSearch.isShowingResults { metadataSearch.openSelection(entry, intent: .systemDefault) }
        else { openVerifiedLocalFile(entry, intent: .systemDefault) }
    }

    var canEditTextInTraverse: Bool {
        if inlinePreviewOwnsFocus, let preview = workspace?.preview {
            return preview.canEditSource(from: self) || preview.canEditLocalCopy(from: self)
        }
        if isGoogleDriveLocation { return currentGoogleDriveTab?.canEditLocalCopy == true }
        if isWebDAVLocation { return currentWebDAVTab?.canEditLocalCopy == true }
        if isDropboxLocation { return currentDropboxTab?.canEditLocalCopy == true }
        if isOneDriveLocation { return currentOneDriveTab?.canEditLocalCopy == true }
        if isSeafileLocation { return currentSeafileTab?.canEditLocalCopy == true }
        if isS3BucketLocation { return currentS3BucketTab?.canEditLocalCopy == true }
        if isKDriveAPILocation { return currentKDriveAPITab?.canEditLocalCopy == true }
        if isPCloudAPILocation { return currentPCloudAPITab?.canEditLocalCopy == true }
        if isKoofrAPILocation { return currentKoofrAPITab?.canEditLocalCopy == true }
        if isRemoteLocation { return ApplicationRemoteTextEditors.shared.canOpen(from: self) }
        guard LocalTextEditorFeature.ordinaryEnabled, !isBrowserSuspended, !isReadOnlyFileSession,
              !metadataSearch.showsChosenCloudResults,
              !isArchiveLocation, !isRemoteLocation, !showsComputerVolumes, !isLoading,
              hasFileCommandFocus, view.window?.attachedSheet == nil,
              !(view.window?.firstResponder is NSTextView), recoverableFileOperations != nil,
              (1...4).contains(selectedItemCount) else { return false }
        let urls = orderedSelectedURLs
        if urls.contains(where: usesCloudTextPreview) {
            guard let entry = selectedCloudTextForPreview else { return false }
            return allowsCloudLocalCopy(for: entry)
        }
        return urls.allSatisfy { url in
            guard let row = rowsByURL[url], displayedEntries.indices.contains(row) else { return false }
            return displayedEntries[row].kind == .file && !displayedEntries[row].isDataless
        }
    }

    @objc func editTextInTraverse(_ sender: Any?) {
        if inlinePreviewOwnsFocus { workspace?.preview.editText(from: self); return }
        if isGoogleDriveLocation { currentGoogleDriveTab?.editLocalCopy(); return }
        if isWebDAVLocation { currentWebDAVTab?.editLocalCopy(); return }
        if isDropboxLocation { currentDropboxTab?.editLocalCopy(); return }
        if isOneDriveLocation { currentOneDriveTab?.editLocalCopy(); return }
        if isSeafileLocation { currentSeafileTab?.editLocalCopy(); return }
        if isS3BucketLocation { currentS3BucketTab?.editLocalCopy(); return }
        if isKDriveAPILocation { currentKDriveAPITab?.editLocalCopy(); return }
        if isPCloudAPILocation { currentPCloudAPITab?.editLocalCopy(); return }
        if isKoofrAPILocation { currentKoofrAPITab?.editLocalCopy(); return }
        if isRemoteLocation { ApplicationRemoteTextEditors.shared.open(from: self); return }
        guard canEditTextInTraverse else { return }
        if let entry = selectedCloudTextForPreview { showCloudTextPreview(entry, editing: true); return }
        let urls = orderedSelectedURLs
        if metadataSearch.isShowingResults {
            let entries = urls.compactMap { rowsByURL[$0].map { displayedEntries[$0] } }
            guard entries.count == urls.count else { return }
            metadataSearch.editSelection(entries)
        } else {
            ApplicationLocalTextEditors.shared.openSelection(urls, from: self)
        }
    }

    /// Recommended native defaults and explicit choices affect Open inside Traverse only.
    /// Refusal keeps that intent; it never falls through to an unrelated app.
    func openUsingLocalPreference(_ entry: FileEntry, matching selection: LocalTextOpenSelection? = nil,
                                  retaining access: FileAccessLifetimes? = nil) -> Bool {
        switch localOpenTarget(for: entry) {
        case .systemDefault:
            // An explicit macOS choice also overrides the archive default.
            if settings.editorPreferences.explicitTarget(forFilename: entry.name) == .systemDefault {
                if !handoffToDefaultApplication(entry.url) { status.stringValue = "No application could open this item." }
                return true
            }
            return false
        case .traverse:
            if entry.isDataless {
                if isActiveCommandPane, let workspace, !workspace.isClosing, orderedSelectedURLs == [entry.url] {
                    workspace.setPreviewEnabled(true)
                } else { status.stringValue = "This file is online only. Open Preview for download options." }
                return true
            }
            if usesCloudTextPreview(entry.url) {
                if selectedCloudTextForPreview == entry { showCloudTextPreview(entry, editing: false) }
                else { status.stringValue = FileOperationFailure.cloudTextSourceUnsupported.userMessage }
                return true
            }
            guard entry.kind == .file, canEditTextInTraverse, orderedSelectedURLs == [entry.url] else {
                status.stringValue = "This item cannot be opened in the text editor here. Use Open in Default App or choose another application."
                return true
            }
            if metadataSearch.isShowingResults || selection != nil {
                guard let selection, selection.url == entry.url, let access else {
                    status.stringValue = SearchOpenValidation.changed.userMessage
                    return true
                }
                ApplicationLocalTextEditors.shared.openCheckedSelection([selection], from: self, retaining: access) { [weak self] message in
                    self?.status.stringValue = message
                }
            } else {
                ApplicationLocalTextEditors.shared.open(entry.url, from: self)
            }
            return true
        case .externalApplication(let application):
            openAndShare.openPreferredApplication(application, for: entry)
            return true
        }
    }

    func localOpenTarget(for entry: FileEntry) -> EditorOpeningTarget {
        settings.editorPreferences.route(forFilename: entry.name, command: .ordinaryOpen,
                                         editorAvailable: LocalTextEditorFeature.ordinaryEnabled)
    }

    var selectedCloudTextForPreview: FileEntry? {
        guard isActiveCommandPane, let workspace, !workspace.isClosing, selectedItemCount == 1,
              let url = orderedSelectedURLs.first, let row = rowsByURL[url], displayedEntries.indices.contains(row),
              isCloudTextPreviewCandidate(displayedEntries[row]) else { return nil }
        return displayedEntries[row]
    }

    func isCloudTextPreviewCandidate(_ entry: FileEntry) -> Bool {
        entry.kind == .file && !entry.isDataless && usesCloudTextPreview(entry.url)
            && !AutomaticMetadataPolicy.excludesProjectText(entry.url)
            && (entry.byteCount.map { (0...(64 << 10)).contains($0) } ?? true)
            && (entry.filenameExtension?.lowercased() == "txt" || EditorOpeningSupport.inlineSourceLanguage(forFilename: entry.name) != nil)
    }

    func usesCloudTextPreview(_ url: URL) -> Bool {
        KnownCloudLocation.contains(url) || chosenCloudFolder(containing: url) != nil
    }

    var offersChosenCloudLocalCopy: Bool {
        guard LocalTextEditorFeature.ordinaryEnabled, !isReadOnlyFileSession else { return false }
        let edition = AppFeatureAvailability.policy.edition
        return edition == .development || (edition == .preview && currentSyncedDrive != nil)
    }

    private func allowsCloudLocalCopy(for entry: FileEntry) -> Bool {
        if chosenCloudFolder(containing: entry.url) != nil {
            return currentSyncedDrive?.connection.drive == .iCloud || offersChosenCloudLocalCopy
        }
        return KnownCloudLocation.contains(entry.url)
    }

    private func showCloudTextPreview(_ entry: FileEntry, editing: Bool) {
        guard let workspace, selectedCloudTextForPreview == entry,
              !editing || allowsCloudLocalCopy(for: entry) else { return }
        workspace.setPreviewEnabled(true)
        guard workspace.preview.isEnabled else { return }
        if editing { workspace.preview.editLocalCopyWhenReady(entry, from: self) }
        else { workspace.preview.updateSelection(from: self) }
    }
}
