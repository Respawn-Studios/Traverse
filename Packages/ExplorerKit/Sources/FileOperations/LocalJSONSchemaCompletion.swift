import Foundation

public enum LocalJSONSchemaCompletion {
    public static let maximumDocumentBytes = 128 << 10

    public struct Candidate: Sendable, Equatable {
        public enum Hint: Sendable, Equatable { case defaultValue, example }
        public let name: String
        public let required: Bool
        public let hint: Hint?
        public var isDefault: Bool { hint == .defaultValue }
        public let types: [String]
        public let summary: String?
        public let replacement: String
        public let selectionInReplacement: NSRange
        public let declaredPropertyDefault: String?

        public func insertingDeclaredDefault() -> Self {
            guard let literal = declaredPropertyDefault,
                  let range = Range(selectionInReplacement, in: replacement) else { return self }
            return .init(name: name, required: required, hint: hint, types: types, summary: summary,
                replacement: replacement.replacingCharacters(in: range, with: literal),
                selectionInReplacement: .init(location: selectionInReplacement.location, length: literal.utf16.count),
                declaredPropertyDefault: nil)
        }
    }

    public struct Plan: Sendable, Equatable {
        public enum Kind: Sendable, Equatable { case property, value }
        public let kind: Kind
        public let range: NSRange
        public let candidates: [Candidate]
    }

    public enum Result: Sendable {
        case suggestions(Plan)
        case unavailable(String)
    }

    public struct Details: Sendable, Equatable {
        public let pointer: String
        public let types: [String]
        public let summary: String?
        public let declaredDefault: String?
        public let deprecated: Bool
    }

    public enum DetailResult: Sendable, Equatable {
        case available(Details)
        case unavailable(String)
    }

    private struct Position {
        enum Target { case property(hasValue: Bool), value(quotedPrefix: Bool) }

        let bytes: Range<Int>
        let prefix: Data
        let target: Target

        var kind: Plan.Kind {
            if case .property = target { return .property }
            return .value
        }
    }

    private struct Step {
        enum Component { case property(Data), item(Int) }
        let component: Component
        var object: ObjectContext? = nil
    }

    private struct ObjectContext {
        let value: JSONCheckValue
        let present: Set<Data>
        let editing: Data?
    }

    private struct Location {
        let steps: [Step]
        var object: ObjectContext? = nil
        var siblings: [JSONCheckValue]? = nil
    }

    /// Reads annotations for the selected value using only the captured draft and schema.
    public static func details(in text: String, selection: NSRange, allowsComments: Bool,
                               preparedSchema: LocalJSONCheck.SchemaPreparation) throws -> DetailResult {
        guard text.utf8.count <= maximumDocumentBytes else {
            return .unavailable("Schema details support JSON documents up to 128 KiB.")
        }
        guard let selected = LocalJSONPointer.byteRange(of: selection, in: text) else {
            return .unavailable("Place the caret in a JSON property or value.")
        }
        let schema: LocalJSONCheck.PreparedSchema
        switch preparedSchema {
        case .prepared(let value): schema = value
        case .unavailable(let message): return .unavailable(message)
        }
        do {
            try Task.checkCancellation()
            var reader = JSONCheckReader(Array(text.utf8), allowsComments: allowsComments)
            let root = try reader.read()
            guard let match = try LocalJSONPointer.containingValue(selected, in: root),
                  let pointer = LocalJSONPointer.spelling(of: match.members),
                  let path = detailPath(match.members, in: root) else {
                return .unavailable("Place the caret in a JSON property or value.")
            }
            var evaluation = JSONSchemaEvaluation(schema)
            let applicable = try rules(at: path, in: schema.root, evaluation: &evaluation)
            let fields = try expandedRules(applicable, object: completeObject(match.value), evaluation: &evaluation)
            let dictionaries = fields.compactMap(\.dictionary)
            let notes = metadata(in: dictionaries)
            let declaredDefault = try propertyDefault(in: fields, constraints: applicable,
                schemaBytes: schema.bytes, evaluation: &evaluation)
            let deprecated = dictionaries.contains { fields in
                if case .boolean(true) = fields[key("deprecated")]?.kind { return true }
                return false
            }
            guard !notes.types.isEmpty || notes.summary != nil || declaredDefault != nil || deprecated else {
                return .unavailable("The selected schema has no supported details for this location.")
            }
            return .available(.init(pointer: pointer, types: notes.types, summary: notes.summary,
                                    declaredDefault: declaredDefault, deprecated: deprecated))
        } catch is JSONCheckSyntax {
            return .unavailable("Check JSON for incomplete syntax or repeated keys before viewing schema details.")
        } catch let error as JSONSchemaEvaluation.Unavailable {
            return .unavailable(error.message)
        } catch is JSONCheckLimit {
            return .unavailable("The document or schema exceeds the details limit.")
        }
    }

    private static func completeObject(_ value: JSONCheckValue) -> ObjectContext? {
        value.dictionary.map { .init(value: value, present: Set($0.keys), editing: nil) }
    }

    private static func detailPath(_ members: [Data], in root: JSONCheckValue) -> [Step]? {
        var value = root
        var path: [Step] = []
        for member in members {
            if let property = value.dictionary?[member] {
                path.append(.init(component: .property(member), object: completeObject(value)))
                value = property
            } else if let items = value.elements, let index = LocalJSONPointer.arrayIndex(member), items.indices.contains(index) {
                path.append(.init(component: .item(index)))
                value = items[index]
            } else {
                return nil
            }
        }
        return path
    }

    public static func suggest(in text: String, selection: NSRange, allowsComments: Bool, schema: String) throws -> Result {
        guard schema.utf8.count <= LocalJSONCheck.maximumSchemaBytes else {
            return .unavailable("Schema completion supports documents up to 128 KiB and schemas up to 256 KiB.")
        }
        return try suggest(in: text, selection: selection, allowsComments: allowsComments,
            preparing: { try LocalJSONCheck.prepareSchema(schema) })
    }

    public static func suggest(in text: String, selection: NSRange, allowsComments: Bool,
                               preparedSchema: LocalJSONCheck.SchemaPreparation) throws -> Result {
        try suggest(in: text, selection: selection, allowsComments: allowsComments, preparing: { preparedSchema })
    }

    private static func suggest(in text: String, selection: NSRange, allowsComments: Bool,
                                preparing: () throws -> LocalJSONCheck.SchemaPreparation) throws -> Result {
        guard text.utf8.count <= maximumDocumentBytes else {
            return .unavailable("Schema completion supports documents up to 128 KiB.")
        }
        let length = text.utf16.count
        guard selection.location >= 0, selection.location <= length, selection.length >= 0,
              selection.length <= length - selection.location, let selected = Range(selection, in: text) else {
            return .unavailable("Place the caret in a JSON property or select one value.")
        }
        let input = Array(text.utf8)
        let startByte = text.utf8.distance(from: text.utf8.startIndex, to: selected.lowerBound)
        let endByte = text.utf8.distance(from: text.utf8.startIndex, to: selected.upperBound)
        guard let position = try position(input, selection: startByte..<endByte, allowsComments: allowsComments) else {
            return .unavailable("Place the caret in a JSON property or select one value.")
        }
        let marker = "__traverse_completion_\(UUID().uuidString)"
        let sample: String
        if case .property(hasValue: false) = position.target { sample = "\"\(marker)\":null" }
        else { sample = "\"\(marker)\"" }
        var shadow = input
        shadow.replaceSubrange(position.bytes, with: sample.utf8)
        let target: Location
        do {
            var parser = JSONCheckReader(shadow, allowsComments: allowsComments)
            let document = try parser.read()
            guard let found = try locate(in: document, sentinel: key(marker), kind: position.kind, path: []) else {
                return .unavailable("The caret does not identify a property or value.")
            }
            target = found
        } catch is JSONCheckSyntax {
            return .unavailable("Fix the surrounding JSON before requesting suggestions.")
        } catch is JSONCheckLimit {
            return .unavailable("This JSON document exceeds the completion limit.")
        }
        let candidates: [Candidate]
        do {
            let schema: LocalJSONCheck.PreparedSchema
            switch try preparing() {
            case .prepared(let prepared): schema = prepared
            case .unavailable(let message): return .unavailable(message)
            }
            let root = schema.root
            var evaluation = JSONSchemaEvaluation(schema)
            let constraints = try rules(at: target.steps, in: root, evaluation: &evaluation)
            guard !constraints.isEmpty else {
                return .unavailable("The selected schema has no rule for this location.")
            }
            switch position.target {
            case .property(let hasValue):
                let conjuncts = try expandedRules(constraints, object: target.object, evaluation: &evaluation)
                candidates = try properties(in: conjuncts, used: target.object?.present ?? [], prefix: position.prefix,
                    hasValue: hasValue, schemaBytes: schema.bytes, evaluation: &evaluation)
            case .value(let quoted):
                var used = Set<JSONCheckValue>()
                if let siblings = target.siblings {
                    let parent = try rules(at: Array(target.steps.dropLast()), in: root, evaluation: &evaluation)
                    let enclosing = try expandedRules(parent, evaluation: &evaluation)
                    if enclosing.contains(where: {
                       if case .boolean(true) = $0.dictionary?[key("uniqueItems")]?.kind { return true }
                       return false
                    }) {
                        for sibling in siblings where sibling.dictionary == nil && sibling.elements == nil {
                            try Task.checkCancellation()
                            used.insert(sibling)
                        }
                    }
                }
                candidates = try values(satisfying: constraints, schemaBytes: schema.bytes, prefix: position.prefix,
                                        quoted: quoted, used: used, evaluation: &evaluation)
            }
        } catch is JSONCheckSyntax {
            return .unavailable("The selected schema contains invalid JSON.")
        } catch let error as JSONSchemaEvaluation.Unavailable {
            return .unavailable(error.message)
        } catch is JSONCheckLimit {
            return .unavailable("The selected schema exceeds the completion limit.")
        }
        let start = String(decoding: input[..<position.bytes.lowerBound], as: UTF8.self).utf16.count
        let replaced = String(decoding: input[position.bytes], as: UTF8.self).utf16.count
        return .suggestions(.init(kind: position.kind, range: .init(location: start, length: replaced), candidates: candidates))
    }

    private static func properties(in conjuncts: [JSONCheckValue], used: Set<Data>,
                                   prefix: Data, hasValue: Bool, schemaBytes: [UInt8],
                                   evaluation: inout JSONSchemaEvaluation) throws -> [Candidate] {
        guard !conjuncts.contains(where: forbidsValue) else { return [] }
        let rules = conjuncts.compactMap(\.dictionary)
        let declared = Set(rules.flatMap { $0[key("properties")]?.dictionary.map { Array($0.keys) } ?? [] })
        var required = Set<Data>()
        for rule in rules where rule[key("required")] != nil || rule[key("dependentRequired")] != nil {
            required.formUnion(try evaluation.missingRequiredProperties(in: rule, present: used))
        }
        let nameRules = rules.compactMap { $0[key("propertyNames")] }
        let matches = declared.union(required).filter {
            $0.count <= 256 && $0.starts(with: prefix) && !used.contains($0)
        }.sorted {
            let lhs = required.contains($0), rhs = required.contains($1)
            return lhs != rhs ? lhs : $0.lexicographicallyPrecedes($1)
        }
        return try matches.prefix(64).compactMap { name -> Candidate? in
            try Task.checkCancellation()
            let keyValue = JSONCheckValue(offset: 0, kind: .string(name))
            for nameRule in nameRules where try !evaluation.satisfies(nameRule, value: keyValue) { return nil }
            let constraints = rules.compactMap { childRule(.property(name), in: $0) }
            let propertyRules: [JSONCheckValue]
            do { propertyRules = try expandedRules(constraints, evaluation: &evaluation) }
            catch is JSONCheckLimit { return nil }
            guard !propertyRules.contains(where: forbidsValue) else { return nil }
            let details = metadata(in: propertyRules.compactMap(\.dictionary))
            let label = String(decoding: name, as: UTF8.self)
            guard !label.isEmpty, !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  let encoded = try? JSONSerialization.data(withJSONObject: label, options: [.fragmentsAllowed, .withoutEscapingSlashes])
            else { return nil }
            let quoted = String(decoding: encoded, as: UTF8.self)
            let replacement = hasValue ? quoted : quoted + ": null"
            let labelEnd = quoted.utf16.count
            let declaredDefault = hasValue ? nil : try propertyDefault(in: propertyRules, constraints: constraints,
                schemaBytes: schemaBytes, evaluation: &evaluation)
            return .init(name: label, required: required.contains(name), hint: nil,
                types: details.types, summary: details.summary, replacement: replacement,
                selectionInReplacement: hasValue ? .init(location: labelEnd, length: 0)
                    : .init(location: labelEnd + 2, length: 4), declaredPropertyDefault: declaredDefault)
        }
    }

    private static func propertyDefault(in rules: [JSONCheckValue], constraints: [JSONCheckValue],
                                        schemaBytes: [UInt8], evaluation: inout JSONSchemaEvaluation) throws -> String? {
        let declared = rules.compactMap { $0.dictionary?[key("default")] }
        guard let value = declared.first, declared.dropFirst().allSatisfy({ $0 == value }),
              let literal = try scalarLiteral(value, schemaBytes: schemaBytes), literal != key("null"),
              try constraints.allSatisfy({ try evaluation.satisfies($0, value: value) }) else { return nil }
        return String(decoding: literal, as: UTF8.self)
    }

    private static func scalarLiteral(_ value: JSONCheckValue, schemaBytes: [UInt8]) throws -> Data? {
        switch value.kind {
        case .object, .array: return nil
        case .boolean(let enabled): return key(enabled ? "true" : "false")
        case .null: return key("null")
        case .string, .number:
            var start = value.offset
            guard let token = try JSONTextTokens.next(schemaBytes, cursor: &start, allowsComments: false),
                  token.range.count <= 256 else { return nil }
            return Data(schemaBytes[token.range])
        }
    }

    private static func values(satisfying constraints: [JSONCheckValue], schemaBytes: [UInt8], prefix: Data,
                               quoted: Bool, used: Set<JSONCheckValue>,
                               evaluation: inout JSONSchemaEvaluation) throws -> [Candidate] {
        let sources = try expandedRules(constraints, includeAlternatives: true, evaluation: &evaluation)
            .compactMap { rule in rule.dictionary.map { (rule, $0) } }
        let enclosing = try expandedRules(constraints, evaluation: &evaluation).compactMap(\.dictionary)
        var declared: [(rule: JSONCheckValue, value: JSONCheckValue, hint: Candidate.Hint?)] = []
        for (rule, fields) in sources {
            if let value = fields[key("default")] { declared.append((rule, value, .defaultValue)) }
        }
        for (rule, fields) in sources {
            if let constant = fields[key("const")] { declared.append((rule, constant, nil)) }
            else if let variants = fields[key("enum")]?.elements { declared.append(contentsOf: variants.map { (rule, $0, nil) }) }
            else if let type = fields[key("type")],
                    type.string == key("boolean") || type.elements?.contains(where: { $0.string == key("boolean") }) == true {
                declared.append((rule, .init(offset: 0, kind: .boolean(true)), nil))
                declared.append((rule, .init(offset: 0, kind: .boolean(false)), nil))
            }
        }
        for (rule, fields) in sources {
            if let examples = fields[key("examples")]?.elements {
                declared.append(contentsOf: examples.map { (rule, $0, .example) })
            }
        }
        var candidates: [Candidate] = [], seen = Set<JSONCheckValue>()
        for (rule, value, hint) in declared {
            try Task.checkCancellation()
            guard let literal = try scalarLiteral(value, schemaBytes: schemaBytes),
                  (!quoted || value.string != nil), (value.string ?? literal).starts(with: prefix),
                  !used.contains(value),
                  !seen.contains(value), try evaluation.satisfies(rule, value: value),
                  try constraints.allSatisfy({ try evaluation.satisfies($0, value: value) }) else { continue }
            seen.insert(value)
            let details = metadata(in: rule.dictionary.map { [$0] + enclosing } ?? enclosing)
            let spelling = String(decoding: literal, as: UTF8.self)
            candidates.append(.init(name: spelling, required: false, hint: hint,
                types: details.types, summary: details.summary, replacement: spelling,
                selectionInReplacement: .init(location: spelling.utf16.count, length: 0), declaredPropertyDefault: nil))
            if candidates.count == 64 { break }
        }
        return candidates
    }

    private static func metadata(in rules: [[Data: JSONCheckValue]]) -> (types: [String], summary: String?) {
        let type = rules.lazy.compactMap { $0[key("type")] }.first
        let names = type?.elements?.compactMap(\.string) ?? type?.string.map { [$0] } ?? []
        let types = names.map { String(decoding: $0, as: UTF8.self) }
        let note = rules.lazy.compactMap { rule in rule[key("description")]?.string ?? rule[key("title")]?.string }.first
        let format = rules.lazy.compactMap { $0[key("format")]?.string }.first
        guard let label = note ?? format else { return (types, nil) }
        var plain = String.UnicodeScalarView()
        for scalar in String(decoding: label, as: UTF8.self).unicodeScalars.prefix(240) {
            plain.append(scalar.properties.isWhitespace || CharacterSet.controlCharacters.contains(scalar) ? " " : scalar)
        }
        let summary = String(plain).split(separator: " ").joined(separator: " ")
        guard !summary.isEmpty else { return (types, nil) }
        return (types, note == nil ? "Format · " + summary : summary)
    }

    private static func position(_ bytes: [UInt8], selection: Range<Int>, allowsComments: Bool) throws -> Position? {
        let caret = selection.lowerBound
        var cursor = 0
        var previous: JSONTextTokens.Kind?, focused: Range<Int>?, next: JSONTextTokens.Kind?
        do {
            while let token = try JSONTextTokens.next(bytes, cursor: &cursor, allowsComments: allowsComments) {
                try Task.checkCancellation()
                if token.kind == .lineComment || token.kind == .blockComment {
                    if token.range.contains(caret) { return nil }
                    continue
                }
                if token.kind == .value, focused == nil, (token.range.lowerBound...token.range.upperBound).contains(caret) {
                    focused = token.range
                } else if token.range.upperBound <= caret {
                    previous = token.kind
                } else {
                    next = token.kind
                    break
                }
            }
        } catch let incomplete as JSONTextTokens.Incomplete {
            guard selection.isEmpty, !incomplete.comment, incomplete.offset < caret, focused == nil else { return nil }
            cursor = caret
            next = try JSONTextTokens.next(bytes, cursor: &cursor, allowsComments: allowsComments)?.kind
            focused = incomplete.offset..<caret
        }
        guard selection.isEmpty || focused == selection else { return nil }
        let atEndOfObject = (previous == .symbol(123) || previous == .symbol(44)) && next == .symbol(125)
        let range = focused ?? caret..<caret
        let quoted = !range.isEmpty && bytes[range.lowerBound] == 34
        let existingProperty = quoted && next == .symbol(58)
        let target: Position.Target
        if (existingProperty || atEndOfObject) && selection.isEmpty {
            target = .property(hasValue: existingProperty)
        } else {
            let objectValue = previous == .symbol(58) && (next == .symbol(125) || next == .symbol(44))
            let arrayValue = (previous == .symbol(91) || previous == .symbol(44)) && (next == .symbol(93) || next == .symbol(44))
            guard objectValue || arrayValue || (previous == nil && next == nil) else { return nil }
            let filtersByString = selection.isEmpty && quoted
            target = .value(quotedPrefix: filtersByString)
            if !selection.isEmpty || bytes[range].elementsEqual("null".utf8) {
                return .init(bytes: range, prefix: Data(), target: target)
            }
        }
        var prefix = Data(bytes[range.lowerBound..<caret])
        if quoted && !prefix.isEmpty {
            prefix.removeFirst()
            if prefix.last == 34 { prefix.removeLast() }
            var reader = JSONCheckReader([34] + prefix + [34], allowsComments: false)
            do {
                guard let decoded = try reader.read().string else { return nil }
                prefix = decoded
            } catch is JSONCheckSyntax { return nil }
        } else if case .property = target {
            guard prefix.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                || (48...57).contains($0) || $0 == 95 || $0 == 45 }) else { return nil }
        }
        return .init(bytes: range, prefix: prefix, target: target)
    }

    private static func locate(in value: JSONCheckValue, sentinel: Data, kind: Plan.Kind,
                               path: [Step]) throws -> Location? {
        try Task.checkCancellation()
        if kind == .value, value.string == sentinel { return .init(steps: path) }
        if let values = value.dictionary {
            let present = Set(values.keys)
            if kind == .property, values[sentinel] != nil {
                return .init(steps: path, object: .init(value: value, present: present.subtracting([sentinel]), editing: sentinel))
            }
            for (key, child) in values {
                let step = Step(component: .property(key), object: .init(value: value, present: present, editing: key))
                if let found = try locate(in: child, sentinel: sentinel, kind: kind, path: path + [step]) { return found }
            }
        } else if let values = value.elements {
            for (index, child) in values.enumerated() {
                let step = Step(component: .item(index))
                if kind == .value, child.string == sentinel {
                    var siblings = values
                    siblings.remove(at: index)
                    return .init(steps: path + [step], siblings: siblings)
                }
                if let found = try locate(in: child, sentinel: sentinel, kind: kind, path: path + [step]) { return found }
            }
        }
        return nil
    }

    private static func rules(at steps: [Step], in root: JSONCheckValue,
                              evaluation: inout JSONSchemaEvaluation) throws -> [JSONCheckValue] {
        var selected = [root]
        for step in steps {
            let conjuncts = try expandedRules(selected, object: step.object, evaluation: &evaluation)
            guard !conjuncts.contains(where: forbidsValue) else { return [] }
            selected = conjuncts.compactMap { $0.dictionary.flatMap { childRule(step.component, in: $0) } }
            if selected.isEmpty { break }
        }
        return selected
    }

    private static func childRule(_ step: Step.Component, in rule: [Data: JSONCheckValue]) -> JSONCheckValue? {
        switch step {
        case .property(let name):
            return rule[key("properties")]?.dictionary?[name] ?? rule[key("additionalProperties")]
        case .item(let index):
            let prefix = rule[key("prefixItems")]?.elements ?? []
            return prefix.indices.contains(index) ? prefix[index] : rule[key("items")]
        }
    }

    private static func forbidsValue(_ rule: JSONCheckValue) -> Bool {
        if case .boolean(false) = rule.kind { return true }
        return false
    }

    private static func expandedRules(_ roots: [JSONCheckValue], object: ObjectContext? = nil, includeAlternatives: Bool = false,
                                      evaluation: inout JSONSchemaEvaluation) throws -> [JSONCheckValue] {
        var rules: [JSONCheckValue] = [], seen = Set<Int>(), active = Set<Int>()
        let composition = includeAlternatives ? ["allOf", "anyOf", "oneOf"] : ["allOf"]
        func visit(_ rule: JSONCheckValue) throws {
            try Task.checkCancellation()
            guard !active.contains(rule.offset) else { throw JSONCheckLimit() }
            guard seen.insert(rule.offset).inserted else { return }
            guard rules.count < 64 else { throw JSONCheckLimit() }
            rules.append(rule)
            guard let fields = rule.dictionary else { return }
            active.insert(rule.offset)
            defer { active.remove(rule.offset) }
            if let reference = fields[key("$ref")] { try visit(evaluation.resolve(reference)) }
            for keyword in composition {
                for branch in fields[key(keyword)]?.elements ?? [] { try visit(branch) }
            }
            if let dependencies = fields[key("dependentSchemas")]?.dictionary, let object, !object.present.isEmpty {
                for branch in JSONSchemaEvaluation.triggeredSchemas(in: dependencies, present: object.present) { try visit(branch) }
            }
            if let condition = fields[key("if")] {
                let thenRule = fields[key("then")], elseRule = fields[key("else")]
                if case .boolean(let applies) = condition.kind {
                    if let branch = applies ? thenRule : elseRule { try visit(branch) }
                } else if includeAlternatives {
                    // Scalar candidates from either branch must pass the full rule below.
                    if let thenRule { try visit(thenRule) }
                    if let elseRule { try visit(elseRule) }
                } else if let object, (thenRule != nil || elseRule != nil), canEvaluate(condition, in: object) {
                    let applies = try evaluation.satisfies(condition, value: object.value)
                    if let branch = applies ? thenRule : elseRule { try visit(branch) }
                }
            }
        }
        for root in roots { try visit(root) }
        return rules
    }

    private static func canEvaluate(_ condition: JSONCheckValue, in object: ObjectContext) -> Bool {
        guard let editing = object.editing else { return true }
        guard let fields = condition.dictionary,
              fields.keys.allSatisfy({ $0 == key("properties") || $0 == key("required") || $0 == key("type") }) else { return false }
        var selectors = Set(fields[key("required")]?.elements?.compactMap(\.string) ?? [])
        if let properties = fields[key("properties")]?.dictionary { selectors.formUnion(properties.keys) }
        // A placeholder stands in for the edited key/value. Only independent
        // known properties can choose a branch for this incomplete draft.
        return !selectors.isEmpty && !selectors.contains(editing) && selectors.isSubset(of: object.present)
    }

    private static func key(_ value: String) -> Data { Data(value.utf8) }
}
