import Foundation

struct JSONCheckLimit: Error {}

struct JSONCheckSyntax: Error {
    let offset: Int
    let message: String
    let repair: (offset: Int, kind: LocalJSONCheck.PunctuationRepair.Kind)?
    let firstPropertyOffset: Int?

    init(offset: Int, message: String, repair: (Int, LocalJSONCheck.PunctuationRepair.Kind)? = nil, firstPropertyOffset: Int? = nil) {
        self.offset = offset
        self.message = message
        self.repair = repair
        self.firstPropertyOffset = firstPropertyOffset
    }
}

struct JSONCheckValue: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case object([Data: JSONCheckValue])
        case array([JSONCheckValue])
        case string(Data)
        case number(JSONCheckNumber)
        case boolean(Bool)
        case null
    }

    let range: Range<Int>
    let kind: Kind
    var leadingOffset: Int
    var offset: Int { range.lowerBound }

    init(offset: Int, end: Int? = nil, kind: Kind) {
        range = offset..<(end ?? offset)
        self.kind = kind
        leadingOffset = offset
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.kind == rhs.kind }
    func hash(into hasher: inout Hasher) { hasher.combine(kind) }

    var dictionary: [Data: Self]? {
        if case .object(let values) = kind { return values }
        return nil
    }
    var elements: [Self]? {
        if case .array(let values) = kind { return values }
        return nil
    }
    var string: Data? {
        if case .string(let value) = kind { return value }
        return nil
    }
    var number: JSONCheckNumber? {
        if case .number(let value) = kind { return value }
        return nil
    }
}

/// JSON numbers compare by value, without rounding large integers through
/// binary floating point. Coefficients have no leading or trailing zeroes.
struct JSONCheckNumber: Comparable, Hashable, Sendable {
    let digits: [UInt8]
    let exponent: Int
    let negative: Bool

    var isInteger: Bool { exponent >= 0 }

    var positiveCoefficient: UInt64? {
        guard !negative, digits.first != 48, digits.count <= 18 else { return nil }
        return digits.reduce(0) { $0 * 10 + UInt64($1 - 48) }
    }

    func isMultiple(of divisor: UInt64, divisorExponent: Int, check: () throws -> Void) throws -> Bool {
        if digits.first == 48 { return true }
        // A normalized coefficient has no trailing zero, so it cannot
        // absorb another factor of ten when the divisor's exponent is larger.
        guard exponent >= divisorExponent else { return false }
        var remainder: UInt64 = 0
        for (offset, digit) in digits.enumerated() {
            if offset.isMultiple(of: 1024) { try check() }
            // The admitted divisor has up to 18 digits.
            remainder = (remainder * 10 + UInt64(digit - 48)) % divisor
        }
        var power = exponent - divisorExponent
        var factor = 10 % divisor
        // Apply powers of ten modulo the divisor without allocating zeros or
        // converting the quotient to a floating-point value.
        while remainder != 0 && power > 0 {
            if power & 1 != 0 { remainder = divisor.dividingFullWidth(remainder.multipliedFullWidth(by: factor)).remainder }
            power >>= 1
            if power > 0 { factor = divisor.dividingFullWidth(factor.multipliedFullWidth(by: factor)).remainder }
        }
        return remainder == 0
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.negative != rhs.negative { return lhs.negative }
        let leftZero = lhs.digits.first == 48
        let rightZero = rhs.digits.first == 48
        if leftZero || rightZero { return leftZero && !rightZero }
        let leftPlace = lhs.digits.count + lhs.exponent
        let rightPlace = rhs.digits.count + rhs.exponent
        if leftPlace != rightPlace {
            return lhs.negative ? leftPlace > rightPlace : leftPlace < rightPlace
        }
        return lhs.negative ? rhs.digits.lexicographicallyPrecedes(lhs.digits)
            : lhs.digits.lexicographicallyPrecedes(rhs.digits)
    }

    fileprivate init(_ token: ArraySlice<UInt8>, spelling: JSONNumberSpelling) throws {
        var coefficient = Array(token[spelling.integer])
        coefficient.append(contentsOf: token[spelling.fraction])
        var power = 0
        for digit in token[spelling.power] {
            guard power <= 100_000 else { throw JSONCheckLimit() }
            power = power * 10 + Int(digit - 48)
        }
        if spelling.negativePower { power = -power }
        if let first = coefficient.firstIndex(where: { $0 != 48 }),
           let last = coefficient.lastIndex(where: { $0 != 48 }) {
            digits = Array(coefficient[first...last])
            exponent = power - spelling.fraction.count + coefficient.count - last - 1
            negative = spelling.negative
        } else {
            digits = [48]
            exponent = 0
            negative = false
        }
    }
}

private struct JSONNumberSpelling {
    let negative: Bool
    let integer: Range<Int>
    let fraction: Range<Int>
    let negativePower: Bool
    let power: Range<Int>

    init?(_ token: ArraySlice<UInt8>) throws {
        var index = token.startIndex
        func take(_ byte: UInt8) -> Bool {
            guard index < token.endIndex, token[index] == byte else { return false }
            index += 1
            return true
        }
        func readDigits() throws -> Range<Int> {
            let start = index
            while index < token.endIndex, (48...57).contains(token[index]) {
                if index & 1023 == 0 { try Task.checkCancellation() }
                index += 1
            }
            return start..<index
        }
        negative = take(45)
        integer = try readDigits()
        guard !integer.isEmpty, token[integer.lowerBound] != 48 || integer.count == 1 else { return nil }
        if take(46) {
            fraction = try readDigits()
            guard !fraction.isEmpty else { return nil }
        } else {
            fraction = index..<index
        }
        if take(69) || take(101) {
            negativePower = take(45)
            if !negativePower { _ = take(43) }
            power = try readDigits()
            guard !power.isEmpty else { return nil }
        } else {
            negativePower = false
            power = index..<index
        }
        guard index == token.endIndex else { return nil }
    }
}

struct JSONCheckReader {
    private let bytes: [UInt8]
    private let allowsComments: Bool
    private let forJSON5Navigation: Bool
    private let cancelled: () -> Bool
    private var cursor = 0
    private var token: JSONTextTokens.Token?
    private var consumedEnd = 0

    private enum ReadMode { case syntax, validation, values }

    private struct Container {
        let object: Bool
        let offset: Int
        var property: (name: Data, offset: Int)?
        var validatedNames: [Data: Int] = [:]
        var properties: [Data: JSONCheckValue] = [:]
        var elements: [JSONCheckValue] = []

        var terminator: UInt8 { object ? 125 : 93 }
        var missingSeparator: String {
            object ? "Expected a comma or a closing brace." : "Expected a comma or a closing bracket."
        }
        func value(endingAt end: Int) -> JSONCheckValue {
            .init(offset: offset, end: end, kind: object ? .object(properties) : .array(elements))
        }

        mutating func append(_ value: JSONCheckValue) {
            if let property {
                var member = value
                member.leadingOffset = property.offset
                properties[property.name] = member
            } else {
                elements.append(value)
            }
        }
    }

    init(_ bytes: [UInt8], allowsComments: Bool, forJSON5Navigation: Bool = false,
         cancelled: @escaping () -> Bool = { Task.isCancelled }) {
        self.bytes = bytes
        self.allowsComments = allowsComments || forJSON5Navigation
        self.forJSON5Navigation = forJSON5Navigation
        self.cancelled = cancelled
    }

    mutating func read() throws -> JSONCheckValue {
        if forJSON5Navigation {
            if cancelled() { throw CancellationError() }
            // Use the native grammar for JSON5-only scalars. The tree below
            // preserves exact source ranges and checks decoded member names.
            do {
                try autoreleasepool {
                    _ = try JSONSerialization.jsonObject(with: Data(bytes), options: [.json5Allowed, .fragmentsAllowed])
                }
            } catch { throw JSONCheckSyntax(offset: 0, message: "The JSON5 document could not be parsed.") }
        }
        guard let value = try document(.values) else { throw JSONCheckLimit() }
        return value
    }

    mutating func validateSyntax() throws {
        _ = try document(.syntax)
    }

    mutating func validateDocument() throws {
        _ = try document(.validation)
    }

    private mutating func document(_ mode: ReadMode) throws -> JSONCheckValue? {
        let retainingValues = mode == .values
        var containers: [Container] = []
        var nodes = 0
        try advance()
        while true {
            if mode != .syntax {
                nodes += 1
                guard containers.count <= 64, nodes <= 65_536 else { throw JSONCheckLimit() }
            }
            var finished: JSONCheckValue?
            if let token, case .symbol(let symbol) = token.kind, symbol == 123 || symbol == 91 {
                guard containers.count < 512 else { throw JSONCheckLimit() }
                var container = Container(object: symbol == 123, offset: token.range.lowerBound)
                try advance()
                if try !consume(container.terminator) {
                    guard self.token != nil else { throw missingEnd(of: container) }
                    if container.object { try readProperty(&container, mode: mode) }
                    containers.append(container)
                    continue
                }
                finished = retainingValues ? container.value(endingAt: consumedEnd) : nil
            } else {
                finished = try readScalar(retainingValues: retainingValues)
            }
            while var container = containers.popLast() {
                if let finished { container.append(finished) }
                if try !consume(container.terminator) {
                    guard token != nil else { throw missingEnd(of: container) }
                    let separator = offset
                    guard try consume(44) else {
                        throw missing(.comma, container.missingSeparator,
                                      mayInsert: container.object ? beginsProperty : beginsValue)
                    }
                    if !allowsComments && token?.kind == .symbol(container.terminator) {
                        throw JSONCheckSyntax(offset: separator, message: "Remove the trailing comma.",
                                              repair: (separator, .removeTrailingComma))
                    }
                    let endedAfterComma = allowsComments ? try consume(container.terminator) : false
                    if !endedAfterComma {
                        if allowsComments && token == nil { throw missingEnd(of: container) }
                        if container.object { try readProperty(&container, mode: mode) }
                        containers.append(container)
                        break
                    }
                }
                finished = retainingValues ? container.value(endingAt: consumedEnd) : nil
            }
            if containers.isEmpty {
                guard token == nil else { throw error("Unexpected text after the JSON value.") }
                return finished
            }
        }
    }

    private var offset: Int { token?.range.lowerBound ?? bytes.count }
    private func error(_ message: String) -> JSONCheckSyntax { .init(offset: offset, message: message) }
    private func missing(_ delimiter: LocalJSONCheck.Delimiter, _ message: String, mayInsert: Bool) -> JSONCheckSyntax {
        .init(offset: offset, message: message, repair: mayInsert ? (consumedEnd, .insert(delimiter)) : nil)
    }

    private func missingEnd(of container: Container) -> JSONCheckSyntax {
        if container.object { return missing(.closingBrace, "Close the object with }.", mayInsert: true) }
        return missing(.closingBracket, "Close the array with ].", mayInsert: true)
    }

    private var beginsProperty: Bool {
        guard let token, token.kind == .value else { return false }
        return forJSON5Navigation || bytes[token.range.lowerBound] == 34
    }

    private var beginsValue: Bool {
        guard let token else { return false }
        switch token.kind {
        case .symbol(91), .symbol(123): return true
        case .value:
            switch bytes[token.range.lowerBound] {
            case 34, 45, 48...57, 102, 110, 116: return true
            default: return false
            }
        default: return false
        }
    }

    private mutating func advance() throws {
        if cancelled() { throw CancellationError() }
        if let token { consumedEnd = token.range.upperBound }
        do {
            repeat {
                token = try JSONTextTokens.next(bytes, cursor: &cursor, allowsComments: allowsComments,
                    allowsJSON5: forJSON5Navigation, cancelled: cancelled)
            } while token?.kind == .lineComment || token?.kind == .blockComment
        } catch let failure as JSONTextTokens.Incomplete {
            let message = failure.comment ? "Close the block comment with */."
                : forJSON5Navigation ? "Close the string with its opening quote." : "Close the string with a double quote."
            throw JSONCheckSyntax(offset: failure.offset, message: message)
        }
    }

    private mutating func consume(_ symbol: UInt8) throws -> Bool {
        guard token?.kind == .symbol(symbol) else { return false }
        try advance()
        return true
    }

    private func string(_ token: JSONTextTokens.Token, retainingValue: Bool) throws -> Data? {
        let contents = bytes[(token.range.lowerBound + 1)..<(token.range.upperBound - 1)]
        if !contents.contains(92) {
            guard forJSON5Navigation || contents.allSatisfy({ $0 >= 32 }),
                  String(bytes: contents, encoding: .utf8) != nil else {
                throw error("Check the string’s escapes and control characters.")
            }
            return retainingValue ? Data(contents) : nil
        }
        let decoded = try? autoreleasepool {
            let options: JSONSerialization.ReadingOptions = forJSON5Navigation ? [.json5Allowed, .fragmentsAllowed] : [.fragmentsAllowed]
            return try JSONSerialization.jsonObject(with: Data(bytes[token.range]), options: options) as? String
        }
        guard let decoded else { throw error("Check the string’s escapes and control characters.") }
        return retainingValue ? Data(decoded.utf8) : nil
    }

    private mutating func readScalar(retainingValues: Bool) throws -> JSONCheckValue? {
        guard let token, token.kind == .value else { throw error("Expected a JSON value.") }
        let literal = bytes[token.range]
        let kind: JSONCheckValue.Kind?
        if literal.first == 34 || forJSON5Navigation && literal.first == 39 {
            kind = try string(token, retainingValue: retainingValues).map(JSONCheckValue.Kind.string)
        } else if literal.elementsEqual("true".utf8) { kind = .boolean(true) }
        else if literal.elementsEqual("false".utf8) { kind = .boolean(false) }
        else if literal.elementsEqual("null".utf8) { kind = .null }
        // Pointers use scalar locations, so JSON5 numbers only need their
        // original ranges. They never enter the JSON Schema value checker.
        else if forJSON5Navigation { kind = .null }
        else if let spelling = try JSONNumberSpelling(literal) {
            kind = retainingValues ? .number(try JSONCheckNumber(literal, spelling: spelling)) : nil
        } else { throw error("Expected a JSON string, number, true, false or null.") }
        try advance()
        guard retainingValues, let kind else { return nil }
        return .init(offset: token.range.lowerBound, end: token.range.upperBound, kind: kind)
    }

    private mutating func readProperty(_ container: inout Container, mode: ReadMode) throws {
        guard let token, beginsProperty else {
            throw error("Expected a property name in double quotes.")
        }
        let name = try propertyName(token, retainingValue: mode != .syntax)
        if let name {
            let offset = token.range.lowerBound
            let first: Int?
            if mode == .values {
                first = container.properties[name]?.leadingOffset
                container.property = (name, offset)
            } else {
                first = container.validatedNames.updateValue(offset, forKey: name)
            }
            if let first {
                throw JSONCheckSyntax(offset: offset, message: "A property name repeats in this object.", firstPropertyOffset: first)
            }
        }
        try advance()
        guard try consume(58) else {
            throw missing(.colon, "Expected a colon after the property name.", mayInsert: beginsValue)
        }
    }

    private func propertyName(_ token: JSONTextTokens.Token, retainingValue: Bool) throws -> Data? {
        let spelling = bytes[token.range]
        if !forJSON5Navigation || spelling.first == 34 || spelling.first == 39 {
            return try string(token, retainingValue: retainingValue)
        }
        guard retainingValue else { return nil }
        if !spelling.contains(92) { return Data(spelling) }
        let decoded = try? autoreleasepool {
            var source = Data([123])
            source.append(contentsOf: spelling)
            source.append(contentsOf: [58, 48, 125])
            let member = try JSONSerialization.jsonObject(with: source, options: [.json5Allowed]) as? [String: Int]
            return member?.keys.first
        }
        guard let decoded else { throw error("The JSON5 property name could not be read.") }
        return Data(decoded.utf8)
    }
}
