import Foundation

@_spi(ApplicationOwnership)
public struct NextcloudComments: Sendable, CustomReflectable {
    public struct Comment: Sendable, CustomReflectable {
        public let message: String
        public let author: String?
        public let date: Date?
        public let unread: Bool?
        public let isReply: Bool
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public let comments: [Comment]
    public let hasMore: Bool
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    static let maximumComments = 10
    static let maximumBytes = 96 << 10
    public static let maximumMessageBytes = 512

    public static func acceptsPost(_ message: String) -> Bool {
        (1...maximumMessageBytes).contains(message.utf8.count)
            && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && message.unicodeScalars.allSatisfy {
                switch $0.properties.generalCategory {
                case .control, .lineSeparator, .paragraphSeparator: false
                default: true
                }
            }
    }

    public enum PostOutcome: Sendable { case confirmed, unconfirmed }

    struct Draft: Encodable {
        let message: String
        let actorType = "users"
        let verb = "comment"
    }

    private struct PostedComment {
        let id: String
        let actor: String
        let message: String
    }

    static let postVerificationBody = Data("""
        <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          <d:prop><oc:id/><oc:objectId/><oc:objectType/><oc:verb/><oc:message/>
            <oc:actorType/><oc:actorId/><oc:parentId/></d:prop>
        </d:propfind>
        """.utf8)
    static var requestBody: Data {
        Data("""
            <oc:filter-comments xmlns:oc="http://owncloud.org/ns">
              <oc:limit>\(maximumComments + 1)</oc:limit><oc:offset>0</oc:offset>
            </oc:filter-comments>
            """.utf8)
    }

    static func decode(_ data: Data, on server: WebDAVServer, route: [String], fileID: String) throws -> Self {
        let reader = try parse(data, on: server, route: route, fileID: fileID)
        return .init(comments: Array(reader.comments.prefix(maximumComments)), hasMore: reader.comments.count > maximumComments)
    }

    static func confirmPost(_ data: Data, on server: WebDAVServer, route: [String], fileID: String,
                            commentID: String, actor: String, message: String) throws {
        let expected = PostedComment(id: commentID, actor: actor, message: message)
        let reader = try parse(data, on: server, route: route, fileID: fileID, expected: expected)
        guard reader.comments.count == 1 else { throw WebDAVFailure.unexpectedReply }
    }

    private static func parse(_ data: Data, on server: WebDAVServer, route: [String], fileID: String,
                              expected: PostedComment? = nil) throws -> Parser {
        let reader = Parser(server: server, route: route, fileID: fileID, expected: expected)
        guard try WebDAVXML.parse(data, maximumBytes: maximumBytes, projecting: reader),
              reader.finished, reader.stack.isEmpty else { throw WebDAVFailure.unexpectedReply }
        return reader
    }

    private final class Parser: NSObject, XMLParserDelegate {
        enum Field: String {
            case id, objectId, objectType, verb, message, actorDisplayName, creationDateTime, isUnread, parentId, actorType, actorId
            case href, propertyStatus, responseStatus
        }
        enum Node: Equatable {
            case root, response, propstat, prop, legacy, text(Field), ignored
        }
        let server: WebDAVServer
        let route: [String]
        let fileID: String
        let expected: PostedComment?
        private let ownCloud = "http://owncloud.org/ns"
        private var fields: [Field: String] = [:]
        private var seen = Set<String>()
        private var usesProperties: Bool?
        private var sawProperties = false
        private var text = ""
        private var elements = 0
        var stack: [Node] = []
        var comments: [Comment] = []
        var finished = false

        init(server: WebDAVServer, route: [String], fileID: String, expected: PostedComment?) {
            self.server = server
            self.route = route
            self.fileID = fileID
            self.expected = expected
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            elements += 1
            guard !finished, elements <= 2_400, stack.count < 10 else { parser.abortParsing(); return }
            let dav = namespaceURI == "DAV:"
            let oc = namespaceURI == ownCloud
            let node: Node
            switch stack.last {
            case nil where dav && name == "multistatus": node = .root
            case .root where dav && name == "response" && comments.count <= NextcloudComments.maximumComments:
                fields.removeAll(keepingCapacity: true)
                usesProperties = nil
                sawProperties = false
                node = .response
            case .response where dav && name == "href": node = .text(.href)
            case .response where dav && name == "status": node = .text(.responseStatus)
            case .response where dav && name == "propstat" && usesProperties == nil:
                usesProperties = true
                node = .propstat
            case .response where oc && name == "comment" && usesProperties == nil:
                usesProperties = false
                node = .legacy
            case .propstat where dav && name == "prop" && !sawProperties:
                sawProperties = true
                node = .prop
            case .propstat where dav && name == "status": node = .text(.propertyStatus)
            case .prop, .legacy:
                guard oc else { parser.abortParsing(); return }
                if let field = Field(rawValue: name), ![.href, .propertyStatus, .responseStatus].contains(field),
                   expected != nil || field != .actorType && field != .actorId {
                    node = .text(field)
                } else { node = .ignored }
            case .ignored: node = .ignored
            default: parser.abortParsing(); return
            }
            if node != .ignored && !attributes.isEmpty { parser.abortParsing(); return }
            if case .text = node { text = "" }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, foundCharacters value: String) {
            if case .text = stack.last { text += value }
            else if stack.last != .ignored && !value.allSatisfy(\.isWhitespace) { parser.abortParsing() }
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) {
            guard stack.last == .text(.message), let value = String(data: data, encoding: .utf8) else {
                parser.abortParsing(); return
            }
            text += value
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch stack.popLast() {
            case .text(let field):
                guard fields[field] == nil else { parser.abortParsing(); return }
                let limit = field == .message ? 4_096 : field == .href ? 4_096 : 256
                guard text.utf8.count <= limit else { parser.abortParsing(); return }
                fields[field] = field == .message || field == .actorId ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
            case .response:
                guard let row = checkedComment() else { parser.abortParsing(); return }
                comments.append(row)
            case .root: finished = true
            default: break
            }
        }

        private func checkedComment() -> Comment? {
            guard let usesProperties, let id = fields[.id], NextcloudTag.validID(id), seen.insert(id).inserted,
                  fields[.objectId] == fileID, fields[.objectType] == "files", fields[.verb] == "comment",
                  let message = fields[.message], !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            if let status = fields[.responseStatus], !isSuccessful(status) { return nil }
            if usesProperties {
                guard sawProperties, let status = fields[.propertyStatus], isSuccessful(status), fields[.href] != nil else { return nil }
            }
            if let href = fields[.href], (try? server.hrefPath(href)) != route + [id] { return nil }
            if let expected {
                guard usesProperties, id == expected.id, fields[.actorType] == "users",
                      fields[.actorId]?.utf8.elementsEqual(expected.actor.utf8) == true,
                      fields[.parentId] == "0", message.utf8.elementsEqual(expected.message.utf8) else { return nil }
            }
            let author = fields[.actorDisplayName].flatMap { value in
                value.isEmpty || value.contains(where: \.isNewline) ? nil : value
            }
            let date = fields[.creationDateTime].flatMap { time in
                (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(time)) ?? (try? Date.ISO8601FormatStyle().parse(time))
            }
            let unread: Bool? = switch fields[.isUnread] {
            case "true": true
            case "false": false
            default: nil
            }
            return .init(message: message, author: author, date: date, unread: unread,
                isReply: fields[.parentId].map(NextcloudTag.validID) == true)
        }

        private func isSuccessful(_ status: String) -> Bool {
            let parts = status.split(separator: " ", maxSplits: 2)
            return parts.count >= 2 && parts[0] == "HTTP/1.1" && parts[1] == "200"
        }
    }
}
