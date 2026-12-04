import Testing
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import NetworkStorage
@_spi(ApplicationOwnership) @testable import LocalStorage

struct NearbyNetworkServicesTests {
    @Test func boundsAdvertisementsAndRemovesOnlyTheMatchingInterface() throws {
        let make = NearbyNetworkServices.Service.init
        #expect(make("Host", "_ssh._tcp.", "local.", 4) == nil)
        #expect(make("Host", "_sftp-ssh._tcp.", "example.test.", 4) == nil)
        #expect(make("Host", "_smb._tcp.", "local.", 0) == nil)
        #expect(make("Bad\nName", "_smb._tcp.", "local.", 4) == nil)
        let first = try #require(make("Server", "_smb._tcp.", "local.", 4))
        let anotherInterface = try #require(make("Server", "_smb._tcp.", "local.", 7))
        let sftp = try #require(make("Server", "_SFTP-SSH._TCP.", "LOCAL.", 4))
        var listing = NearbyNetworkServices.Listings()
        for service in [sftp, anotherInterface, first, first] { listing.update(service, adding: true) }
        #expect(listing.services == [sftp, first, anotherInterface])
        listing.update(first, adding: false)
        #expect(listing.services == [sftp, anotherInterface])
        #expect(!listing.isIncomplete)
        for index in 1...25 {
            listing.update(try #require(make("Server \(index)", "_smb._tcp", "local", 4)), adding: true)
        }
        #expect(listing.services.count == 24)
        #expect(listing.isIncomplete)
    }

    @Test(arguments: ["outside.example.test", "./Host.local.", "server.local..", "-host.local", "file@server.local",
        "server.local:22", "é.local", "_ssh._tcp.local", "localhost", "local"])
    func admitsOnlyLocalHostnameEndpoints(_ host: String) {
        #expect(NearbyNetworkServices.Endpoint(host: host, port: 22, transport: .sftp) == nil)
        #expect(NearbyNetworkServices.Endpoint(host: "Server-1.LOCAL.", port: 2222, transport: .sftp)?.host == "server-1.local")
        #expect(NearbyNetworkServices.Endpoint(host: "server.local", port: 0, transport: .sftp) == nil)
    }
}
