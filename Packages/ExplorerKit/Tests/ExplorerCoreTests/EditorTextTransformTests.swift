import ExplorerCore
import Foundation
import Testing

@Suite("EditorTextTransform")
struct EditorTextTransformTests {
    @Test func transformsCaseStylesWithAcronymsAndWhitespacePreservation() {
        #expect(EditorTextTransform.transformCase("hello world", style: .uppercase) == "HELLO WORLD")
        #expect(EditorTextTransform.transformCase("HELLO World", style: .lowercase) == "hello world")
        #expect(EditorTextTransform.transformCase("hello world", style: .titleCase) == "Hello World")
        #expect(EditorTextTransform.transformCase("  http_server_url  ", style: .camelCase) == "  httpServerUrl  ")
        #expect(EditorTextTransform.transformCase("  http_server_url  ", style: .pascalCase) == "  HttpServerUrl  ")
        #expect(EditorTextTransform.transformCase("HTTPServerClient", style: .snakeCase) == "http_server_client")
        #expect(EditorTextTransform.transformCase("URLSessionTask", style: .kebabCase) == "url-session-task")
        #expect(EditorTextTransform.transformCase("my-css-class", style: .camelCase) == "myCssClass")
    }

    @Test func transformsCaseLineByLinePreservingNewlines() {
        let input = "  first_item\n  second_item\n"
        #expect(EditorTextTransform.transformCase(input, style: .camelCase) == "  firstItem\n  secondItem\n")
    }

    @Test func joinsLinesCleanlyWithSingleSpace() {
        #expect(EditorTextTransform.joinLines("alpha  \n   beta\n\tgamma") == "alpha beta gamma")
        #expect(EditorTextTransform.joinLines("  keepLead\n\n   tail  ") == "  keepLead tail  ")
        #expect(EditorTextTransform.joinLines("single line") == "single line")
    }

    @Test func reversesLinesPreservingTrailingNewline() {
        #expect(EditorTextTransform.reverseLines("a\nb\nc\n") == "c\nb\na\n")
        #expect(EditorTextTransform.reverseLines("a\nb\nc") == "c\nb\na")
        #expect(EditorTextTransform.reverseLines("") == "")
    }

    @Test func computesExactDeleteLineRanges() {
        let source = "alpha\nbeta\ngamma" as NSString

        // Middle line ("beta\n")
        let mid = EditorTextTransform.deleteLineRange(in: source, selection: NSRange(location: 7, length: 0))
        #expect(mid?.deleteRange == NSRange(location: 6, length: 5))
        #expect(mid?.nextCaret == 6)

        // Final line without trailing newline ("\ngamma")
        let last = EditorTextTransform.deleteLineRange(in: source, selection: NSRange(location: 13, length: 0))
        #expect(last?.deleteRange == NSRange(location: 10, length: 6))
        #expect(last?.nextCaret == 10)

        // Multi-line selection ending right after '\n' excludes next line
        let multi = EditorTextTransform.deleteLineRange(in: source, selection: NSRange(location: 0, length: 6))
        #expect(multi?.deleteRange == NSRange(location: 0, length: 6))
        #expect(multi?.nextCaret == 0)

        // Empty source returns nil
        #expect(EditorTextTransform.deleteLineRange(in: "" as NSString, selection: NSRange(location: 0, length: 0)) == nil)
    }

    @Test func ranksCommandPaletteFuzzyMatchesDeterministically() {
        let prefix = EditorTextTransform.fuzzyCommandScore(query: "jump", title: "Jump to Import…", category: "Go", shortcut: "")
        let substring = EditorTextTransform.fuzzyCommandScore(query: "import", title: "Jump to Import…", category: "Go", shortcut: "")
        let acronym = EditorTextTransform.fuzzyCommandScore(query: "jti", title: "Jump to Import…", category: "Go", shortcut: "")
        let miss = EditorTextTransform.fuzzyCommandScore(query: "zzz", title: "Jump to Import…", category: "Go", shortcut: "")

        #expect(prefix != nil && substring != nil && acronym != nil)
        #expect(miss == nil)
        #expect(prefix! > substring!)
        #expect(substring! > acronym!)
    }
}
