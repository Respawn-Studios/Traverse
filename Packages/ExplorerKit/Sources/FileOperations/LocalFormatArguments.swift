import Foundation

/// Parses argument references in a bounded Cocoa printf-style format without
/// passing the content to a formatting function.
enum LocalFormatArguments {
    enum Width: Equatable { case byte, short, integer, long, longLong, size, difference, largest }
    enum Kind: Equatable {
        case object, signed(Width), unsigned(Width), scalar, wideScalar, codeUnit, narrowString, wideString, unicodeString
        case double, longDouble, pointer
    }

    private enum Position { case implicit, explicit(Int), invalid }
    private enum Count { case implicit, explicit }
    private enum Length: UInt8 {
        case short = 104, long = 108, extended = 76, size = 122, difference = 116, largest = 106, longLong = 113
    }

    private static let maximumBytes = 16 << 10
    private static let maximumArguments = 64
    private static let flags: Set<UInt8> = [35, 48, 45, 43, 39]
    private static let floatingConversions: Set<UInt8> = [97, 65, 101, 69, 102, 70, 103, 71]

    static func read(_ text: Data) -> [Int: Kind]? {
        guard text.count <= maximumBytes else { return nil }
        var scanner = Scanner(bytes: Array(text))
        return scanner.read()
    }

    private struct Scanner {
        let bytes: [UInt8]
        var offset = 0
        var sequentialIndex = 1
        var mode: Count?
        var arguments: [Int: Kind] = [:]
        var current: UInt8? { offset < bytes.count ? bytes[offset] : nil }

        private mutating func take(_ unit: UInt8) -> Bool {
            guard current == unit else { return false }
            offset += 1
            return true
        }

        mutating func read() -> [Int: Kind]? {
            while let unit = current {
                offset += 1
                guard unit == 37, !take(37) else { continue } // %% prints one literal percent.
                guard directive() else { return nil }
            }
            return arguments
        }

        private mutating func directive() -> Bool {
            let position = argumentPosition()
            // Xcode's named substitution is not a Cocoa object argument.
            if current == 35 && offset + 1 < bytes.count && bytes[offset + 1] == 64 { return false }
            while let flag = current, flags.contains(flag) { offset += 1 }
            guard fieldWidth() else { return false }
            if take(46), !fieldWidth() { return false }
            let modifier = length()
            guard let conversion = current, let kind = Self.kind(conversion, length: modifier) else { return false }
            offset += 1
            return register(kind, at: position)
        }

        private mutating func fieldWidth() -> Bool {
            if take(42) { return register(.signed(.integer), at: argumentPosition()) }
            while let digit = current, (48...57).contains(digit) { offset += 1 }
            return true
        }

        private mutating func argumentPosition() -> Position {
            let start = offset
            var index = 0
            while let digit = current, (48...57).contains(digit) {
                index = min(maximumArguments + 1, index * 10 + Int(digit - 48))
                offset += 1
            }
            guard offset > start, take(36) else {
                offset = start
                return .implicit
            }
            return (1...maximumArguments).contains(index) ? .explicit(index) : .invalid
        }

        private mutating func register(_ kind: Kind, at position: Position) -> Bool {
            let index: Int
            switch position {
            case .invalid: return false
            case .implicit:
                guard mode != .explicit, sequentialIndex <= maximumArguments else { return false }
                mode = .implicit
                index = sequentialIndex
                sequentialIndex += 1
            case .explicit(let specified):
                guard mode != .implicit else { return false }
                mode = .explicit
                index = specified
            }
            if let existing = arguments[index], existing != kind { return false }
            arguments[index] = kind
            return true
        }

        private enum Modifier: Equatable { case none, integer(Width), longDouble }

        private mutating func length() -> Modifier {
            guard let byte = current, let word = Length(rawValue: byte) else { return .none }
            offset += 1
            return switch word {
            case .short: .integer(take(104) ? .byte : .short)
            case .long: .integer(take(108) ? .longLong : .long)
            case .extended: .longDouble
            case .size: .integer(.size)
            case .difference: .integer(.difference)
            case .largest: .integer(.largest)
            case .longLong: .integer(.longLong)
            }
        }

        private static func kind(_ conversion: UInt8, length: Modifier) -> Kind? {
            if floatingConversions.contains(conversion) {
                return switch length {
                case .none, .integer(.long): .double
                case .longDouble: .longDouble
                default: nil
                }
            }
            switch conversion {
            case 68 where length == .none: return .signed(.integer)
            case 79 where length == .none, 85 where length == .none: return .unsigned(.integer)
            case 100, 105, 117, 111, 120, 88:
                let width: Width
                switch length {
                case .none: width = .integer
                case .integer(let declared): width = declared
                case .longDouble: return nil
                }
                return conversion == 100 || conversion == 105 ? .signed(width) : .unsigned(width)
            case 64 where length == .none: return .object
            case 99 where length == .none: return .scalar
            case 99 where length == .integer(.long): return .wideScalar
            case 67 where length == .none: return .codeUnit
            case 115 where length == .none: return .narrowString
            case 115 where length == .integer(.long): return .wideString
            case 83 where length == .none: return .unicodeString
            case 112 where length == .none: return .pointer
            default: return nil
            }
        }
    }
}
