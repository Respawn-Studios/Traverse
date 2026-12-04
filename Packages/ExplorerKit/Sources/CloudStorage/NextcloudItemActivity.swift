import Foundation

@_spi(ApplicationOwnership)
public struct NextcloudItemActivity: Sendable, CustomReflectable {
    public struct Event: Sendable, CustomReflectable {
        public let subject: String
        public let date: Date?
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public let events: [Event]
    public let isPartial: Bool
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    static let maximumEvents = 16
    static let maximumBytes = 128 << 10

    static func decode(_ data: Data, for fileID: String) throws -> Self {
        guard data.count <= maximumBytes else { throw WebDAVFailure.responseLimit }
        guard NextcloudTag.validID(fileID), let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.ocs.meta.status == "ok", [100, 200].contains(reply.ocs.meta.statuscode),
              reply.ocs.data.count <= maximumEvents
        else { throw WebDAVFailure.unexpectedReply }
        var events: [Event] = [], seen: Set<Int64> = []
        var partial = reply.ocs.data.count == maximumEvents
        for entry in reply.ocs.data {
            try Task.checkCancellation()
            guard entry.activity_id > 0, seen.insert(entry.activity_id).inserted,
                  entry.object_type == "files", entry.object_id.map(String.init) == fileID,
                  entry.objects?.includesOnly(fileID) != false, let subject = entry.subject,
                  (1...1_024).contains(subject.utf8.count), !subject.trimmingCharacters(in: .whitespaces).isEmpty,
                  subject.unicodeScalars.allSatisfy({
                      switch $0.properties.generalCategory {
                      case .control, .format, .lineSeparator, .paragraphSeparator: false
                      default: true
                      }
                  }) else {
                partial = true
                continue
            }
            let date = entry.datetime.flatMap { value in
                guard value.utf8.count <= 64 else { return nil as Date? }
                return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
                    ?? (try? Date.ISO8601FormatStyle().parse(value))
            }
            events.append(.init(subject: subject, date: date))
        }
        return .init(events: events, isPartial: partial)
    }

    private struct Reply: Decodable {
        struct OCS: Decodable {
            struct Metadata: Decodable { let status: String; let statuscode: Int }
            let meta: Metadata
            let data: [Entry]
        }

        struct Entry: Decodable {
            let activity_id: Int64
            let object_type: String?
            let object_id: Int64?
            let subject: String?
            let datetime: String?
            let objects: ObjectReferences?
        }

        struct ObjectReferences: Decodable {
            let ids: [String]
            init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let entries = try? container.decode([String: String].self) {
                    ids = Array(entries.keys)
                } else if let entries = try? container.decode([String].self), entries.isEmpty {
                    ids = []
                } else {
                    throw WebDAVFailure.unexpectedReply
                }
            }

            func includesOnly(_ id: String) -> Bool { ids.allSatisfy { $0.utf8.elementsEqual(id.utf8) } }
        }

        let ocs: OCS
    }
}
