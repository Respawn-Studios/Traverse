import Foundation

/// Explicit buffer editing, not language detection or escaping. The selected
/// UTF-16 text stays selected and unchanged inside the chosen delimiters.
enum EditorSurroundingPair: Int, CaseIterable, Equatable, Sendable {
    case doubleQuotes, singleQuotes, parentheses, squareBrackets, braces, backticks

    var title: String {
        switch self {
        case .doubleQuotes: "Double Quotes"
        case .singleQuotes: "Single Quotes"
        case .parentheses: "Parentheses"
        case .squareBrackets: "Square Brackets"
        case .braces: "Braces"
        case .backticks: "Backticks"
        }
    }
    var open: String {
        switch self {
        case .doubleQuotes: "\""
        case .singleQuotes: "'"
        case .parentheses: "("
        case .squareBrackets: "["
        case .braces: "{"
        case .backticks: "`"
        }
    }
    var close: String {
        switch self {
        case .parentheses: ")"
        case .squareBrackets: "]"
        case .braces: "}"
        default: open
        }
    }
}

enum EditorHTMLElement: String, CaseIterable, Equatable, Sendable {
    case strong, em, code, del, p, h1, h2, h3, h4, h5, h6

    var title: String {
        switch self {
        case .strong: "Bold"
        case .em: "Italic"
        case .code: "Inline Code"
        case .del: "Strikethrough"
        case .p: "Paragraph"
        default: "Heading " + rawValue.dropFirst()
        }
    }

    var opening: String { "<\(rawValue)>" }
    var closing: String { "</\(rawValue)>" }
}

enum EditorLinkMarkup: String, Sendable {
    case markdown = "Markdown"
    case html = "HTML"

    static func target(_ input: String) -> (text: String, url: URL)? {
        guard input.utf8.count <= 2_048 else { return nil }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
                || $0 == "<" || $0 == ">" || $0 == "\\"
        }), let url = URL(string: text) else { return nil }
        if let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "https", "http": guard url.host?.isEmpty == false else { return nil }
            case "mailto": guard !url.path.isEmpty else { return nil }
            default: return nil
            }
        }
        return (text, url)
    }

    static func openingAnchor(_ destination: String) -> String? {
        guard let target = target(destination) else { return nil }
        let address = target.text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        return "<a href=\"\(address)\">"
    }
}
