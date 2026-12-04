import Foundation

struct KDriveRESTProfile: Decodable {
    let id: Int64
    let accountLabel: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(Int64.self, forKey: .id)
        let displayName = try? fields.decode(String.self, forKey: .displayName)
        accountLabel = displayName.flatMap { value in
            guard (1...256).contains(value.utf8.count),
                  !value.unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                          || $0.properties.generalCategory == .format
                  }) else { return nil }
            let label = value.trimmingCharacters(in: .whitespaces)
            return label.isEmpty ? nil : label
        }
    }
}
