import dnssd
import Foundation

/// One explicit Bonjour browse or resolution. Advertisements fill form fields
/// only. Sign-in and server trust belong to the normal connection owner.
@_spi(ApplicationOwnership)
public enum NearbyNetworkServices {
    public enum Transport: String, CaseIterable, Hashable, Sendable {
        case smb = "SMB", sftp = "SFTP"

        fileprivate var serviceType: String { self == .smb ? "_smb._tcp" : "_sftp-ssh._tcp" }
    }

    public struct Service: Hashable, Sendable, CustomReflectable {
        public let name: String
        public let transport: Transport
        fileprivate let interface: UInt32
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        init?(name: String, serviceType: String, domain: String, interface: UInt32) {
            let type = serviceType.hasSuffix(".") ? String(serviceType.dropLast()) : serviceType
            guard (1...63).contains(name.utf8.count), !name.allSatisfy(\.isWhitespace),
                  !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  ["local", "local."].contains(domain.lowercased()), interface != 0,
                  let transport = Transport.allCases.first(where: { $0.serviceType == type.lowercased() }) else { return nil }
            self.name = name
            self.transport = transport
            self.interface = interface
        }
    }

    public struct Endpoint: Equatable, Sendable, CustomReflectable {
        public let host: String
        public let port: UInt16
        public let transport: Transport
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public init?(host: String, port: UInt16, transport: Transport) {
            let bare = host.hasSuffix(".") ? String(host.dropLast()) : host
            guard port > 0, bare.utf8.count <= 253 else { return nil }
            let labels = bare.utf8.split(separator: 46, omittingEmptySubsequences: false)
            func isLetterOrDigit(_ byte: UInt8) -> Bool {
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            }
            guard labels.count > 1, let suffix = labels.last, String(decoding: suffix, as: UTF8.self).lowercased() == "local",
                  labels.allSatisfy({ label in
                      (1...63).contains(label.count) && label.first.map(isLetterOrDigit) == true
                          && label.last.map(isLetterOrDigit) == true && label.allSatisfy { $0 == 45 || isLetterOrDigit($0) }
                  }) else { return nil }
            self.host = bare.lowercased()
            self.port = port
            self.transport = transport
        }
    }

    public struct Listings: Sendable {
        public var services: [Service] {
            found.sorted { left, right in
                let order = left.name.localizedStandardCompare(right.name)
                if order != .orderedSame { return order == .orderedAscending }
                if left.name != right.name { return left.name < right.name }
                if left.transport != right.transport { return left.transport.rawValue < right.transport.rawValue }
                return left.interface < right.interface
            }
        }
        public private(set) var isIncomplete = false
        fileprivate var found: Set<Service> = []

        mutating func update(_ service: Service, adding: Bool) {
            guard adding else { found.remove(service); return }
            if found.count < 24 || found.contains(service) { found.insert(service) }
            else { isIncomplete = true }
        }
    }

    public enum Failure: Error, Equatable, Sendable { case permission, unavailable, expired }

    public static func browse(_ transports: Set<Transport>) async throws -> Listings {
        guard !transports.isEmpty else { throw Failure.unavailable }
        let query = DNSQuery(Listings())
        return try await query.run(seconds: 2.25, completing: { .success($0) }) { query in
            for transport in Transport.allCases where transports.contains(transport) {
                var reference: DNSServiceRef?
                let status = DNSServiceBrowse(&reference, 0, 0, transport.serviceType, "local.", { _, flags, interface, status, name, type, domain, context in
                    guard let context else { return }
                    let query = Unmanaged<DNSQuery<Listings>>.fromOpaque(context).takeUnretainedValue()
                    guard status == kDNSServiceErr_NoError else { query.fail(status); return }
                    guard let name, let type, let domain, let label = String(validatingCString: name),
                          let service = Service(name: label, serviceType: String(cString: type), domain: String(cString: domain), interface: interface)
                    else { return }
                    query.value.update(service, adding: flags & UInt32(kDNSServiceFlagsAdd) != 0)
                }, Unmanaged.passUnretained(query).toOpaque())
                guard query.attach(reference, status: status) else { return }
            }
        }
    }

    public static func resolve(_ service: Service) async throws -> Endpoint {
        struct Resolution: Sendable {
            let service: Service
            var endpoint: Endpoint?
        }
        let query = DNSQuery(Resolution(service: service))
        let found = try await query.run(seconds: 3, completing: { _ in .failure(Failure.expired) }) { query in
            var reference: DNSServiceRef?
            let status = DNSServiceResolve(&reference, 0, service.interface, service.name, service.transport.serviceType, "local.",
                { _, _, interface, status, _, host, port, _, _, context in
                    guard let context else { return }
                    let query = Unmanaged<DNSQuery<Resolution>>.fromOpaque(context).takeUnretainedValue()
                    guard status == kDNSServiceErr_NoError else { query.fail(status); return }
                    let request = query.value.service
                    guard request.interface == interface, let host, let spelling = String(validatingCString: host),
                          let endpoint = Endpoint(host: spelling, port: UInt16(bigEndian: port), transport: request.transport) else {
                        query.finish(.failure(Failure.expired)); return
                    }
                    query.value.endpoint = endpoint
                    query.finish(.success(query.value))
                }, Unmanaged.passUnretained(query).toOpaque())
            _ = query.attach(reference, status: status)
        }
        guard let endpoint = found.endpoint else { throw Failure.expired }
        return endpoint
    }
}

/// DNS-SD callbacks, references and completion all use this serial queue.
/// The suspended call retains the owner until references have been retired.
private final class DNSQuery<Value: Sendable>: @unchecked Sendable {
    private let queue = DispatchQueue(label: "traverse.nearby-dns")
    private var references: [DNSServiceRef] = []
    private var finished = false
    private var caller: CheckedContinuation<Value, any Error>?
    var value: Value

    init(_ value: Value) { self.value = value }

    func run(seconds: Double, completing timeout: @escaping @Sendable (Value) -> Result<Value, any Error>,
             start: @escaping @Sendable (DNSQuery) -> Void) async throws -> Value {
        defer { withExtendedLifetime(self) {} }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { caller in
                queue.async { [self] in
                    guard !finished else { caller.resume(throwing: CancellationError()); return }
                    self.caller = caller
                    start(self)
                    queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
                        guard let self, !finished else { return }
                        finish(timeout(value))
                    }
                }
            }
        } onCancel: {
            self.queue.async { self.finish(.failure(CancellationError())) }
        }
    }

    func attach(_ reference: DNSServiceRef?, status: DNSServiceErrorType) -> Bool {
        guard status == kDNSServiceErr_NoError, let reference else { fail(status); return false }
        let scheduled = DNSServiceSetDispatchQueue(reference, queue)
        guard scheduled == kDNSServiceErr_NoError else {
            DNSServiceRefDeallocate(reference)
            fail(scheduled)
            return false
        }
        references.append(reference)
        return true
    }

    func fail(_ status: DNSServiceErrorType) {
        let failure: NearbyNetworkServices.Failure = status == kDNSServiceErr_PolicyDenied || status == kDNSServiceErr_NotPermitted
            ? .permission : .unavailable
        finish(.failure(failure))
    }

    func finish(_ result: Result<Value, any Error>) {
        guard !finished else { return }
        finished = true
        references.forEach(DNSServiceRefDeallocate)
        references.removeAll()
        let caller = caller
        self.caller = nil
        caller?.resume(with: result)
    }
}
