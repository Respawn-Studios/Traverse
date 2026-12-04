import AppKit
@_spi(ApplicationOwnership) import NetworkStorage
@_spi(ApplicationOwnership) import LocalStorage

@MainActor enum NearbyServerSetup {
    static func choose(in window: NSWindow, transports: Set<NearbyNetworkServices.Transport>,
                       whileCurrent current: () -> Bool) async -> NearbyNetworkServices.Endpoint? {
        do {
            let listing = try await checking(in: window, title: "Finding Nearby Servers…",
                detail: "Looking for advertised connections on your local network.") {
                    try await NearbyNetworkServices.browse(transports)
                }
            guard current() else { return nil }
            let services = listing.services.filter { transports.contains($0.transport) }
            guard !services.isEmpty else {
                await showNotice("No nearby servers found",
                    detail: "You can still enter a server address from the connection catalog.", in: window)
                return nil
            }
            let rows = services.enumerated().map { index, service -> NativeChoiceSheet<NearbyNetworkServices.Service>.Row in
                let transport = service.transport
                let matching = services.indices.filter { services[$0].name == service.name && services[$0].transport == transport }
                let detail = if matching.count > 1, let occurrence = matching.firstIndex(of: index) {
                    "\(transport.rawValue) · Advertisement \(occurrence + 1) of \(matching.count)"
                } else { transport.rawValue }
                return .init(title: service.name, detail: detail, value: service,
                    icon: symbol(transport == .smb ? "server.rack" : "terminal", transport.rawValue))
            }
            let sheet = NativeChoiceSheet(title: "Nearby Servers", heading: "Choose an advertised server", rows: rows,
                primary: .init(title: "Use Server", identifier: "network-nearby-use-server") { service, _ in service },
                note: listing.isIncomplete ? "Some advertisements are outside this list." : nil,
                filterPrompt: services.count > 6 ? "Filter nearby servers" : nil,
                size: .init(width: 460, height: 355))
            guard let service = await sheet.choose(in: window) else { return nil }
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard current(), transports.contains(service.transport) else { return nil }
            let endpoint = try await checking(in: window, title: "Checking Server Address…",
                detail: "Reading the advertised host and port.") {
                    try await NearbyNetworkServices.resolve(service)
                }
            return current() ? endpoint : nil
        } catch is CancellationError { return nil }
        catch {
            guard current() else { return nil }
            let detail = switch error as? NearbyNetworkServices.Failure {
            case .permission:
                "Allow Traverse in System Settings → Privacy & Security → Local Network, or use the server’s address."
            case .expired:
                "The server didn’t return a current local address. Search again or use its address directly."
            default:
                "Nearby discovery is unavailable. Use the server’s address from the connection catalog."
            }
            await showNotice("Nearby Servers Unavailable", detail: detail, in: window)
            return nil
        }
    }

    private static func checking<Value: Sendable>(in window: NSWindow, title: String, detail: String,
        perform: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "Stop")
        let indicator = NativeActivityIndicator(frame: .init(x: 0, y: 0, width: 24, height: 24))
        indicator.style = .spinning
        indicator.controlSize = .small
        alert.accessoryView = indicator
        indicator.show(true)
        let task = Task { [weak window] in
            let result: Result<Value, any Error>
            do { result = .success(try await perform()) }
            catch { result = .failure(error) }
            if window?.attachedSheet === alert.window { window?.endSheet(alert.window, returnCode: .OK) }
            return result
        }
        let response = await alert.beginSheetModal(for: window)
        if response != .OK { task.cancel() }
        let result = await task.value
        guard response == .OK else { throw CancellationError() }
        return try result.get()
    }

    private static func showNotice(_ title: String, detail: String, in window: NSWindow) async {
        let notice = NSAlert()
        notice.messageText = title
        notice.informativeText = detail
        notice.addButton(withTitle: "Back to Connections")
        _ = await notice.beginSheetModal(for: window)
    }
}
