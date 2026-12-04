import Foundation

/// One Desktop Picker attempt. The returned file ID is a hint until the
/// linked account and current app access have been checked by the Drive API.
@_spi(ApplicationOwnership)
public struct GoogleDriveDesktopPicker: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Selection: Sendable { case file, folder }
    public static let scope = "https://www.googleapis.com/auth/drive.file"

    /// Optional Desktop client credential for the token POST only. It is not
    /// part of a browser request, callback or persisted account binding.
    public struct ClientSecret: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let value: String

        public init?(_ value: String) {
            guard (1...512).contains(value.utf8.count), value.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
            self.value = value
        }

        public var description: String { "<Google Desktop client secret>" }
        public var debugDescription: String { description }
        public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
    }

    let attempt: GoogleDriveOAuthAttempt
    let selection: Selection
    var clientID: String { attempt.clientID }
    var state: String { attempt.state }
    var verifier: String { attempt.verifier }
    public var redirectURL: URL { attempt.redirectURL }

    public init(clientID: String, port: UInt16, selection: Selection) throws {
        self.attempt = try .init(clientID: clientID, port: port)
        self.selection = selection
    }

    init(clientID: String, port: UInt16, selection: Selection, state: String, verifier: String) throws {
        self.attempt = try .init(clientID: clientID, port: port, state: state, verifier: verifier)
        self.selection = selection
    }

    public static func validClientID(_ clientID: String) -> Bool { GoogleDriveOAuthAttempt.validClientID(clientID) }

    public var authorizationURL: URL {
        attempt.authorizationURL(scope: Self.scope, accessType: "online", extraParameters: [
            .init(name: "trigger_onepick", value: "true"),
            .init(name: "allow_folder_selection", value: selection == .folder ? "true" : "false"),
        ])
    }

    public struct Callback: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let code: String
        let fileID: String
        let attemptState: String
        public var selectedID: String { fileID }
        public var description: String { "<Google Drive Picker response>" }
        public var debugDescription: String { description }
    }

    /// Parse only the exact return route. No access token is ever accepted
    /// from this listener, and cancellation requires the same state proof.
    public func parseCallback(_ url: URL) throws -> Callback {
        let response = try attempt.parse(url)
        guard response.scope.map(Self.hasExactScope) == true,
              let id = response.pickedFileID, Self.validFileID(id) else { throw GoogleDriveFailure.invalidCallback }
        return Callback(code: response.code, fileID: id, attemptState: state)
    }

    static func hasExactScope(_ scope: String) -> Bool { GoogleDriveOAuthAttempt.includesExactly(Self.scope, in: scope) }

    static func validFileID(_ id: String) -> Bool {
        (1...256).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    public var description: String { "<Google Drive Desktop Picker attempt>" }
    public var debugDescription: String { description }
}

@_spi(ApplicationOwnership)
public enum GoogleDriveFailure: Error, Sendable, Equatable {
    case invalidConfiguration, invalidCallback, selectionCancelled, approvalExpired
    case authorizationRefused, accountChanged, unsupportedItem, changed, responseLimit, rateLimited, serviceUnavailable
    case rateLimitedFor(seconds: Int)
    case receiptUnavailable, copyNeedsReview, invalidCopyName, copyNameTaken, browserLinkUnavailable, documentEditNeedsReview
    case invalidRenameName, renameNeedsReview, restoreNameTaken, trashChangeNeedsReview
    case moveSharingUnconfirmed, moveNameTaken, moveNeedsReview, moveFolderNotEmpty
    case localUploadUnavailable, localFolderUploadUnavailable, localUploadChanged, uploadStorageUnavailable, downloadStorageUnavailable
    case folderDownloadUnavailable, folderCopyToNextcloudUnavailable, folderDuplicateUnavailable
    case imageChecksumUnavailable, imagePreviewUnavailable, workspaceExportUnavailable
    case desktopClientRefused, desktopClientSecretRequired, invalidDesktopClientSecret, authorizationCodeRejected
    case authorizationExchangeUnavailable, accountCheckUnavailable, folderListingUnavailable, shortcutTargetUnavailable
    case collectionLocationUnavailable, folderColorsUnavailable, sharingDetailsUnavailable, commentsUnavailable, workspaceVersionPDFUnavailable
    case accessRequestsUnavailable
    case accountCredentialUnavailable, accountNeedsSignIn

    public var userMessage: String {
        switch self {
        case .invalidConfiguration: "Enter a registered Google Desktop app client ID."
        case .invalidCallback: "The browser response could not be matched. Choose the item again."
        case .selectionCancelled: "Google Drive selection was cancelled."
        case .approvalExpired: "Google Drive access expired. Choose the item again."
        case .authorizationRefused: "Google Drive did not grant access to this item."
        case .accountChanged: "Choose the same Google account, or disconnect to start a different session."
        case .unsupportedItem: "This Google Drive item does not support the requested action."
        case .changed: "The selected Google Drive item changed. Choose it again."
        case .responseLimit: "The selected file or session exceeds the current limit."
        case .rateLimited: "Google is limiting requests. Wait a moment before trying again."
        case .rateLimitedFor(let seconds):
            if seconds < 60 {
                "Google is limiting requests. Try again in \(seconds.formatted()) \(seconds == 1 ? "second" : "seconds")."
            } else {
                "Google is limiting requests. Try again in \((seconds / 60 + (seconds % 60 == 0 ? 0 : 1)).formatted()) \(seconds == 60 ? "minute" : "minutes")."
            }
        case .receiptUnavailable: "Traverse could not open the private Google Drive activity records."
        case .copyNeedsReview: "The saved Google Drive copy needs verification."
        case .invalidCopyName: "Enter a valid single filename for the Google Drive copy."
        case .copyNameTaken: "Google Drive already lists an item with that name in this folder. Choose a different name."
        case .invalidRenameName: "Enter a different, valid filename."
        case .renameNeedsReview: "Review the earlier Google Drive rename before making another change."
        case .restoreNameTaken: "The original Google Drive folder already has an item with that name."
        case .trashChangeNeedsReview: "Review the earlier Google Drive Trash activity before trying again."
        case .moveSharingUnconfirmed: "Google Drive must report the item and both folder paths as private to this account."
        case .moveNameTaken: "The receiving Google Drive folder already has an item with that name."
        case .moveNeedsReview: "Review the earlier Google Drive move before trying again."
        case .moveFolderNotEmpty: "Google Drive could not verify this folder. It can contain up to eight private files and no subfolders."
        case .browserLinkUnavailable: "Google Drive did not provide a supported browser link for this file."
        case .sharingDetailsUnavailable: "Google Drive didn’t provide sharing details for the selected item."
        case .commentsUnavailable: "Google Drive didn’t provide comments for the selected document."
        case .accessRequestsUnavailable: "Google Drive didn’t provide access requests for the selected item."
        case .workspaceVersionPDFUnavailable: "Google Drive didn’t return a checked PDF link for this version."
        case .documentEditNeedsReview: "Review the earlier Google Docs edit before making another change."
        case .localUploadUnavailable: "Choose a regular file already stored on this Mac."
        case .localFolderUploadUnavailable: "Choose a local folder containing up to four files and no subfolders."
        case .localUploadChanged: "The local file changed. Choose it again before uploading."
        case .uploadStorageUnavailable: "Traverse couldn’t prepare private storage for this upload."
        case .downloadStorageUnavailable: "Traverse couldn’t prepare private storage for this download."
        case .folderDownloadUnavailable: "Choose a folder with up to 16 downloadable files, 8 subfolders, and 16 MiB of data. Export Google Workspace documents separately."
        case .folderCopyToNextcloudUnavailable: "Choose an unshared folder you own in My Drive. It can contain up to eight unshared files of 4 MiB each, with no more than 16 MiB total."
        case .folderDuplicateUnavailable: "Choose an unshared My Drive folder you own with no subfolders and up to eight unshared stored files. Each can be up to 4 MiB, with up to 16 MiB total."
        case .imageChecksumUnavailable: "Google Drive did not report a checksum for this preview. Try Open in Browser."
        case .imagePreviewUnavailable: "Traverse could not render this image or PDF. Try Open in Browser."
        case .workspaceExportUnavailable: "Google Drive did not return a supported Office file."
        case .desktopClientRefused: "Google refused this Desktop OAuth client. Check its Google Cloud configuration."
        case .desktopClientSecretRequired: "Google requires a client secret for this Desktop OAuth client."
        case .invalidDesktopClientSecret: "Enter the Desktop client secret without spaces or line breaks."
        case .authorizationCodeRejected: "Google did not accept the authorization code. Choose the item again."
        case .authorizationExchangeUnavailable: "Google could not complete the sign-in exchange."
        case .accountCheckUnavailable: "Traverse could not verify the connected Google Drive account."
        case .folderListingUnavailable: "Traverse could not list the selected Google Drive folder."
        case .shortcutTargetUnavailable: "Traverse couldn’t verify this shortcut’s target in My Drive."
        case .collectionLocationUnavailable: "Traverse couldn’t locate this item in a folder you can open in My Drive."
        case .folderColorsUnavailable: "Google Drive did not report a usable folder color palette."
        case .accountCredentialUnavailable: "Traverse could not use the saved Google Drive sign-in on this Mac."
        case .accountNeedsSignIn: "Google Drive access expired. Disconnect and sign in to Google Drive again."
        case .serviceUnavailable: "Google Drive could not finish this request."
        }
    }
}
