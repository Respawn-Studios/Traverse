@_spi(ApplicationOwnership) import FileOperations
import Foundation
import Testing

struct LocalJSONCheckTests {
    @Test func sortNearestJSONObjectKeepsMemberSpellingAndSelection() throws {
        let draft = #"{"unchanged":{"z":1,"a":2},"target":{"\u007a":1.00,"a":[3, 2],"key":"😀"},"end":null}"#
        let source = draft as NSString
        let selected = source.range(of: "😀")
        guard case .sorted(let edit) = try LocalJSONCheck.prepareObjectPropertySort(in: draft, selection: selected, allowsComments: false) else {
            Issue.record("The selected JSON object should sort")
            return
        }
        let result = source.replacingCharacters(in: edit.range, with: edit.text)
        #expect(result.utf8.elementsEqual(#"{"unchanged":{"z":1,"a":2},"target":{"a":[3, 2],"key":"😀","\u007a":1.00},"end":null}"#.utf8))
        #expect((result as NSString).substring(with: edit.selection) == "😀")
        #expect(try LocalJSONCheck.prepareObjectPropertySort(in: result, selection: edit.selection,
            allowsComments: false) == .unavailable(.alreadyOrdered))
    }

    @Test func sortJSONObjectPreservesOwnedJSONCCommentsAndRefusesAmbiguousTrivia() throws {
        let draft = """
            { "z": /* owned by z */ {"later":3, "earlier":2},
              "a": "😀", }
            """
        let start = NSRange(location: 0, length: 0)
        guard case .sorted(let edit) = try LocalJSONCheck.prepareObjectPropertySort(in: draft, selection: start, allowsComments: true) else {
            Issue.record("An internal property comment should travel with its property")
            return
        }
        let result = (draft as NSString).replacingCharacters(in: edit.range, with: edit.text)
        #expect(result == """
            { "a": "😀",
              "z": /* owned by z */ {"later":3, "earlier":2}, }
            """)
        #expect(edit.selection == start)
        for input in [#"{ /* first */ "z":1, "a":2 }"#, #"{ "z":1, /* between */ "a":2 }"#, #"{ "z":1, "a":2 /* last */ }"#] {
            #expect(try LocalJSONCheck.prepareObjectPropertySort(in: input, selection: start,
                allowsComments: true) == .unavailable(.attachedComment))
        }
        #expect(try LocalJSONCheck.prepareObjectPropertySort(in: #"{"z":1,"z":2}"#, selection: start,
            allowsComments: false) == .unavailable(.invalidDocument))
        #expect(try LocalJSONCheck.prepareObjectPropertySort(in: "[1,2]", selection: start,
            allowsComments: false) == .unavailable(.noObject))
    }

    @Test func structuralPropertySearchFindsDecodedKeysInSourceOrder() throws {
        let draft = #"""
        {
          "marker": "🧭",
          "a/b~": 0,
          /* "a/b~": 21 */
          "items": [{"a\/b\u007e": 1}, {"a/b~": 2}],
          "literal": "a/b~",
          "é": 3,
          "other": {"e\u0301": 4}
        }
        """#
        let source = draft as NSString
        let selected = source.range(of: #""a/b~": 0"#)
        guard case .matches(let matches, false) = try LocalJSONStructure.matchingProperties(in: draft,
            selecting: .init(location: selected.location + 2, length: 0), allowsComments: true) else {
            Issue.record("Expected a checked property-name search"); return
        }
        #expect(matches.map(\.pointer) == ["/a~1b~0", "/items/0/a~1b~0", "/items/1/a~1b~0"])
        #expect(matches.map(\.isSelectedProperty) == [true, false, false])
        #expect(matches.map { source.substring(with: $0.range) } == [#""a/b~""#, #""a\/b\u007e""#, #""a/b~""#])

        let value = source.range(of: #""literal": "a/b~""#)
        guard case .noProperty = try LocalJSONStructure.matchingProperties(in: draft,
            selecting: .init(location: NSMaxRange(value) - 2, length: 0), allowsComments: true) else {
            Issue.record("A string value is not a property name"); return
        }
        guard case .matches(let unicode, false) = try LocalJSONStructure.matchingProperties(in: draft,
            selecting: source.range(of: #""é""#), allowsComments: true) else {
            Issue.record("Expected the selected Unicode property"); return
        }
        #expect(unicode.map(\.pointer) == ["/é"])
    }

    @Test func structuralPropertySearchReportsItsPrefixAndInvalidDraft() throws {
        let draft = "[" + Array(repeating: #"{"name":1}"#, count: 130).joined(separator: ",") + "]"
        let last = (draft as NSString).range(of: #""name""#, options: .backwards)
        guard case .matches(let matches, true) = try LocalJSONStructure.matchingProperties(in: draft,
            selecting: last, allowsComments: false) else {
            Issue.record("Expected the bounded prefix of the matches"); return
        }
        #expect(matches.count == 128 && matches.last?.pointer == "/127/name" && !matches.contains(where: \.isSelectedProperty))
        let duplicate = #"{"name":1,"name":2}"#
        guard case .invalidDocument(let issue) = try LocalJSONStructure.matchingProperties(in: duplicate,
            selecting: .init(location: 2, length: 0), allowsComments: false) else {
            Issue.record("An ambiguous duplicate key should use the JSON diagnostic"); return
        }
        #expect(issue.firstProperty?.offset == 1)
    }

    @Test func structureKeepsExactSpellingAndSourceOrder() throws {
        let draft = #"{"ζ":"🧭", /* generated */ "counts":[1e400, {"a\u002Fb": true}], "first":null,}"#
        let result = try LocalJSONStructure.read(draft, allowsComments: true)
        guard case .structure(let rows, false) = result else {
            Issue.record("Expected a complete JSONC outline")
            return
        }
        #expect(rows.map(\.name) == [nil, #""ζ""#, #""counts""#, "[0]", "[1]", #""a\u002Fb""#, #""first""#])
        #expect(rows.map(\.depth) == [0, 1, 1, 2, 2, 3, 1])
        #expect(rows.map(\.isProperty) == [false, true, true, false, false, true, true])
        #expect(rows.map(\.value) == [.object(3), .literal(#""🧭""#), .array(2),
            .literal("1e400"), .object(1), .literal("true"), .literal("null")])
        let source = draft as NSString
        #expect(rows.map(\.sourceOffset) == [0, source.range(of: #""ζ""#).location,
            source.range(of: #""counts""#).location, source.range(of: "1e400").location,
            source.range(of: #"{"a\u002Fb""#).location, source.range(of: #""a\u002Fb""#).location,
            source.range(of: #""first""#).location])
        guard case .invalidDocument = try LocalJSONStructure.read(draft, allowsComments: false) else {
            Issue.record("Strict JSON admitted comments and a trailing comma")
            return
        }
    }

    @Test func renameOneStructuredPropertyPreservesTheCapturedDraft() throws {
        let original = #"{"🧭":"anchor", "outside":false, "rows":[{"name" /* retain */ :1e400, "\u0074aken": true}, {"name":true}],}"#
        let source = original as NSString
        let target = try #require(try LocalJSONStructure.renameTarget(in: original,
            at: source.range(of: #""name""#).location, allowsComments: true))
        #expect(target.name == "name" && source.substring(with: target.range) == #""name""#)
        let caret = NSRange(location: target.range.location + 2, length: 0)
        #expect(try LocalJSONStructure.renameTarget(in: original, selecting: caret, allowsComments: true)?.range == target.range)
        #expect(try LocalJSONStructure.renameTarget(in: original, at: caret.location, allowsComments: true) == nil)
        #expect(try LocalJSONStructure.renameTarget(in: original, selecting: target.range, allowsComments: true)?.name == "name")
        #expect(try LocalJSONStructure.renameTarget(in: original,
            selecting: .init(location: NSMaxRange(target.range), length: 0), allowsComments: true) == nil)
        #expect(try LocalJSONStructure.renameTarget(in: original,
            selecting: .init(location: target.range.location, length: target.range.length + 1), allowsComments: true) == nil)
        let compass = source.range(of: "🧭")
        let unicodeTarget = try #require(try LocalJSONStructure.renameTarget(in: original, selecting: compass, allowsComments: true))
        #expect(unicodeTarget.name == "🧭" && source.substring(with: unicodeTarget.range) == #""🧭""#)
        #expect(target.replacement(for: "taken") == nil && target.replacement(for: "name") == nil)
        #expect(target.replacement(for: "") == #""""# && target.replacement(for: "outside") != nil)
        let encoded = try #require(target.replacement(for: #"new/"🧭"#))
        let edited = source.replacingCharacters(in: target.range, with: encoded)
        #expect(edited == #"{"🧭":"anchor", "outside":false, "rows":[{"new/\"🧭" /* retain */ :1e400, "\u0074aken": true}, {"name":true}],}"#)
        #expect(try LocalJSONStructure.renameTarget(in: original,
            at: source.range(of: "1e400").location, allowsComments: true) == nil)
        #expect(try LocalJSONStructure.renameTarget(in: original,
            at: source.range(of: #""name""#).location, allowsComments: false) == nil)
    }

    @Test func renamesCheckedSameDocumentReferencesWithTheProperty() throws {
        let original = ##"""
        {
          "before": {"$ref":"#/rows/0/old/leaf"},
          "rows": [{"old" /* keep */: {"leaf":1e400}, "taken":{}}, {"old":{}}],
          "refs": [{"$ref":"#/rows/0/old"}, {"$ref":"#/rows/0/old/missing"}, {"$ref":"#/rows/1/old"},
            {"$ref":"external.json#/rows/0/old"}, {"$ref":"#namedAnchor"}],
          "note":"#/rows/0/old",
        }
        """##
        let source = original as NSString
        let key = source.range(of: #""old""#)
        let target = try #require(try LocalJSONStructure.renameTarget(in: original, at: key.location, allowsComments: true))
        #expect(target.referenceCount == 2)
        let name = "a/~%#🧭"
        let expected = ##"""
        {
          "before": {"$ref":"#/rows/0/a~1~0%25%23%F0%9F%A7%AD/leaf"},
          "rows": [{"a/~%#🧭" /* keep */: {"leaf":1e400}, "taken":{}}, {"old":{}}],
          "refs": [{"$ref":"#/rows/0/a~1~0%25%23%F0%9F%A7%AD"}, {"$ref":"#/rows/0/old/missing"}, {"$ref":"#/rows/1/old"},
            {"$ref":"external.json#/rows/0/old"}, {"$ref":"#namedAnchor"}],
          "note":"#/rows/0/old",
        }
        """##
        let edit = try #require(try target.edit(for: name, in: original, updatingReferences: true))
        let result = source.replacingCharacters(in: edit.range, with: edit.text)
        #expect(result.utf8.elementsEqual(expected.utf8))
        #expect((result as NSString).substring(with: edit.selection) == #""a/~%#🧭""#)
        let plain = try #require(try target.edit(for: name, in: original, updatingReferences: false))
        #expect(plain.range == key)
        #expect(try target.edit(for: "taken", in: original, updatingReferences: true) == nil)
        #expect(try target.edit(for: name, in: original + " ", updatingReferences: true) == nil)
    }

    @Test func withholdsReferenceRenameForScopedOrOverBudgetReferences() throws {
        let prefix = ##"{"old":0, "ref":{"$ref":"#/old"}, "nested":{"$id":"resource", "$ref":"#/old"}}"##
        let legacy = ##"{"$schema":"http://json-schema.org/draft-04/schema#", "old":0, "nested":{"id":"resource", "$ref":"#/old"}}"##
        let many = #"{"old":0, "refs":["# + Array(repeating: ##"{"$ref":"#/old"}"##, count: 129).joined(separator: ",") + "]}"
        for draft in [prefix, legacy, many] {
            let key = (draft as NSString).range(of: #""old""#)
            let target = try #require(try LocalJSONStructure.renameTarget(in: draft, at: key.location, allowsComments: false))
            #expect(target.referenceCount == 0)
            #expect(try target.edit(for: "new", in: draft, updatingReferences: true) == nil)
            #expect(try target.edit(for: "new", in: draft, updatingReferences: false)?.range == key)
        }
    }

    @Test func structureReportsRepresentedPrefixAndRefusesDuplicateKeys() throws {
        let source = "[" + Array(repeating: "null", count: LocalJSONStructure.maximumRows).joined(separator: ",") + "]"
        guard case .structure(let rows, true) = try LocalJSONStructure.read(source, allowsComments: false) else {
            Issue.record("Expected an incomplete prefix")
            return
        }
        #expect(rows.count == LocalJSONStructure.maximumRows)
        #expect(rows.last?.name == "[\(LocalJSONStructure.maximumRows - 2)]")
        guard case .invalidDocument = try LocalJSONStructure.read(#"{"same":1,"same":2}"#, allowsComments: false) else {
            Issue.record("Repeated property names lost a source value")
            return
        }
        #expect(throws: CancellationError.self) {
            try LocalJSONStructure.read(source, allowsComments: false, cancelled: { true })
        }
    }

    @Test func lineStructureContinuesAfterInvalidRecordsAndUsesPhysicalOffsets() throws {
        let draft = "{\"first\":\"🧭\"}\r\n{\"bad\" true}\n\n  [null, 1e400]\n"
        guard case .structure(let rows, false) = try LocalJSONStructure.readLines(draft),
              case .checked(let issues, false) = try LocalJSONCheck.checkJSONLines(draft) else {
            Issue.record("Expected bounded record structure and findings")
            return
        }
        try #require(rows.count == 7 && issues.count == 2)
        #expect(rows.map(\.name) == ["Record 1", #""first""#, "Record 2", "Record 3", "Record 4", "[0]", "[1]"])
        #expect(rows.map(\.depth) == [0, 1, 0, 0, 0, 1, 1])
        #expect(rows[2].value == .recordProblem(issues[0].message) && rows[3].value == .recordProblem(issues[1].message))
        #expect(rows[2].sourceOffset == issues[0].offset && rows[3].sourceOffset == issues[1].offset)
        #expect(rows[4].sourceOffset == (draft as NSString).range(of: "[null").location)
        #expect(rows[6].value == .literal("1e400") && rows[6].sourceOffset == (draft as NSString).range(of: "1e400").location)
        let cap = LocalJSONStructure.maximumRows
        guard case .structure(let capped, true) = try LocalJSONStructure.readLines(String(repeating: "true\n", count: cap + 1)) else {
            Issue.record("Expected a bounded prefix of records")
            return
        }
        #expect(capped.count == cap && capped.last?.name == "Record \(cap)")
        #expect(throws: CancellationError.self) { try LocalJSONStructure.readLines(draft, cancelled: { true }) }
    }

    private static func validGrammar(_ bytes: [UInt8], allowsComments: Bool) throws -> Bool {
        try LocalJSONCheck.checkGrammar(bytes, allowsComments: allowsComments) == .checked(issues: [], moreIssues: false)
    }

    @Test func syntaxLocationsUseEditorOffsetsAcrossEmojiAndCRLF() throws {
        let source = "{\"🚀\": true,\r\n\"next\" false}"
        let result = try LocalJSONCheck.check(source, allowsComments: false)
        guard case .checked(let issues, false) = result else { Issue.record("Expected a location"); return }
        let issue = try #require(issues.first)
        #expect(issue.offset == NSMaxRange((source as NSString).range(of: #""next""#)))
        #expect(issue.line == 2)
        #expect(issue.column == 7)
        #expect(issue.message.contains("colon"))

        let missingComma = "{\"🧭\":true      \r\n      \"next\":false}"
        let pair = try LocalJSONCheck.check(missingComma, allowsComments: false)
        guard case .checked(let findings, false) = pair else { Issue.record("Expected a missing comma"); return }
        #expect(findings.first?.offset == NSMaxRange((missingComma as NSString).range(of: "true")))
        #expect(findings.first?.line == 1 && findings.first?.missingDelimiter == .comma)
    }

    @Test func onlyJSONCAllowsCommentsAndTrailingCommas() throws {
        let jsonc = "{\"count\" /* label */: 2,\r\n\"keys\": [1, 2,], // note\n}"
        let valid = try LocalJSONCheck.check(jsonc, allowsComments: true)
        #expect(valid == .checked(issues: [], moreIssues: false))
        let strict = try LocalJSONCheck.check(jsonc, allowsComments: false)
        guard case .checked(let issues, false) = strict else { Issue.record("Expected strict syntax errors"); return }
        #expect(issues.first?.offset == (jsonc as NSString).range(of: "/*").location)
        #expect(issues.first?.missingDelimiter == nil)
        let unclosed = try LocalJSONCheck.check("1 /* note", allowsComments: true)
        guard case .checked(let more, false) = unclosed else { Issue.record("Expected an unclosed comment"); return }
        #expect(more.first?.offset == 2)
    }

    @Test func JSONLinesPointersUseOnlyTheSelectedRecordAndRetainDocumentOffsets() throws {
        let first = #"{"name":"first","a/b~":"before"}"#
        let second = #"  {"name":"second","a/b~":"🧭"}"#
        let duplicate = #"{"id":1,"id":2}"#
        let text = "broken 🧪\r\n" + first + "\r\n" + second + "\n" + duplicate + "\n\n[\r0]\n"
        let source = text as NSString
        let compass = source.range(of: #""🧭""#)
        let secondName = source.range(of: #""second""#)
        let pointer = try #require(LocalJSONPointer("/a~1b~0"))
        let name = try #require(LocalJSONPointer(uriFragment: "#/name"))
        let root = try #require(LocalJSONPointer(""))
        #expect(try LocalJSONPointer.containingInJSONRecord(compass, in: text) == .found("/a~1b~0"))
        #expect(try pointer.location(inJSONRecord: text, containing: secondName) == .found(compass.location))
        #expect(try name.location(inJSONRecord: text, containing: compass) == .found(secondName.location))
        #expect(try root.location(inJSONRecord: text, containing: compass) == .found(source.range(of: second).location + 2))
        let previousName = source.range(of: #""first""#)
        #expect(try name.location(inJSONRecord: text, containing: previousName) == .found(previousName.location))
        let crosses = NSRange(location: previousName.location, length: NSMaxRange(compass) - previousName.location)
        #expect(try LocalJSONPointer.containingInJSONRecord(crosses, in: text) == .missing)
        #expect(try pointer.location(inJSONRecord: text, containing: .init(location: source.length, length: 0)) == .missing)
        for invalid in ["broken", duplicate, "[\r0]"] {
            #expect(try root.location(inJSONRecord: text, containing: .init(location: source.range(of: invalid).location, length: 0)) == .invalidDocument)
        }
        #expect(try root.location(inJSONRecord: text, containing: .init(location: source.range(of: "\n\n").location + 1, length: 0)) == .invalidDocument)
    }

    @Test func JSONLinesFindsAndFollowsOnlyTheSelectedRecordsReferences() throws {
        let first = ##"{"data":{"🧭":12},"$ref":"#/data/%F0%9F%A7%AD"}"##
        let second = ##"  {"data":{"🧭":98},"use":{"\u0024ref":"#%2Fdata/%F0%9F%A7%AD"},"other":{"$ref":"next.json#/data/%F0%9F%A7%AD"}}"##
        let duplicate = ##"{"id":1,"id":2,"$ref":"#/id"}"##
        let draft = first + "\r\n" + second + "\n" + duplicate + "\n"
        let source = draft as NSString
        let firstPointer = source.range(of: ##""#/data/%F0%9F%A7%AD""##)
        let secondPointer = source.range(of: ##""#%2Fdata/%F0%9F%A7%AD""##)
        let target = source.range(of: "98")
        #expect(try LocalJSONPointer.referencedValue(inJSONRecord: draft, at: firstPointer) == .found(source.range(of: "12").location))
        #expect(try LocalJSONPointer.referencedValue(inJSONRecord: draft, at: secondPointer) == .found(target.location))
        #expect(try LocalJSONPointer.referencedValue(inJSONRecord: draft, at: source.range(of: "next.json")) == .missing)
        guard case .found(let found) = try LocalJSONPointer.references(inJSONRecord: draft, to: target) else {
            Issue.record("Expected references from the selected record")
            return
        }
        #expect(found.ranges == [secondPointer] && !found.hasMore)
        let crossRecord = NSRange(location: firstPointer.location, length: NSMaxRange(target) - firstPointer.location)
        #expect(try LocalJSONPointer.references(inJSONRecord: draft, to: crossRecord) == .missing)
        #expect(try LocalJSONPointer.referencedValue(inJSONRecord: draft, at: crossRecord) == .missing)
        #expect(try LocalJSONPointer.referencedValue(inJSONRecord: draft, at: source.range(of: "#/id")) == .invalidDocument)
    }

    @Test func JSONLinesChecksEveryRecordWithExactOffsetsAndBounds() throws {
        let valid = "{\"name\":\"🧭\"}\r\nfalse\n\"done\""
        #expect(try LocalJSONCheck.checkJSONLines(valid) == .checked(issues: [], moreIssues: false))
        #expect(try LocalJSONCheck.checkJSONLines("1\r\n") == .checked(issues: [], moreIssues: false))
        #expect(try LocalJSONCheck.checkJSONLines("") == .checked(issues: [], moreIssues: false))
        let draft = "\"🧭\"\r\n{\"broken\" true}\n\n[0,]\nnull\n"
        guard case .checked(let issues, false) = try LocalJSONCheck.checkJSONLines(draft) else {
            Issue.record("Expected all malformed record locations"); return
        }
        #expect(issues.map(\.line) == [2, 3, 4])
        #expect(issues.first?.offset == NSMaxRange((draft as NSString).range(of: #""broken""#)))
        #expect(issues.first?.message.contains("colon") == true)
        #expect(issues.dropFirst().first?.offset == (draft as NSString).range(of: "\n\n").location + 1)
        #expect(issues.dropFirst().first?.message.contains("blank line") == true)
        guard case .checked(let control, false) = try LocalJSONCheck.checkJSONLines("1\r 2") else {
            Issue.record("Expected a carriage-return finding"); return
        }
        #expect(control.first?.offset == 1)
        guard case .checked(let capped, true) = try LocalJSONCheck.checkJSONLines(String(repeating: ".\n", count: 25)) else {
            Issue.record("Expected a bounded list of findings"); return
        }
        #expect(capped.count == 24)
    }

    @Test func grammarDetectsIncompleteValuesAndRepeatedNames() throws {
        for text in ["", "0 1", "[1,]", "{\"a\": 1, \"a\": 2}", #"{"a": 1, "\u0061": 2}"#,
                     "01", "1.", "1e+", "\"\\j\"", "\"\u{1}\""] {
            let check = try LocalJSONCheck.check(text, allowsComments: false)
            guard case .checked(let issues, false) = check else { Issue.record("Expected a syntax finding"); continue }
            #expect(issues.count == 1)
        }
        let differentScalars = "{\"é\":1,\"e\\u0301\":2}"
        #expect(try LocalJSONCheck.check(differentScalars, allowsComments: false) == .checked(issues: [], moreIssues: false))
        #expect(try !Self.validGrammar([34, 0xFF, 34], allowsComments: false))
        let mixed = #"["🧭","\uD83E\uDDED","\u0001",""]"#
        #expect(try LocalJSONCheck.check(mixed, allowsComments: false) == .checked(issues: [], moreIssues: false))
    }

    @Test func repeatedPropertyPointsToTheFirstKeyInItsOwnObject() throws {
        let draft = #"""
        {
          "a": 0,
          "nested": {
            /* 🧭 */ "a": 1,
            "\u0061": 2
          }
        }
        """#
        let source = draft as NSString
        let first = (source.range(of: #"/* 🧭 */ "a""#).location + ("/* 🧭 */ " as NSString).length)
        let repeated = source.range(of: #""\u0061""#).location
        for check in [try LocalJSONCheck.check(draft, allowsComments: true),
                      try LocalJSONCheck.check(draft, allowsComments: true, schema: #"{"type":"object"}"#)] {
            guard case .checked(let issues, false) = check, let issue = issues.first else {
                Issue.record("Expected a repeated key finding")
                continue
            }
            #expect(issue.offset == repeated && issue.line == 5)
            #expect(issue.firstProperty == .init(offset: first, line: 4, column: 14))
            #expect(issue.punctuationRepair == nil)
        }
        #expect(try Self.validGrammar(Array(draft.utf8), allowsComments: true))

        let records = "[\"🧭\"]\r\n" + #"{"a":1,"\u0061":2}"# + "\r\n{}"
        guard case .checked(let issues, false) = try LocalJSONCheck.checkJSONLines(records), let issue = issues.first else {
            Issue.record("Expected a finding within the second JSON Lines record")
            return
        }
        #expect(issue.offset == (records as NSString).range(of: #""\u0061""#).location && issue.line == 2)
        #expect(issue.firstProperty == .init(offset: (records as NSString).range(of: #""a""#).location, line: 2, column: 2))
    }

    @Test func formattingGrammarPreservesOriginalNumbersAndKeySpellings() async throws {
        let wide = #"{"item": 1e800, "item": -123456789012345678901234567890e+99999999999999999}"#
        #expect(try Self.validGrammar(Array(wide.utf8), allowsComments: false))
        guard case .checked(let issues, false) = try LocalJSONCheck.check(wide, allowsComments: false) else {
            Issue.record("Expected the explicit document check to flag the repeated key"); return
        }
        #expect(issues.first?.message.contains("repeats") == true)
        let number = "123456789012345678901234567890e+99999999999999999"
        let validLine = "[\(number)]"
        #expect(try LocalJSONCheck.check(validLine, allowsComments: false) == .checked(issues: [], moreIssues: false))
        #expect(try LocalJSONCheck.checkJSONLines(validLine + "\n" + number) == .checked(issues: [], moreIssues: false))
        guard case .unavailable = try LocalJSONCheck.check(validLine, allowsComments: false, schema: #"{"type":"array"}"#) else {
            Issue.record("Numeric schema evaluation must keep its exact comparison limits"); return
        }
        let fix = try LocalJSONCheck.singleDelimiterRepair(in: "{\"number\" \(number)}", allowsComments: false)
        #expect(fix?.delimiter == .colon && fix?.offset == 9)
        for malformed in ["[1e800,]", "{,}", "[-01]", "[1e+]", "[1.e7]", #""\j""#, "{\"a\": 12 /* no */ }"] {
            #expect(try !Self.validGrammar(Array(malformed.utf8), allowsComments: false))
        }
        #expect(try Self.validGrammar(Array("[1e800, /* note */]".utf8), allowsComments: true))
        let incomplete = #"{"🧭":1,"🧭":2,"port" 8080}"#
        guard case .checked(let issues, false) = try LocalJSONCheck.checkGrammar(Array(incomplete.utf8), allowsComments: false) else {
            Issue.record("Expected the exact grammar issue after repeated names"); return
        }
        #expect(issues.first?.offset == NSMaxRange((incomplete as NSString).range(of: #""port""#)))
        #expect(issues.first?.missingDelimiter == .colon)
        let (withinLimit, aboveLimit) = try await Task.detached {
            let depth = 512
            let nested = String(repeating: "{\"p\":", count: depth) + "0" + String(repeating: "}", count: depth)
            return (try Self.validGrammar(Array(nested.utf8), allowsComments: false),
                    try Self.validGrammar(Array("[\(nested)]".utf8), allowsComments: false))
        }.value
        #expect(withinLimit)
        #expect(!aboveLimit)
    }

    @Test func aSupersededLiveCheckCancelsDuringTokenization() throws {
        let text = "[\"" + String(repeating: "x", count: 40_000) + "\"]"
        var polls = 0
        #expect(throws: CancellationError.self) {
            try LocalJSONCheck.check(text, allowsComments: false, schema: "true", cancelled: {
                polls += 1
                return polls == 8
            })
        }
        #expect(polls == 8)
    }

    @Test func validatesLocalReferencesPropertiesAndArrayItems() throws {
        let schema = """
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "$defs": {"a/b": {"type": "integer"}},
          "properties": {
            "targets": {"type": "array", "items": {"$ref": "#/$defs/a~1b"}}
          },
          "required": ["targets", "format"], "additionalProperties": false
        }
        """
        let source = """
        {
          "targets": [1, false, 3],
          "extra": "unused"
        }
        """
        let result = try LocalJSONCheck.check(source, allowsComments: false, schema: schema)
        guard case .checked(let issues, false) = result else { Issue.record("Expected schema findings"); return }
        #expect(issues.count == 3)
        #expect(issues.map(\.line) == [1, 2, 3])
        #expect(issues[1].offset == (source as NSString).range(of: "false").location)
    }

    @Test func multipleOfUsesExactDecimalArithmeticAcrossChecksAndSuggestions() throws {
        let schema = #"{"items":{"multipleOf":0.06}}"#
        let draft = "[0,-1.2,3,3e100000,0.18000000000000001,0.01,1e-100000]"
        guard case .checked(let issues, false) = try LocalJSONCheck.check(draft, allowsComments: false, schema: schema) else {
            Issue.record("Expected exact divisibility findings"); return
        }
        #expect(issues.map(\.offset) == ["0.18000000000000001", "0.01", "1e-100000"].map {
            (draft as NSString).range(of: $0).location
        })
        let largeDivisor = #"{"items":{"multipleOf":999999999999999989}}"#
        let largeDraft = "[1999999999999999978,1e100000]"
        guard case .checked(let largeIssues, false) = try LocalJSONCheck.check(largeDraft, allowsComments: false,
            schema: largeDivisor) else { Issue.record("Expected a large-coefficient check"); return }
        #expect(largeIssues.map(\.offset) == [(largeDraft as NSString).range(of: "1e100000").location])

        let choices = #"{"multipleOf":0.1,"enum":[0.3,0.30000000000000004,0.4]}"#
        guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: "null",
            selection: .init(location: 0, length: 4), allowsComments: false, schema: choices) else {
            Issue.record("Expected completion to check the same divisor"); return
        }
        #expect(plan.candidates.map(\.replacement) == ["0.3", "0.4"])
        for divisor in ["0", "-0.1", "9999999999999999989"] {
            guard case .unavailable = try LocalJSONCheck.check("1", allowsComments: false,
                schema: "{\"multipleOf\":\(divisor)}") else {
                Issue.record("Accepted an invalid or over-limit divisor"); continue
            }
        }
    }

    @Test func namedSchemaReferencesSupportChecksAndCompletion() throws {
        let schema = """
        {"properties":{"id":{"$ref":"#%5Fitem-id.v1"}},
         "$defs":{"item":{"$anchor":"_item-id.v1","type":"string","format":"uuid","default":"local-item"}}}
        """
        let prepared = try LocalJSONCheck.prepareSchema(schema)
        #expect(try LocalJSONCheck.check(#"{"id":"local-item"}"#, allowsComments: false, preparedSchema: prepared)
            == .checked(issues: [], moreIssues: false))

        let draft = #"{"id":false}"#
        let selection = (draft as NSString).range(of: "false")
        let check = try LocalJSONCheck.check(draft, allowsComments: false, preparedSchema: prepared)
        #expect(check == (try LocalJSONCheck.check(draft, allowsComments: false, schema: schema)))
        guard case .checked(let issues, false) = check,
              case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: draft, selection: selection,
                allowsComments: false, preparedSchema: prepared) else { Issue.record("Expected anchored checks and suggestions"); return }
        #expect(issues.count == 1 && issues.first?.offset == selection.location)
        #expect(plan.range == selection && plan.candidates.map(\.replacement) == [#""local-item""#])
        #expect(plan.candidates.first?.summary == "Format · uuid")
        #expect(try LocalJSONCheck.check(#"{"id":"local-item"}"#, allowsComments: false, preparedSchema: prepared)
            == .checked(issues: [], moreIssues: false))
    }

    @Test func schemaDetailsFollowSelectionThroughEscapedKeysAndActiveRules() throws {
        let prepared = try LocalJSONCheck.prepareSchema(#"""
        {"properties":{"items~1":{"items":{"properties":{"enabled":{"type":"boolean"}},
          "if":{"properties":{"enabled":{"const":true}},"required":["enabled"]},
          "then":{"properties":{"🧭/name":{"$ref":"#text"}}},
          "else":{"properties":{"🧭/name":{"type":"integer","description":"Inactive ID"}}}
        }}},"$defs":{"name":{"$anchor":"text","type":"string","description":"Shown\n in menus","default":"Local name","deprecated":true}}}
        """#)
        let draft = #"{"items~1":[{"enabled":true,"🧭/name":"Reading"},{"enabled":false,"🧭/name":42}],/* local */}"#
        let text = draft as NSString
        for selection in [text.range(of: #""🧭/name""#), text.range(of: #""Reading""#)] {
            guard case .available(let details) = try LocalJSONSchemaCompletion.details(in: draft, selection: selection,
                allowsComments: true, preparedSchema: prepared) else { Issue.record("Expected referenced details"); return }
            #expect(details.pointer == "/items~01/0/🧭~1name")
            #expect(details.types == ["string"] && details.summary == "Shown in menus")
            #expect(details.declaredDefault == #""Local name""# && details.deprecated)
        }
        guard case .available(let other) = try LocalJSONSchemaCompletion.details(in: draft, selection: text.range(of: "42"),
            allowsComments: true, preparedSchema: prepared) else { Issue.record("Expected alternate details"); return }
        #expect(other.pointer == "/items~01/1/🧭~1name" && other.types == ["integer"] && other.summary == "Inactive ID")
        #expect(other.declaredDefault == nil && !other.deprecated)
        guard case .unavailable = try LocalJSONSchemaCompletion.details(in: draft, selection: text.range(of: "42"),
            allowsComments: false, preparedSchema: prepared) else { Issue.record("Strict JSON accepted comments"); return }
    }

    @Test func namedSchemaReferencesRejectAmbiguousOrUnavailableRules() throws {
        for schema in [
            ##"{"$defs":{"a":{"$anchor":"same"},"b":{"$anchor":"same"}},"$ref":"#same"}"##,
            #"{"$anchor":"folder/name"}"#,
            ##"{"$ref":"#missing","default":{"$anchor":"missing"}}"##,
            ##"{"$anchor":"same","$ref":"https://example.invalid/schema#same"}"##,
            #"{"$defs":{"nested":{"$id":"nested.json","$anchor":"name"}}}"#,
            ##"{"$anchor":"self","$ref":"#self"}"##,
            #"{"format":false}"#
        ] {
            guard case .unavailable = try LocalJSONCheck.check("true", allowsComments: false, schema: schema) else {
                Issue.record("Accepted a schema with an unavailable rule"); continue
            }
        }
    }

    @Test func pointersRespectUnicodeEscapedKeysAndExactArrayIndices() throws {
        let text = #"  {"a/b":[0,{"~":"🧭", "":"Empty"}],"":"Root key", "e\u0301":true, "é":false}"#
        func locate(_ path: String, in source: String? = nil, allowsComments: Bool = false) throws -> LocalJSONPointer.Lookup<Int> {
            try #require(LocalJSONPointer(path)).location(in: source ?? text, allowsComments: allowsComments)
        }
        let source = text as NSString
        #expect(try locate("") == .found(2))
        #expect(try locate("/") == .found(source.range(of: #""Root key""#).location))
        #expect(try locate("/a~1b/1/~0") == .found(source.range(of: #""🧭""#).location))
        #expect(try locate("/a~1b/1/") == .found(source.range(of: #""Empty""#).location))
        #expect(try locate("/e\u{0301}") == .found(source.range(of: "true").location))
        #expect(try locate("/é") == .found(source.range(of: "false").location))
        let fragment = try #require(LocalJSONPointer(uriFragment: "#/%C3%A9"))
        #expect(try fragment.location(in: text, allowsComments: false) == .found(source.range(of: "false").location))
        #expect(LocalJSONPointer(uriFragment: "#/%FF") == nil)
        #expect(LocalJSONPointer(uriFragment: "schema.json#/%C3%A9") == nil)
        for path in ["/a~1b/01", "/a~1b/-1", "/a~1b/+1", "/a~1b/-", "/other"] {
            #expect(try locate(path) == .missing)
        }
        for path in ["a", "/a~", "/a~2", String(repeating: "/", count: 65)] {
            #expect(LocalJSONPointer(path) == nil)
        }
        #expect(try locate("/", in: #"{"":1,"":2}"#) == .invalidDocument)
        let commented = "{ /* label */ \"𐐷\":4,}"
        #expect(try locate("/𐐷", in: commented) == .invalidDocument)
        #expect(try locate("/𐐷", in: commented, allowsComments: true)
            == .found((commented as NSString).range(of: "4").location))
        func covering(_ range: NSRange) throws -> LocalJSONPointer.Lookup<String> {
            try LocalJSONPointer.containing(range, in: text, allowsComments: false)
        }
        for (selected, path) in [(#""a/b""#, "/a~1b"), (#""🧭""#, "/a~1b/1/~0"),
                                 (#""🧭", "":"Empty""#, "/a~1b/1"), (#""Root key""#, "/"),
                                 ("false", "/é"), ("{", "")] {
            #expect(try covering(source.range(of: selected)) == .found(path))
        }
        #expect(try covering(.init(location: 1, length: 0)) == .missing)
        #expect(try covering(.init(location: NSNotFound, length: 0)) == .missing)
    }

    @Test func schemaReferenceNavigationUsesTheSelectedKeywordAndExactLocalResource() throws {
        let draft = """
        {
          // Generated schema references.
          "$defs": {"socket/🧭": {"$anchor": "socket", "type": "string"}},
          "properties": {
            "pointer": {"$ref": "#/$defs/socket~1%F0%9F%A7%AD"},
            "anchor": {"$ref": "#socket"},
          },
          "const": {"$ref": "#exampleOnly"}
        }
        """
        let source = draft as NSString
        let target = source.range(of: #"{"$anchor": "socket""#).location
        for text in ["#/$defs/socket~1%F0%9F%A7%AD", "#socket"] {
            #expect(try LocalJSONCheck.locateSchemaReference(at: source.range(of: text), in: draft, allowsComments: true) == .found(target))
        }
        #expect(try LocalJSONCheck.locateSchemaReference(at: source.range(of: "#exampleOnly"), in: draft, allowsComments: true) == .noReference)
        for external in [
            ##"{"$ref":"https://example.invalid/schema.json#rule"}"##,
            ##"{"$defs":{"child":{"$id":"nested.json","$ref":"#"}}}"##,
            ##"{"$defs":{"a":{"$anchor":"same"},"b":{"$anchor":"same"}},"$ref":"#same"}"##,
        ] {
            let position = (external as NSString).range(of: #""$ref""#)
            guard case .unavailable = try LocalJSONCheck.locateSchemaReference(at: position, in: external, allowsComments: false) else {
                Issue.record("An unsupported or ambiguous resource accepted the reference")
                continue
            }
        }
    }

    @Test func documentPointerFollowsOnlyTheSelectedLocalReference() throws {
        let draft = """
        {
          // A source pointer can be used outside a JSON Schema.
          "data": [{"a/~ 🧭": 987}],
          "selected": {"$ref": "#/data/0/a~1~0%20%F0%9F%A7%AD"},
          "whole": {"$ref": "#"},
          "external": {"$ref": "neighbor.json#/data/0"},
          "leadingZero": {"$ref": "#/data/00"},
          "other": "#/data/0",
        }
        """
        let source = draft as NSString
        func follow(_ selection: String) throws -> LocalJSONPointer.Lookup<Int> {
            try LocalJSONPointer.referencedValue(at: source.range(of: selection), in: draft, allowsComments: true)
        }
        #expect(try follow("#/data/0/a~1~0%20%F0%9F%A7%AD") == .found(source.range(of: "987").location))
        #expect(try follow(#""$ref""#) == .found(source.range(of: "987").location))
        #expect(try follow("\"#\"") == .found(0))
        for unavailable in ["neighbor.json#/data/0", "#/data/00", "\"other\"", "source pointer"] {
            #expect(try follow(unavailable) == .missing)
        }
        let duplicate = ##"{"data":1,"data":2,"$ref":"#/data"}"##
        let selection = (duplicate as NSString).range(of: "#/data")
        #expect(try LocalJSONPointer.referencedValue(at: selection, in: duplicate, allowsComments: false) == .invalidDocument)
    }

    @Test func documentPointerFindsOnlyExactReferencesInThisDraft() throws {
        let draft = ##"""
        {
          "title": "A Unicode 🧭",
          "data": [{"a/~": 987}],
          "first": {"$ref": "#/data/0/a~1~0"},
          "second": {"\u0024ref": "#%2Fdata/0/a~1~0"},
          "otherFile": {"$ref": "other.json#/data/0/a~1~0"},
          "otherValue": {"$ref": "#/data/00/a~1~0"},
          "prose": "#/data/0/a~1~0",
          // "$ref": "#/data/0/a~1~0"
          "root": {"$ref": "#"},
        }
        """##
        let source = draft as NSString
        func find(_ selection: NSRange, in text: String = draft) throws -> LocalJSONPointer.Lookup<LocalJSONPointer.References> {
            try LocalJSONPointer.references(to: selection, in: text, allowsComments: true)
        }
        let first = source.range(of: ##""#/data/0/a~1~0""##)
        let second = source.range(of: ##""#%2Fdata/0/a~1~0""##)
        let expected: [(NSRange, [NSRange])] = [
            (source.range(of: "987"), [first, second]),
            (source.range(of: #""a/~""#), [first, second]),
            (.init(location: 0, length: 0), [source.range(of: "\"#\"")]),
            (source.range(of: "A Unicode"), []),
        ]
        for (selection, wanted) in expected {
            guard case .found(let result) = try find(selection) else {
                Issue.record("Expected a checked draft selection")
                continue
            }
            #expect(result.ranges == wanted && !result.hasMore)
        }
        let duplicate = ##"{"x":1,"x":2,"$ref":"#/x"}"##
        #expect(try find(.init(location: 0, length: 0), in: duplicate) == .invalidDocument)
        let many = "[" + Array(repeating: ##"{"$ref":"#"}"##, count: 129).joined(separator: ",") + "]"
        guard case .found(let result) = try find(.init(location: 0, length: 0), in: many) else {
            Issue.record("Expected checked, bounded root references"); return
        }
        #expect(result.hasMore && result.ranges.count == 128 && result.ranges.first == .init(location: 9, length: 3))
    }

    @Test func schemaPropertyCompletionUsesTheActualObjectAndPreservesValues() throws {
        let schema = """
        {"$defs":{"service":{"properties":{"name":{"type":"string"},"port":{"$ref":"#/$defs/port"},"path":true},
                                  "required":["port"]}, "port":{"type":"integer","default":9007199254740993,
                                  "description":"Listen port\\n  for the process."}},
         "properties":{"services":{"items":{"$ref":"#/$defs/service"}}}}
        """
        let draft = "{\"services\":[{\"name\":\"Orion 🧭\", \"p\n}]}"
        let source = draft as NSString
        let key = source.range(of: "\"p")
        guard case .suggestions(let insertion) = try LocalJSONSchemaCompletion.suggest(in: draft,
            selection: .init(location: NSMaxRange(key), length: 0), allowsComments: false, schema: schema) else {
            Issue.record("Expected suggestions inside the incomplete nested key"); return
        }
        #expect(insertion.kind == .property && insertion.range == key)
        #expect(insertion.candidates.map(\.name) == ["port", "path"])
        #expect(insertion.candidates.first?.required == true)
        let proposed = try #require(insertion.candidates.first)
        #expect(proposed.replacement == "\"port\": null")
        #expect(proposed.types == ["integer"] && proposed.summary == "Listen port for the process.")
        #expect((proposed.replacement as NSString).substring(with: proposed.selectionInReplacement) == "null")
        let withDefault = proposed.insertingDeclaredDefault()
        #expect(withDefault.replacement == "\"port\": 9007199254740993")
        #expect((withDefault.replacement as NSString).substring(with: withDefault.selectionInReplacement) == "9007199254740993")
        let changing = "{\"services\":[{\"p\":321,\"path\":\"home\"}]}"
        let existing = (changing as NSString).range(of: "\"p\"")
        guard case .suggestions(let replacement) = try LocalJSONSchemaCompletion.suggest(in: changing,
            selection: .init(location: existing.location + 2, length: 0), allowsComments: false, schema: schema) else {
            Issue.record("Expected replacement for the existing key"); return
        }
        #expect(replacement.range == existing)
        #expect(replacement.candidates.map(\.replacement) == ["\"port\""])
        #expect(replacement.candidates.first?.declaredPropertyDefault == nil)
        #expect((changing as NSString).replacingCharacters(in: replacement.range,
            with: replacement.candidates[0].replacement).contains("\"port\":321"))
        let unsupported = try LocalJSONSchemaCompletion.suggest(in: "{ }", selection: .init(location: 2, length: 0), allowsComments: false,
            schema: #"{"$ref":"https://example.invalid/schema"}"#)
        guard case .unavailable = unsupported else { Issue.record("External reference did not refuse"); return }
    }

    @Test func schemaPropertyDefaultRequiresAConsistentValidScalar() throws {
        let schema = #"""
            {"properties":{
              "repeated":{"allOf":[{"type":"integer","default":7},{"minimum":4,"default":7}]},
              "contradicted":{"allOf":[{"type":"integer","default":7},{"minimum":8}]},
              "ambiguous":{"allOf":[{"default":7},{"default":8}]},
              "container":{"type":"array","default":[]},
              "quoted":{"type":"string","default":"Text \u00e9"}
            }}
            """#
        guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: "{ }",
            selection: .init(location: 2, length: 0), allowsComments: false, schema: schema) else {
            Issue.record("Expected new property suggestions")
            return
        }
        let defaults = Dictionary(uniqueKeysWithValues: plan.candidates.compactMap { candidate in
            candidate.declaredPropertyDefault.map { (candidate.name, $0) }
        })
        #expect(plan.candidates.count == 5)
        #expect(defaults == ["repeated": "7", "quoted": #""Text \u00e9""#])
    }

    @Test func schemaValueCompletionReusesLeafRulesAndKeepsExactScalars() throws {
        let schema = """
        {"$defs":{"mode":{"enum":["true",true,"debug","production","debug"],"default":"production","title":"Logging mode"}},
         "properties":{"options":{"prefixItems":[{"$ref":"#/$defs/mode","type":"string"},{"type":"boolean","default":"invalid"}]},
                       "precise":{"const":9007199254740993}}}
        """
        let document = #"{"name":"🧭","options":[null,false],"precise":null}"#
        let source = document as NSString
        let first = source.range(of: "null")
        let second = source.range(of: "false")
        let last = source.range(of: "null", options: .backwards)
        for (selection, expected) in [(first, [#""production""#, #""true""#, #""debug""#]),
                                      (second, ["true", "false"]), (last, ["9007199254740993"])] {
            guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: document, selection: selection,
                allowsComments: false, schema: schema) else { Issue.record("Expected value suggestions"); continue }
            #expect(plan.kind == .value && plan.range == selection)
            #expect(plan.candidates.map(\.replacement) == expected)
            #expect(plan.candidates.filter(\.isDefault).map(\.replacement) == (selection == first ? [#""production""#] : []))
            if selection == first { #expect(plan.candidates.first?.summary == "Logging mode") }
        }
        guard case .suggestions(let preciseDefault) = try LocalJSONSchemaCompletion.suggest(in: "null",
            selection: .init(location: 0, length: 4), allowsComments: false,
            schema: #"{"type":"integer","default":9007199254740993}"#) else {
            Issue.record("Expected validated scalar default without an enum"); return
        }
        #expect(preciseDefault.candidates.first?.replacement == "9007199254740993")
        #expect(preciseDefault.candidates.first?.isDefault == true)
        guard case .suggestions(let examplePlan) = try LocalJSONSchemaCompletion.suggest(in: "null",
            selection: .init(location: 0, length: 4), allowsComments: false,
            schema: #"{"type":"integer","minimum":1,"default":1e0,"examples":[1,0.5,0,9007199254740993,[2],9007199254740993]}"#) else {
            Issue.record("Expected validated and deduplicated scalar examples"); return
        }
        #expect(examplePlan.candidates.map(\.replacement) == ["1e0", "9007199254740993"])
        #expect(examplePlan.candidates.map(\.hint) == [.defaultValue, .example])
        let partial = #"{"options":["pr",false]}"#
        let prefix = (partial as NSString).range(of: #""pr""#)
        guard case .suggestions(let typed) = try LocalJSONSchemaCompletion.suggest(in: partial,
            selection: .init(location: NSMaxRange(prefix) - 1, length: 0), allowsComments: false, schema: schema) else {
            Issue.record("Expected a completion for the string prefix"); return
        }
        #expect(typed.range == prefix && typed.candidates.map(\.replacement) == [#""production""#])
        let tooWide = NSRange(location: first.location, length: NSMaxRange(second) - first.location)
        guard case .unavailable = try LocalJSONSchemaCompletion.suggest(in: document, selection: tooWide,
            allowsComments: false, schema: schema) else { Issue.record("Accepted a selection crossing values"); return }
    }

    @Test func schemaArrayCompletionOmitsOnlyScalarsUsedByUniqueSiblings() throws {
        let schema = """
        {"$defs":{"modes":{"items":{"enum":[1,2,"🧭","fast"],"default":1}},
         "distinct":{"$ref":"#/$defs/modes","uniqueItems":true}},
         "properties":{"first":{"$ref":"#/$defs/distinct"},"second":{"$ref":"#/$defs/modes"}}}
        """
        let draft = #"{"first":[1e0,"\uD83E\uDDED",2],"second":[1e0,"🧭",null]}"#
        let source = draft as NSString
        let currentItem = source.range(of: "2]")
        let unconstrained = source.range(of: "null")
        for (selection, expected) in [(NSRange(location: currentItem.location, length: 1), ["2", #""fast""#]),
                                      (unconstrained, ["1", "2", #""🧭""#, #""fast""#])] {
            guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: draft, selection: selection,
                allowsComments: false, schema: schema) else { Issue.record("Expected array value suggestions"); continue }
            #expect(plan.range == selection)
            #expect(plan.candidates.map(\.replacement) == expected)
        }
    }

    @Test func schemaCompletionCombinesApplicableRules() throws {
        let schema = ##"""
        {"$defs":{"mode":{"enum":["development","production"]}},
         "properties":{"settings":{"allOf":[
           {"properties":{"mode":{"$ref":"#/$defs/mode","enum":["production","preview"]},"mount":true}},
           {"additionalProperties":false,"required":["mode"],
            "properties":{"mode":{"type":"string"},"port":{"type":"integer"},"timeout":true}}
         ]}}}
        """##
        let object = #"{"settings":{ }}"#
        guard case .suggestions(let properties) = try LocalJSONSchemaCompletion.suggest(in: object,
              selection: .init(location: object.utf16.count - 2, length: 0), allowsComments: false, schema: schema) else {
            Issue.record("Expected property suggestions from the combined rule"); return
        }
        #expect(properties.candidates.map(\.name) == ["mode", "port", "timeout"])
        #expect(properties.candidates.filter(\.required).map(\.name) == ["mode"])

        let draft = #"{"settings":{"mode":null}}"#
        let selection = (draft as NSString).range(of: "null")
        guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: draft,
              selection: selection, allowsComments: false, schema: schema) else {
            Issue.record("Expected the shared value choice from both enum rules"); return
        }
        #expect(plan.candidates.map(\.replacement) == [#""production""#])
        let value = try #require(plan.candidates.first)
        let completed = (draft as NSString).replacingCharacters(in: plan.range, with: value.replacement)
        #expect(try LocalJSONCheck.check(completed, allowsComments: false, schema: schema) == .checked(issues: [], moreIssues: false))

        let array = "[null]"
        let tuple = #"{"allOf":[{"prefixItems":[{"enum":[1,2,3]}]},{"items":{"minimum":2,"default":3}}]}"#
        guard case .suggestions(let items) = try LocalJSONSchemaCompletion.suggest(in: array,
              selection: .init(location: 1, length: 4), allowsComments: false, schema: tuple) else {
            Issue.record("Expected suggestions for the combined array item"); return
        }
        #expect(items.candidates.map(\.replacement) == ["3", "2"])
        #expect(items.candidates.first?.isDefault == true)
    }

    @Test func movingJSONMembersKeepsSourceSpellingAndSelection() throws {
        let draft = """
        {
          "fixed": 0,
          "target" /* belongs to the property */ : ["🧭", 1e800],
          "next": null,
          "last": true,
        }
        """
        let source = draft as NSString
        let key = source.range(of: #""target""#)
        guard case .move(let property) = try LocalJSONCheck.prepareSiblingMove(in: draft, selection: key,
            direction: .later, allowsComments: true) else { Issue.record("Expected a property move"); return }
        let reordered = source.replacingCharacters(in: property.range, with: property.text)
        let expected = draft.replacingOccurrences(of: "  \"target\" /* belongs to the property */ : [\"🧭\", 1e800],\n  \"next\": null,",
            with: "  \"next\": null,\n  \"target\" /* belongs to the property */ : [\"🧭\", 1e800],")
        #expect(reordered.utf8.elementsEqual(expected.utf8))
        #expect((reordered as NSString).substring(with: property.selection) == #""target""#)
        guard case .move(let restore) = try LocalJSONCheck.prepareSiblingMove(in: reordered, selection: property.selection,
            direction: .earlier, allowsComments: true) else { Issue.record("Expected the inverse move"); return }
        #expect((reordered as NSString).replacingCharacters(in: restore.range, with: restore.text).utf8.elementsEqual(draft.utf8))
        #expect(restore.selection == key)

        let emoji = source.range(of: "🧭")
        guard case .move(let array) = try LocalJSONCheck.prepareSiblingMove(in: draft, selection: emoji,
            direction: .later, allowsComments: true) else { Issue.record("Expected the innermost array item move"); return }
        #expect(array.text.utf8.elementsEqual(#"1e800, "🧭""#.utf8))
        #expect((source.replacingCharacters(in: array.range, with: array.text) as NSString).substring(with: array.selection) == "🧭")
    }

    @Test func movingJSONMembersRefusesUnassignedCommentsAndInvalidOrMissingItems() throws {
        for document in ["[/* leading */1,2]", "[1, /* between */ 2]", "[1,2 /* trailing */]",
                         "[1,2, /* before adjacent */ 3]"] {
            let selected = (document as NSString).range(of: "1")
            #expect(try LocalJSONCheck.prepareSiblingMove(in: document, selection: selected, direction: .later,
                allowsComments: true) == .unavailable(.attachedComment))
        }
        #expect(try LocalJSONCheck.prepareSiblingMove(in: "[1 2]", selection: .init(location: 1, length: 0), direction: .later,
            allowsComments: false) == .unavailable(.invalidDocument))
        #expect(try LocalJSONCheck.prepareSiblingMove(in: "[1,2]", selection: .init(location: 1, length: 0), direction: .earlier,
            allowsComments: false) == .unavailable(.edge))
        #expect(try LocalJSONCheck.prepareSiblingMove(in: "[1,2]", selection: .init(location: 1, length: 3), direction: .later,
            allowsComments: false) == .unavailable(.noItem))
    }

    @Test func delimiterRepairChangesOnlyOnePunctuationMarkAndRequiresACompleteResult() throws {
        let missingColon = #"{"🧭" true}"#
        let colonPlan = try LocalJSONCheck.singleDelimiterRepair(in: missingColon, allowsComments: false)
        let colon = try #require(colonPlan)
        #expect(colon.delimiter == .colon)
        #expect((missingColon as NSString).replacingCharacters(in: .init(location: colon.offset, length: 0),
            with: colon.delimiter.rawValue) == #"{"🧭": true}"#)
        let missingComma = "[{\"key\": \"🧭\"} /* keep the explanation */\n false]"
        let commaPlan = try LocalJSONCheck.singleDelimiterRepair(in: missingComma, allowsComments: true)
        let comma = try #require(commaPlan)
        #expect(comma.delimiter == .comma)
        #expect((missingComma as NSString).replacingCharacters(in: .init(location: comma.offset, length: 0),
            with: comma.delimiter.rawValue) == "[{\"key\": \"🧭\"}, /* keep the explanation */\n false]")
        let missingBrace = "{\"set\":[1,2]\r\n"
        let bracePlan = try LocalJSONCheck.singleDelimiterRepair(in: missingBrace, allowsComments: false)
        let brace = try #require(bracePlan)
        #expect(brace.delimiter == .closingBrace)
        #expect((missingBrace as NSString).replacingCharacters(in: .init(location: brace.offset, length: 0),
            with: brace.delimiter.rawValue) == "{\"set\":[1,2]}\r\n")
        let missingBracket = "[\"🧭\", // keep as a trailing comment\n"
        let bracketPlan = try LocalJSONCheck.singleDelimiterRepair(in: missingBracket, allowsComments: true)
        let bracket = try #require(bracketPlan)
        #expect(bracket.delimiter == .closingBracket)
        #expect((missingBracket as NSString).replacingCharacters(in: .init(location: bracket.offset, length: 0),
            with: bracket.delimiter.rawValue) == "[\"🧭\",] // keep as a trailing comment\n")
        #expect(try LocalJSONCheck.singleDelimiterRepair(in: "{", allowsComments: false)?.offset == 1)
        for draft in [missingComma, missingBracket, "[0,", "{\"nested\":[4", #"{"a" true "b": 2}"#,
                      #"{"a": "unfinished}"#, #"{"a": true}"#] {
            #expect(try LocalJSONCheck.singleDelimiterRepair(in: draft, allowsComments: false) == nil)
        }
    }

    @Test func strictTrailingCommaMarksAndRepairsOnlyTheSeparator() throws {
        for (draft, expected) in [("{\"area\":\"🧭\",\r\n}", "{\"area\":\"🧭\"\r\n}"), ("[\n  \"🧭\",\n]", "[\n  \"🧭\"\n]")] {
            let plain = draft as NSString
            let comma = plain.range(of: ",")
            guard case .checked(let issues, false) = try LocalJSONCheck.check(draft, allowsComments: false) else {
                Issue.record("Expected strict trailing-comma diagnostic"); continue
            }
            let issue = try #require(issues.first)
            #expect(issues.count == 1 && issue.offset == comma.location && issue.message == "Remove the trailing comma.")
            let proposed = try LocalJSONCheck.singlePunctuationRepair(in: draft, allowsComments: false)
            let repair = try #require(proposed)
            #expect(repair == issue.punctuationRepair && repair.kind == .removeTrailingComma)
            #expect(plain.replacingCharacters(in: .init(location: repair.offset, length: 1), with: "") == expected)
            #expect(try LocalJSONCheck.singleDelimiterRepair(in: draft, allowsComments: false) == nil)
            #expect(try LocalJSONCheck.check(draft, allowsComments: true) == .checked(issues: [], moreIssues: false))
            #expect(try LocalJSONCheck.singlePunctuationRepair(in: draft, allowsComments: true) == nil)
        }
        for draft in ["[[0,],]", "[0,] false", "[ ,]", "[0,,]"] {
            #expect(try LocalJSONCheck.singlePunctuationRepair(in: draft, allowsComments: false) == nil)
        }
    }

    @Test func schemaValuesCompareExactlyAndBooleanIsNotANumber() throws {
        let schema = #"{"const":{"values":[1e1,-0,9007199254740993,true]}}"#
        let exact = try LocalJSONCheck.check(#"{"values":[10.0,0,9007199254740993,true]}"#, allowsComments: false, schema: schema)
        #expect(exact == .checked(issues: [], moreIssues: false))
        for text in [#"{"values":[10,0,9007199254740992,true]}"#, #"{"values":[10,0,9007199254740993,1]}"#] {
            let result = try LocalJSONCheck.check(text, allowsComments: false, schema: schema)
            guard case .checked(let issues, false) = result else { Issue.record("Expected a constant mismatch"); continue }
            #expect(issues.count == 1)
        }
        let length = try LocalJSONCheck.check(#""🚀e\u0301""#, allowsComments: false, schema: #"{"minLength":3,"maxLength":3}"#)
        #expect(length == .checked(issues: [], moreIssues: false))
    }

    @Test func schemaUniqueItemsCompareValuesAndPointToRepeatedItems() throws {
        let draft = #"""
        [
          "🧭", 1, true, "1",
          1e0,
          {"number":[0],"name":"🧭"},
          {"name":"\uD83E\uDDED","number":[-0.00]},
          "\u00E9", "e\u0301"
        ]
        """#
        let enabled = #"{"uniqueItems":true}"#
        guard case .checked(let issues, false) = try LocalJSONCheck.check(draft, allowsComments: false, schema: enabled) else {
            Issue.record("Expected duplicate array values"); return
        }
        let source = draft as NSString
        #expect(issues.map(\.line) == [3, 5])
        #expect(issues.map(\.offset) == [source.range(of: "1e0").location, source.range(of: #"{"name":"\uD83E\uDDED"#).location])
        #expect(issues.allSatisfy { $0.message.contains("repeats an earlier value") })
        #expect(try LocalJSONCheck.check(draft, allowsComments: false, schema: #"{"uniqueItems":false}"#) == .checked(issues: [], moreIssues: false))
        #expect(try LocalJSONCheck.check(#"{"a":1}"#, allowsComments: false, schema: enabled) == .checked(issues: [], moreIssues: false))
        guard case .unavailable = try LocalJSONCheck.check("[]", allowsComments: false, schema: #"{"uniqueItems":1}"#) else {
            Issue.record("Accepted a non-Boolean uniqueItems rule"); return
        }
    }

    @Test func refusesUnsupportedRulesAndBoundsFindings() throws {
        let rejected = [
            #"{"$ref":"https://example.invalid/schema.json"}"#,
            ##"{"$defs":{"item":true},"$ref":"#/$defs/item~2"}"##,
            ##"{"$ref":"#"}"##,
            #"{"properties":{"unused":{"pattern":"x"}}}"#,
            #"{"type":"unknown"}"#,
            ##"{"const":true,"$ref":"#/const"}"##
        ]
        for schema in rejected {
            guard case .unavailable = try LocalJSONCheck.check("{}", allowsComments: false, schema: schema) else {
                Issue.record("An unsupported or invalid schema was accepted")
                continue
            }
        }
        let array = "[" + Array(repeating: "null", count: 32).joined(separator: ",") + "]"
        let bounded = try LocalJSONCheck.check(array, allowsComments: false, schema: #"{"items":false}"#)
        guard case .checked(let issues, true) = bounded else { Issue.record("Expected a bounded result"); return }
        #expect(issues.count == 24)
        let deeplyNested = String(repeating: "[", count: 80) + "0" + String(repeating: "]", count: 80)
        guard case .unavailable = try LocalJSONCheck.check(deeplyNested, allowsComments: false) else {
            Issue.record("The check exceeded its nesting limit"); return
        }
    }

    @Test func schemaNumericBoundsRetainExactPrecision() throws {
        let cases: [(String, String, Bool)] = [
            ("9007199254740992", #"{"minimum":9007199254740993}"#, false),
            ("9.007199254740993e15", #"{"minimum":9007199254740993}"#, true),
            ("1.000001", #"{"maximum":1}"#, false),
            ("-2.0001", #"{"exclusiveMaximum":-2}"#, true),
            ("-2.0", #"{"exclusiveMaximum":-2}"#, false),
            ("1e-900", #"{"exclusiveMinimum":0}"#, true),
            ("-1e-900", #"{"minimum":0}"#, false),
            ("-0.00", #"{"maximum":0}"#, true),
            ("true", #"{"minimum":2}"#, true)
        ]
        for (text, schema, expected) in cases {
            let result = try LocalJSONCheck.check(text, allowsComments: false, schema: schema)
            guard case .checked(let issues, false) = result else { Issue.record("Expected a numeric check"); return }
            #expect(issues.isEmpty == expected)
            #expect((issues.first?.offset ?? 0) == 0)
        }
        guard case .unavailable = try LocalJSONCheck.check("1", allowsComments: false, schema: #"{"maximum":"1"}"#) else {
            Issue.record("Expected the schema to refuse a nonnumeric limit"); return
        }
    }

    @Test func schemaDependenciesAndPropertyNamesUseKeysAndWholeObjects() throws {
        let schema = """
        {"propertyNames":{"minLength":2},"required":["port"],
         "dependentRequired":{"tls":["cert","port"],"key":["cert"]},
         "dependentSchemas":{"tls":{"properties":{"port":{"minimum":443}}}}}
        """
        let source = #"{"tls":false,"key":null,"x":true}"#
        guard case .checked(let issues, false) = try LocalJSONCheck.check(source, allowsComments: false, schema: schema) else {
            Issue.record("Expected property names and presence-based requirements"); return
        }
        #expect(issues.map(\.offset) == [0, 0, (source as NSString).range(of: #""x""#).location])
        #expect(issues.map(\.message) == ["Add the required property “port”.", "Add the required property “cert”.",
                                        "Expected at least 2 Unicode characters."])
        let active = #"{"tls":null,"cert":"local","port":80}"#
        guard case .checked(let dependency, false) = try LocalJSONCheck.check(active, allowsComments: false, schema: schema) else {
            Issue.record("Expected a dependent schema to inspect the sibling port"); return
        }
        #expect(dependency.map(\.offset) == [(active as NSString).range(of: "80").location])
        for text in [#"{"port":80}"#, #"{"tls":false,"cert":"local","port":443}"#, "[]"] {
            #expect(try LocalJSONCheck.check(text, allowsComments: false, schema: schema) == .checked(issues: [], moreIssues: false))
        }
        for invalid in [#"{"dependentRequired":{"tls":["port","port"]}}"#, #"{"dependentRequired":{"tls":[2]}}"#,
                        #"{"dependentSchemas":[]}"#, #"{"propertyNames":1}"#, #"{"minContains":-1}"#] {
            guard case .unavailable = try LocalJSONCheck.check("{}", allowsComments: false, schema: invalid) else {
                Issue.record("Expected malformed structural keywords to refuse"); return
            }
        }
    }

    @Test func schemaContainsCountsMatchesWithoutReportingTrialFailures() throws {
        let limits = #"{"contains":{"type":"number"},"minContains":1,"maxContains":2}"#
        let cases: [(String, String, String?)] = [
            ("[]", limits, "at least 1"), ("[1, true, 2]", limits, nil), ("[1, 2, 3]", limits, "at most 2"),
            ("{}", limits, nil), ("[1, false]", #"{"contains":false,"minContains":0}"#, nil),
            ("[1]", #"{"contains":{"type":"boolean"},"minContains":0,"maxContains":0}"#, nil),
            ("[true]", #"{"contains":{"type":"boolean"},"minContains":0,"maxContains":0}"#, "at most 0"),
            ("[]", #"{"contains":true}"#, "at least 1"), ("[1]", #"{"minContains":2,"maxContains":0}"#, nil)
        ]
        for (document, schema, message) in cases {
            guard case .checked(let issues, false) = try LocalJSONCheck.check(document, allowsComments: false, schema: schema) else {
                Issue.record("Expected bounded array matching"); continue
            }
            if let message { #expect(issues.count == 1 && issues[0].message.contains(message)) }
            else { #expect(issues.isEmpty) }
        }
    }

    @Test func schemaPropertySuggestionsPrioritizeActiveDependenciesAndRespectNameRules() throws {
        let schema = ##"{"$defs":{"tlsFields":{"dependentRequired":{"tls":["port"]}}},"$ref":"#/$defs/tlsFields","propertyNames":{"minLength":2},"properties":{"alpha":true,"p":true,"port":{"type":"integer"}}}"##
        for (draft, expected, required) in [(#"{"tls": false, }"#, ["port", "alpha"], true), ("{ }", ["alpha", "port"], false)] {
            guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: draft,
                selection: .init(location: draft.utf16.count - 1, length: 0), allowsComments: false, schema: schema) else {
                Issue.record("Expected suggestions for the current object"); return
            }
            #expect(plan.candidates.map(\.name) == expected)
            #expect(plan.candidates.first?.required == required)
        }
    }

    @Test func schemaCompletionIncludesRequiredNamesWithoutExplicitPropertyRules() throws {
        let schema = #"""
        {"required":["workspace","x"],"dependentRequired":{"network":["port"]},
         "propertyNames":{"minLength":2},"properties":{"optional":{"type":"string"}},
         "additionalProperties":{"type":"integer","description":"A configurable value."}}
        """#
        for (draft, names, required) in [
            ("{ }", ["workspace", "optional"], ["workspace"]),
            (#"{"network":1, }"#, ["port", "workspace", "optional"], ["port", "workspace"]),
            (#"{"network":1,"workspace":42, }"#, ["port", "optional"], ["port"]),
        ] {
            guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: draft,
                selection: .init(location: draft.utf16.count - 1, length: 0), allowsComments: false, schema: schema) else {
                Issue.record("Expected required and optional property names"); continue
            }
            #expect(plan.candidates.map(\.name) == names && plan.candidates.filter(\.required).map(\.name) == required)
            #expect(plan.candidates.first?.types == ["integer"] && plan.candidates.first?.summary == "A configurable value.")
        }
        let closed = #"{"required":["workspace"],"additionalProperties":false}"#
        guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: "{ }", selection: .init(location: 2, length: 0),
            allowsComments: false, schema: closed) else { Issue.record("Expected a result from the closed object"); return }
        #expect(plan.candidates.isEmpty)
    }

    @Test func schemaCompletionFollowsDependenciesOfTheActualObject() throws {
        let schema = ##"""
        {"$defs":{"networkTLS":{"$anchor":"tls","required":["port"],
         "properties":{"port":{"type":"integer","enum":[443,8443],"default":443}}}},
         "properties":{"network":{"properties":{"hostname":{"type":"string"}},
         "dependentSchemas":{"useTLS":{"$ref":"#tls"}}}}}
        """##
        for (draft, names, required) in [
            (#"{"network":{"useTLS":false, }}"#, ["port", "hostname"], ["port"]),
            (#"{"network":{ }}"#, ["hostname"], []),
            (#"{"useTLS":true,"network":{ }}"#, ["hostname"], []),
        ] {
            let caret = NSRange(location: (draft as NSString).range(of: "}").location, length: 0)
            guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: draft, selection: caret,
                allowsComments: false, schema: schema) else { Issue.record("Expected suggestions for the nested object"); continue }
            #expect(plan.candidates.map(\.name) == names && plan.candidates.filter(\.required).map(\.name) == required)
        }
        let draft = #"{"network":{"useTLS":false,"port":null}}"#
        guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: draft,
            selection: (draft as NSString).range(of: "null"), allowsComments: false, schema: schema) else {
            Issue.record("Expected scalar suggestions from the active dependency"); return
        }
        #expect(plan.candidates.map(\.replacement) == ["443", "8443"] && plan.candidates.first?.isDefault == true)
    }

    @Test func schemaCompletionOffersOnlyScalarsThatSatisfyTheAlternatives() throws {
        let draft = #"{"transport":null}"#
        let selection = (draft as NSString).range(of: "null")
        let cases: [(String, [String], String?)] = [
            (#"{"oneOf":[{"enum":["sftp","smb"]},{"const":"smb"},{"const":"local","default":"local"}]}"#,
             [#""local""#, #""sftp""#], #""local""#),
            (#"{"anyOf":[{"const":"sftp","default":"local"},{"const":"local"},{"type":"boolean"}],"not":{"const":false}}"#,
             [#""sftp""#, #""local""#, "true"], nil),
            (#"{"allOf":[{"anyOf":[{"enum":[1,2]},{"const":4}]},{"minimum":2}],"examples":[2,3,4]}"#,
             ["2", "4"], nil),
            (#"{"if":{"const":"manual"},"then":{"const":"manual"},"else":{"enum":["automatic","fallback"]}}"#,
             [#""manual""#, #""automatic""#, #""fallback""#], nil),
        ]
        for (rule, expected, firstDefault) in cases {
            let schema = #"{"properties":{"transport": "# + rule + "}}"
            guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: draft, selection: selection,
                allowsComments: false, schema: schema) else { Issue.record("Expected scalar alternatives"); continue }
            #expect(plan.candidates.map(\.replacement) == expected)
            #expect(plan.candidates.first(where: \.isDefault)?.replacement == firstDefault)
            for candidate in plan.candidates {
                let updated = (draft as NSString).replacingCharacters(in: plan.range, with: candidate.replacement)
                #expect(try LocalJSONCheck.check(updated, allowsComments: false, schema: schema) == .checked(issues: [], moreIssues: false))
            }
        }
    }

    @Test func schemaCompletionFollowsCompletedConditionalSelectors() throws {
        let schema = #"""
        {"properties":{"network":{"properties":{"mode":{"enum":["tls","local"]},"label":{"type":"string"}},
         "if":{"required":["mode"],"properties":{"mode":{"const":"tls"}}},
         "then":{"required":["port"],"properties":{"port":{"enum":[443,8443],"default":443}}},
         "else":{"required":["socket"],"properties":{"socket":{"type":"string"}}}}}}
        """#
        for (draft, names, required) in [
            (#"{"network":{"mode":"tls", }}"#, ["port", "label"], ["port"]),
            (#"{"network":{"mode":"local", }}"#, ["socket", "label"], ["socket"]),
            (#"{"network":{ }}"#, ["label", "mode"], []),
        ] {
            let caret = NSRange(location: (draft as NSString).range(of: "}").location, length: 0)
            guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: draft, selection: caret,
                allowsComments: false, schema: schema) else { Issue.record("Expected contextual properties"); continue }
            #expect(plan.candidates.map(\.name) == names && plan.candidates.filter(\.required).map(\.name) == required)
        }
        for (draft, choices) in [
            (#"{"network":{"mode":"tls","port":null}}"#, ["443", "8443"]),
            (#"{"network":{"mode":null}}"#, [#""tls""#, #""local""#]),
        ] {
            guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: draft,
                selection: (draft as NSString).range(of: "null"), allowsComments: false, schema: schema) else {
                Issue.record("Expected contextual values"); continue
            }
            #expect(plan.candidates.map(\.replacement) == choices)
        }
    }

    @Test func schemaAlternativesDoNotLeakTrialFindings() throws {
        let alternatives = #"{"anyOf":[{"items":false},{"type":"array"}],"minItems":2}"#
        let result = try LocalJSONCheck.check("[null]", allowsComments: false, schema: alternatives)
        guard case .checked(let issues, false) = result else { Issue.record("Expected one count finding"); return }
        #expect(issues.map(\.message) == ["Expected at least 2 items."])
        let array = "[" + Array(repeating: "null", count: 32).joined(separator: ",") + "]"
        #expect(try LocalJSONCheck.check(array, allowsComments: false, schema: alternatives) == .checked(issues: [], moreIssues: false))

        let cases: [(String, String, Bool)] = [
            ("2", #"{"allOf":[{"minimum":1},{"maximum":3}]}"#, true),
            ("4", #"{"allOf":[{"minimum":1},{"maximum":3}]}"#, false),
            ("true", #"{"anyOf":[{"type":"number"},false]}"#, false),
            ("1.5", #"{"oneOf":[{"type":"number"},{"type":"integer"}]}"#, true),
            ("1", #"{"oneOf":[{"type":"number"},{"type":"integer"}]}"#, false),
            ("null", #"{"oneOf":[{"type":"number"},{"type":"integer"}]}"#, false),
            ("null", #"{"not":{"type":"integer"}}"#, true),
            ("1", #"{"not":{"type":"integer"}}"#, false),
            ("1", #"{"allOf":[{"if":true},{"then":false}]}"#, true),
            ("1", ##"{"$defs":{"choice":{"oneOf":[true,false]}},"$ref":"#/$defs/choice/oneOf/0"}"##, true),
            ("1", ##"{"$defs":{"choice":{"if":true,"then":false}},"$ref":"#/$defs/choice/then"}"##, false)
        ]
        for (text, schema, expected) in cases {
            let result = try LocalJSONCheck.check(text, allowsComments: false, schema: schema)
            guard case .checked(let findings, false) = result else { Issue.record("Expected a composition result"); return }
            #expect(findings.isEmpty == expected)
        }
        for schema in [#"{"anyOf":[]}"#, #"{"allOf":[1]}"#, #"{"if":false,"then":{"pattern":"x"}}"#,
                       ##"{"$defs":{"choice":{"oneOf":[true,false]}},"$ref":"#/$defs/choice/oneOf/01"}"##] {
            guard case .unavailable = try LocalJSONCheck.check("{}", allowsComments: false, schema: schema) else {
                Issue.record("Expected malformed or unsupported rule to be unavailable"); return
            }
        }
    }

    @Test func schemaConditionSelectsOneBranchAndTupleChecksRemainingItems() throws {
        let condition = #"{"if":{"type":"number"},"then":{"minimum":2},"else":{"type":"string"}}"#
        let valid = try LocalJSONCheck.check(#""text""#, allowsComments: false, schema: condition)
        #expect(valid == .checked(issues: [], moreIssues: false))
        let invalid = try LocalJSONCheck.check("1", allowsComments: false, schema: condition)
        guard case .checked(let selected, false) = invalid else { Issue.record("Expected the number rule"); return }
        #expect(selected.map(\.message) == ["This number is below the schema’s minimum."])

        let tuple = #"{"prefixItems":[{"type":"string"},{"type":"integer"}],"items":false}"#
        let short = try LocalJSONCheck.check(#"["only one"]"#, allowsComments: false, schema: tuple)
        #expect(short == .checked(issues: [], moreIssues: false))
        let source = #"["one",false,3]"#
        let extra = try LocalJSONCheck.check(source, allowsComments: false, schema: tuple)
        guard case .checked(let issues, false) = extra else { Issue.record("Expected both invalid positions"); return }
        #expect(issues.map(\.offset) == [7, 13])
        #expect(issues.map(\.message) == ["Expected integer.", "This schema does not allow a value here."])
    }

    @Test func selectedSchemaReadIsBoundedAndDoesNotFollowLinks() throws {
        let root = try FileOperationTestFixtures.base().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        let url = root.appendingPathComponent("schema.json")
        let schema = Data(#"{"type":"object"}"#.utf8)
        try schema.write(to: url)
        let passed = try LocalJSONCheck.check("{}", allowsComments: false, schemaFile: url)
        #expect(passed == .checked(issues: [], moreIssues: false))
        #expect(try Data(contentsOf: url) == schema)
        let link = root.appendingPathComponent("linked.json")
        try files.createSymbolicLink(at: link, withDestinationURL: url)
        guard case .unavailable = try LocalJSONCheck.check("{}", allowsComments: false, schemaFile: link) else {
            Issue.record("The schema reader followed a symbolic link"); return
        }
        try Data(repeating: 32, count: LocalJSONCheck.maximumSchemaBytes + 1).write(to: url)
        guard case .unavailable = try LocalJSONCheck.check("{}", allowsComments: false, schemaFile: url) else {
            Issue.record("The schema reader exceeded its byte limit"); return
        }
    }

    @Test func referencedSchemaUsesTheOpenDocumentsExactLocalFolder() async throws {
        let root = try FileOperationTestFixtures.base().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("Project", isDirectory: true)
        let rules = folder.appendingPathComponent("Rules", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: rules, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        let url = folder.appendingPathComponent("draft.json")
        let schema = #"{"properties":{"ready":{"type":"boolean"}}}"#
        let reference = #"{"$schema":"./Rules/Local Rules.json","ready":1}"#
        let rule = rules.appendingPathComponent("Local Rules.json")
        let protected = folder.appendingPathComponent("Protected", isDirectory: true)
        try files.createDirectory(at: protected, withIntermediateDirectories: false)
        try Data(reference.utf8).write(to: url, options: .withoutOverwriting)
        try Data(schema.utf8).write(to: rule, options: .withoutOverwriting)
        try Data(schema.utf8).write(to: protected.appendingPathComponent("rule.json"), options: .withoutOverwriting)
        let operations = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("history", isDirectory: true),
            protecting: [protected])
        let read = try await operations.readLocalTextDocument(at: url)
        func check(_ draft: String) async throws -> LocalJSONCheck.ReferencedSchemaRead {
            try await operations.readReferencedLocalJSONSchema(in: draft, allowsComments: false, document: read.token)
        }
        guard case .loaded(let text, let name) = try await check(reference) else {
            Issue.record("Expected the local schema from the document reference")
            return
        }
        #expect(text == schema && name == rule.lastPathComponent)
        #expect(try Data(contentsOf: url) == Data(reference.utf8))

        let alias = folder.appendingPathComponent("Alias", isDirectory: true)
        try files.createSymbolicLink(at: alias, withDestinationURL: rules)
        for draft in [
            #"{"$schema":"../Rules/Local Rules.json"}"#,
            #"{"$schema":"/Rules/Local Rules.json"}"#,
            #"{"$schema":"https://example.invalid/schema.json"}"#,
            #"{"$schema":"Rules/Local%20Rules.json"}"#,
            #"{"$schema":"Alias/Local Rules.json"}"#,
            #"{"$schema":"Protected/rule.json"}"#,
            #"{"$schema":"Rules/Local Rules.json","$schema":"Rules/other.json"}"#
        ] {
            guard case .unavailable = try await check(draft) else {
                Issue.record("The schema reader accepted an unsupported reference")
                return
            }
        }

        let original = root.appendingPathComponent("Original Project", isDirectory: true)
        try files.moveItem(at: folder, to: original)
        try files.createDirectory(at: rules, withIntermediateDirectories: true)
        try Data(reference.utf8).write(to: url, options: .withoutOverwriting)
        try Data(schema.utf8).write(to: rule, options: .withoutOverwriting)
        guard case .unavailable = try await check(reference) else {
            Issue.record("The schema reader accepted a replacement project folder")
            return
        }
    }
}
@Test func stringCatalogReviewKeepsStoredStatesAndNativeSourceOffsets() throws {
    let draft = #"""
    {
      "sourceLanguage": "en",
      "strings": {
        "welcome 🧭" : { "localizations": {
            "fr" : { "stringUnit" : { "state" : "translated", "value" : "Bienvenue" } },
            "en" : { "stringUnit" : { "state" : "future_status", "value" : "Welcome\nback" } }
        } },
        "%lld items" : { "localizations": {
          "fr" : { "variations" : { "plural" : { "other" : { "stringUnit" : { "value" : "%lld éléments" }}}}}
        } },
        "brand": { "shouldTranslate": false },
        "pending": {},
        "unknown": { "localizations" : "future shape" }
      },
      "version": "1.0"
    }
    """#
    guard case .rows(let source, let rows, false) = try LocalStringCatalogReview.read(draft) else {
        Issue.record("The standard catalog did not yield review rows"); return
    }
    #expect(source == "en")
    #expect(rows.map(\.key) == ["welcome 🧭", "welcome 🧭", "%lld items", "brand", "pending", "unknown"])
    #expect(rows.map(\.locale) == ["fr", "en", "fr", nil, nil, nil])
    #expect(rows.map(\.content) == [
        .unit(state: "translated", value: "Bienvenue"), .unit(state: "future_status", value: "Welcome back"),
        .unit(state: nil, value: "%lld éléments"), .excluded, .noStoredLocalizations, .unrecognized
    ])
    #expect(rows.map(\.variants) == [[], [], [.plural("other")], [], [], []])
    let text = draft as NSString
    #expect(rows.first?.sourceOffset == text.range(of: #""fr" : { "stringUnit""#).location)
    #expect(rows.dropFirst().first?.sourceOffset == text.range(of: #""en" : { "stringUnit""#).location)
    #expect(rows.last?.sourceOffset == text.range(of: #""unknown":"#).location)
}

@Test(arguments: ["1.0", "1.1"])
func stringCatalogReviewShowsSourceLinkedDevicePluralAndSubstitutionLeaves(_ version: String) throws {
    let draft = #"""
    {
      "version": "\#(version)",
      "sourceLanguage": "en",
      "strings": {
        "Gallery 🧭": {
          "comment": "Gallery title above the selected images.",
          "localizations": {
            "fr": {
              "substitutions": {
                "COUNT": {"argNum": 1, "formatSpecifier": "lld", "variations": {"plural": {
                  "one": {"stringUnit": {"state": "translated", "value": "Un élément"}},
                  "other": {"stringUnit": {"state": "needs_review", "value": "%arg éléments"}}
                }}}
              },
              "variations": {
                "device": {
                  "iphone": {"variations": {"plural": {
                    "other": {"stringUnit": {"state": "translated", "value": "Sur le téléphone"}}
                  }}},
                  "mac": {"stringUnit": {"state": "new", "value": ""}}
                },
                "future_axis": {"x": {"stringUnit": {"value": "Unrecognized shape"}}}
              },
              "stringUnit": {"state": "translated", "value": "Vue %#@COUNT@"}
            }
          }
        }
      }
    }
    """#
    guard case .rows(let locale, let rows, false) = try LocalStringCatalogReview.read(draft) else {
        Issue.record("Expected a bounded catalogue review"); return
    }
    #expect(locale == "en")
    #expect(rows.map(\.locale) == Array(repeating: "fr", count: 6))
    #expect(rows.map(\.variants) == [
        [], [.substitution("COUNT"), .plural("one")], [.substitution("COUNT"), .plural("other")],
        [.device("iphone"), .plural("other")], [.device("mac")], []
    ])
    #expect(rows.map(\.content) == [
        .unit(state: "translated", value: "Vue %#@COUNT@"),
        .unit(state: "translated", value: "Un élément"),
        .unit(state: "needs_review", value: "%arg éléments"),
        .unit(state: "translated", value: "Sur le téléphone"),
        .unit(state: "new", value: ""), .variants
    ])
    let source = draft as NSString
    let markers = [#""fr":"#, #""one": {"stringUnit""#, #""other": {"stringUnit": {"state": "needs_review""#,
                   #""other": {"stringUnit": {"state": "translated""#, #""mac": {"stringUnit""#, #""future_axis":"#]
    #expect(rows.map(\.sourceOffset) == markers.map { source.range(of: $0).location })
}

@Test func stringCatalogReviewChecksFormatArgumentsAgainstExplicitSourceValues() throws {
    let padding = String(repeating: "★", count: 70)
    let text = #"""
    {
      "version": "1.0", "sourceLanguage": "en",
      "strings": {
        "Reordered 🧭": {"localizations": {
          "fr": {"stringUnit": {"value":"%3$lld avec %1$@ à %2$.3f"}},
          "en": {"stringUnit": {"value":"%@ %.2f %% %lld"}}
        }},
        "Missing": {"localizations": {
          "fr": {"stringUnit": {"value":"\#(padding) %2$d"}},
          "en": {"stringUnit": {"value":"%@ %D"}}
        }},
        "Added": {"localizations": {
          "en": {"stringUnit": {"value":"%@"}},
          "fr": {"stringUnit": {"value":"%@ %d"}}
        }},
        "Different width": {"localizations": {
          "en": {"stringUnit": {"value":"%ld %qX"}},
          "fr": {"stringUnit": {"value":"%i %llu"}}
        }},
        "Star fields": {"localizations": {
          "en": {"stringUnit": {"value":"%*.*f"}},
          "fr": {"stringUnit": {"value":"%3$*1$.*2$f"}},
          "ru": {"stringUnit": {"value":"%.*f"}}
        }},
        "Mixed indexing": {"localizations": {
          "en": {"stringUnit": {"value":"%d %@"}},
          "fr": {"stringUnit": {"value":"%1$d %@"}}
        }},
        "Unsupported format": {"localizations": {
          "en": {"stringUnit": {"value":"%@"}},
          "fr": {"stringUnit": {"value":"%n"}},
          "de": {"stringUnit": {"value":"%65$@"}}
        }},
        "Literal % key": {"localizations": {
          "fr": {"stringUnit": {"value":"%2$lld"}}
        }},
        "Device": {"localizations": {
          "en": {"stringUnit": {"value":"%@"}},
          "fr": {"stringUnit": {"value":"%d"},
                 "variations":{"device":{"mac":{"stringUnit":{"value":"%lld"}}}}}
        }},
        "Named": {"localizations": {
          "en": {"stringUnit": {"value":"%@"}},
          "fr": {"stringUnit": {"value":"%#@count@"}}
        }}
      }
    }
    """#
    guard case .rows(_, let rows, false) = try LocalStringCatalogReview.read(text) else {
        Issue.record("Expected checked catalog format rows")
        return
    }
    func issue(_ key: String, locale: String = "fr") -> LocalStringCatalogReview.Row.FormatIssue? {
        rows.first { $0.key == key && $0.locale == locale }?.formatIssue
    }
    #expect(issue("Reordered 🧭") == nil && issue("Star fields") == nil)
    #expect(issue("Missing") == .arguments(missing: [1], added: [], changed: []))
    #expect(issue("Added") == .arguments(missing: [], added: [2], changed: []))
    #expect(issue("Different width") == .arguments(missing: [], added: [], changed: [1]))
    #expect(issue("Star fields", locale: "ru") == .arguments(missing: [3], added: [], changed: [2]))
    #expect(issue("Mixed indexing") == .unavailable && issue("Unsupported format") == .unavailable)
    #expect(issue("Unsupported format", locale: "de") == .unavailable && issue("Named") == .unavailable)
    #expect(issue("Literal % key") == nil && rows.filter { $0.key == "Device" }.allSatisfy { $0.formatIssue == nil })
    let offset = (text as NSString).range(of: "\"fr\": {\"stringUnit\": {\"value\":\"\(padding)").location
    #expect(rows.first { $0.key == "Missing" && $0.locale == "fr" }?.sourceOffset == offset)
}

@Test func stringCatalogReviewDistinguishesInvalidUnsupportedAndLimitedDrafts() throws {
    guard case .invalid(let issue) = try LocalStringCatalogReview.read("{\n \"strings\":") else {
        Issue.record("Invalid JSON was treated as a recognized catalog"); return
    }
    #expect(issue.line == 2)
    guard case .unsupported = try LocalStringCatalogReview.read(#"{"sourceLanguage":"en","version":"2.0","strings":{}}"#),
          case .unsupported = try LocalStringCatalogReview.read(#"{"sourceLanguage":"en","version":"1.10","strings":{}}"#),
          case .unsupported = try LocalStringCatalogReview.read(#"{"sourceLanguage":"en","version":"1.1","strings":[]}"#),
          case .limit = try LocalStringCatalogReview.read(String(repeating: " ", count: LocalStringCatalogReview.maximumBytes + 1)) else {
        Issue.record("A version or byte limit was ignored"); return
    }
    func many(_ count: Int) -> String {
        let entries = (0..<count).map { "\"Key#\($0)\":{}" }.joined(separator: ",")
        return "{\"sourceLanguage\":\"en\",\"version\":\"1.0\",\"strings\":{\(entries)}}"
    }
    let maximum = LocalStringCatalogReview.maximumRows
    guard case .rows(_, let exact, false) = try LocalStringCatalogReview.read(many(maximum)),
          case .rows(_, let partial, true) = try LocalStringCatalogReview.read(many(maximum + 1)) else {
        Issue.record("Catalog row coverage was not reported accurately"); return
    }
    #expect(exact == partial)
    #expect(throws: CancellationError.self) { try LocalStringCatalogReview.read(many(1), cancelled: { true }) }
}
