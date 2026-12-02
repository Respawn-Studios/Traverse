import Foundation

extension GoogleDriveDesktopPicker: NativeOAuthLoopbackRequest {
    func isTerminalCallbackError(_ error: Error) -> Bool { (error as? GoogleDriveFailure)?.isBrowserDenial == true }

    /// Authorize a single Picker selection in the system browser.
    public static func choose(clientID: String, selection: Selection,
                              openBrowser: @escaping @MainActor @Sendable (URL) -> Bool) async throws
        -> (GoogleDriveDesktopPicker, Callback) {
        try await receiveGoogleDriveConsent(openBrowser: openBrowser) { port in
            try .init(clientID: clientID, port: port, selection: selection)
        }
    }
}

extension GoogleDriveAccountConsent: NativeOAuthLoopbackRequest {
    func isTerminalCallbackError(_ error: Error) -> Bool { (error as? GoogleDriveFailure)?.isBrowserDenial == true }

    /// Called only by a configured account sign-in. The browser handles the
    /// whole-Drive consent and returns the code through the same PKCE route.
    public static func connect(clientID: String, mode: Mode = .rememberable,
                               openBrowser: @escaping @MainActor @Sendable (URL) -> Bool) async throws
        -> (GoogleDriveAccountConsent, Callback) {
        try await receiveGoogleDriveConsent(openBrowser: openBrowser) { port in
            try .init(attempt: .init(clientID: clientID, port: port), mode: mode)
        }
    }
}

private extension GoogleDriveFailure {
    var isBrowserDenial: Bool { self == .selectionCancelled || self == .authorizationRefused }
}

private func receiveGoogleDriveConsent<Request: NativeOAuthLoopbackRequest>(
    openBrowser: @MainActor @Sendable (URL) -> Bool, makeRequest: (UInt16) throws -> Request
) async throws -> (Request, Request.Callback) {
    do {
        return try await receiveNativeOAuthReturn(openBrowser: openBrowser, makeRequest: makeRequest)
    } catch let failure as NativeOAuthLoopbackFailure {
        throw failure == .expired ? GoogleDriveFailure.approvalExpired : .serviceUnavailable
    }
}
