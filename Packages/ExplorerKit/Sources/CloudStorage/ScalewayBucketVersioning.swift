import Foundation

/// Provider-reported status from an explicit signed-project read.
@_spi(ApplicationOwnership)
public enum ScalewayBucketVersioning: Equatable, Sendable {
    case enabled, suspended, unreported

    static let maximumBytes = 4 << 10

    static func decode(_ reply: BoundedProviderHTTPS.Reply, region: String, bucket: String) throws -> Self {
        try Task.checkCancellation()
        guard reply.status == 200, reply.body.count <= maximumBytes else { return .unreported }
        // Scaleway also documents a regional, bucket-qualified XML namespace.
        let namespace = "http://s3.\(region).scw.cloud/\(bucket)/doc/2006-03-01/"
        let projection = Parser(namespaces: [S3Listing.namespace, namespace])
        do { try S3Listing.parseXML(reply.body, projecting: projection) }
        catch is CancellationError { throw CancellationError() }
        catch { return .unreported }
        return projection.finished ? projection.status ?? .unreported : .unreported
    }

    private final class Parser: NSObject, XMLParserDelegate {
        private let namespaces: Set<String>
        private var namespace: String?
        private var readingStatus = false
        private var text = ""
        private(set) var status: ScalewayBucketVersioning?
        private(set) var finished = false

        init(namespaces: Set<String>) { self.namespaces = namespaces }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            guard let namespaceURI, attributes.isEmpty, !readingStatus, !finished
            else { parser.abortParsing(); return }
            if let namespace {
                guard namespaceURI == namespace, name == "Status", status == nil else { parser.abortParsing(); return }
                readingStatus = true
            } else {
                guard name == "VersioningConfiguration", namespaces.contains(namespaceURI)
                else { parser.abortParsing(); return }
                namespace = namespaceURI
            }
        }

        func parser(_ parser: XMLParser, foundCharacters value: String) {
            if readingStatus { text += value }
            else if value.utf8.contains(where: { ![9, 10, 13, 32].contains($0) }) { parser.abortParsing() }
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) { parser.abortParsing() }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if readingStatus {
                switch text.trimmingCharacters(in: .whitespacesAndNewlines) {
                case "Enabled": status = .enabled
                case "Suspended": status = .suspended
                default: parser.abortParsing(); return
                }
                readingStatus = false
            } else {
                finished = true
            }
        }
    }
}
