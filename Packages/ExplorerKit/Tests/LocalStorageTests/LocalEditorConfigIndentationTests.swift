import Foundation
import Testing
@_spi(ApplicationOwnership) @testable import LocalStorage

struct LocalEditorConfigIndentationTests {
    @Test func projectEditorConfigAppliesAncestorRulesAndLaterSections() throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("Project", isDirectory: true)
        let source = project.appendingPathComponent("Source", isDirectory: true)
        let group = source.appendingPathComponent("Group", isDirectory: true)
        let siblings = project.appendingPathComponent("Docs", isDirectory: true)
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siblings, withIntermediateDirectories: false)
        try write("* invalid in an unselected parent", in: root)
        try write("""
            root = TRUE
            [*]
            indent_style = tab
            tab_width = 4
            [*.{swift,{m,mm}}]
            indent_style = SPACE
            indent_size = tab
            [/Source/**/Example?.swift]
            tab_width = 8
            indent_style = tab
            """, in: project)
        try write("""
            [Example[ab].swift]
            indent_style = space
            indent_size = 2
            tab_width = unset
            [*.swift]
            end_of_line = lf
            """.replacingOccurrences(of: "\n", with: "\r\n"), in: group)
        let deep = try LocalEditorConfigIndentation.read(in: project, for: group.appendingPathComponent("Examplea.swift"))
        #expect(deep.style == .spaces && deep.indentSize == 2 && deep.tabWidth == nil)
        let direct = try LocalEditorConfigIndentation.read(in: project, for: source.appendingPathComponent("Exampleb.swift"))
        #expect(direct.style == .tabs && direct.indentSize == 8 && direct.tabWidth == 8)
        let unrelated = try LocalEditorConfigIndentation.read(in: project, for: siblings.appendingPathComponent("Exampleb.swift"))
        #expect(unrelated.style == .spaces && unrelated.indentSize == 4 && unrelated.tabWidth == 4)
    }

    @Test func projectEditorConfigHonorsRootLiteralPatternsAndUnset() throws {
        let project = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: project) }
        let child = project.appendingPathComponent("Child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        try write("invalid outer content", in: project)
        try write(#"""
            root = true
            indent_size = 8
            [File{-3..14}.txt]
            indent_size = 2
            [A[!x]\?.txt]
            indent_style = tab
            [Aq\?.txt]
            indent_style = unset
            [#note.txt]
            indent_size = 4 # This value is unsupported rather than an inline comment
            [one{choice}.txt]
            indent_size = 8
            """#, in: child)
        let negative = try LocalEditorConfigIndentation.read(in: project, for: child.appendingPathComponent("File-3.txt"))
        #expect(negative.indentSize == 2 && negative.style == nil)
        let literal = try LocalEditorConfigIndentation.read(in: project, for: child.appendingPathComponent("Av?.txt"))
        #expect(literal.style == .tabs)
        let brace = try LocalEditorConfigIndentation.read(in: project, for: child.appendingPathComponent("one{choice}.txt"))
        #expect(brace.indentSize == 8)
        for name in ["File15.txt", "file-3.txt", "Ax?.txt", "Aq?.txt", "#note.txt", "other.txt", "onechoice.txt"] {
            #expect(throws: LocalEditorConfigIndentation.Failure.noRules) {
                try LocalEditorConfigIndentation.read(in: project, for: child.appendingPathComponent(name))
            }
        }
    }

    @Test func projectEditorConfigRefusesOutsidePathsLinkedRulesAndOversizeRules() throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let draft = project.appendingPathComponent("Draft.swift")
        #expect(throws: LocalEditorConfigIndentation.Failure.outsideFolder) {
            try LocalEditorConfigIndentation.read(in: project, for: root.appendingPathComponent("Other.swift"))
        }
        let outside = root.appendingPathComponent("Rules")
        try Data("[*]\nindent_size=4".utf8).write(to: outside, options: .withoutOverwriting)
        let config = project.appendingPathComponent(".editorconfig")
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: outside)
        #expect(throws: LocalEditorConfigIndentation.Failure.unavailable) {
            try LocalEditorConfigIndentation.read(in: project, for: draft)
        }
        try FileManager.default.removeItem(at: config)
        try Data(repeating: 65, count: 65_537).write(to: config, options: .withoutOverwriting)
        #expect(throws: LocalEditorConfigIndentation.Failure.tooComplex) {
            try LocalEditorConfigIndentation.read(in: project, for: draft)
        }
    }

    @Test func projectWhitespaceHonorsLaterSectionsAndDoesNotChangeIndentation() throws {
        let project = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: project) }
        let source = project.appendingPathComponent("Source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try write("""
            root = true
            [*.{txt,md}]
            trim_trailing_whitespace = TRUE
            insert_final_newline = true
            [*.txt]
            indent_style = space
            indent_size = 4
            """, in: project)
        try write("""
            [*.txt]
            insert_final_newline = false
            [Readme.txt]
            trim_trailing_whitespace = unset
            [*.md]
            trim_trailing_whitespace = false
            """, in: source)
        let text = source.appendingPathComponent("Readme.txt")
        let selected = try LocalEditorConfigIndentation.readWhitespace(in: project, for: text)
        #expect(selected.trimsTrailingWhitespace == nil && selected.insertsFinalNewline == false)
        let markdown = try LocalEditorConfigIndentation.readWhitespace(in: project, for: source.appendingPathComponent("Guide.md"))
        #expect(markdown.trimsTrailingWhitespace == false && markdown.insertsFinalNewline == true)
        let indent = try LocalEditorConfigIndentation.read(in: project, for: text)
        #expect(indent.style == .spaces && indent.indentSize == 4)
        #expect(throws: LocalEditorConfigIndentation.Failure.noRules) {
            try LocalEditorConfigIndentation.readWhitespace(in: project, for: source.appendingPathComponent("Image.png"))
        }
    }

    private func write(_ text: String, in directory: URL) throws {
        try Data(text.utf8).write(to: directory.appendingPathComponent(".editorconfig"), options: .withoutOverwriting)
    }
}
