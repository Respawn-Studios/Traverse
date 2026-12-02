/// Java translates Unicode escapes before recognizing strings and comments.
/// The shared structural tools use literal source offsets, so conservatively
/// stop when an escape could introduce or remove a delimiter in that source.
enum EditorJavaLexical {
    static func structuralFallback(_ units: [UInt16], cancelled: () -> Bool) -> TextSyntaxResult.Fallback? {
        var index = 0, slashes = 0, nextPoll = 0
        let delimiters: Set<UInt16> = [9, 10, 12, 13, 32, 34, 39, 40, 41, 42, 47, 59, 60, 61, 62, 91, 92, 93, 123, 125]
        while index < units.count {
            if index >= nextPoll {
                if cancelled() { return .cancelled }
                nextPoll = index + 256
            }
            guard units[index] == 92 else { slashes = 0; index += 1; continue }
            let eligible = slashes.isMultiple(of: 2)
            slashes += 1; index += 1
            guard eligible, index < units.count, units[index] == 117 else { continue }
            var digits = index
            while digits < units.count, units[digits] == 117 {
                if digits.isMultiple(of: 256), cancelled() { return .cancelled }
                digits += 1
            }
            guard digits + 4 <= units.count else { continue }
            var decoded: UInt16 = 0, valid = true
            for digit in units[digits..<digits + 4] {
                decoded <<= 4
                switch digit {
                case 48...57: decoded |= digit - 48
                case 65...70: decoded |= digit - 55
                case 97...102: decoded |= digit - 87
                default: valid = false
                }
            }
            guard valid else { continue }
            if delimiters.contains(decoded) { return .escapedJavaStructure }
            index = digits + 4; slashes = 0
        }
        return nil
    }

    static func textBlockStarts(_ units: [UInt16], at start: Int, cancelled: () -> Bool) -> Bool {
        var offset = start + 3
        while offset < units.count, [9, 12, 32].contains(units[offset]) {
            if offset.isMultiple(of: 256), cancelled() { return false }
            offset += 1
        }
        return offset < units.count && (units[offset] == 10 || units[offset] == 13)
    }

    static func numberEnd(_ units: [UInt16], at start: Int, cancelled: () -> Bool) -> Int? {
        var index = start
        func current() -> UInt16? { index < units.count ? units[index] : nil }
        func digits(_ radix: Int) -> Bool {
            while let unit = current(), unit == 95 || (48..<(48 + (radix == 2 ? 2 : 10))).contains(Int(unit))
                || radix == 16 && ((65...70).contains(unit) || (97...102).contains(unit)) {
                if index.isMultiple(of: 256), cancelled() { return false }
                index += 1
            }
            return true
        }
        let prefix = units[start] == 48 && start + 1 < units.count ? units[start + 1] : 0
        let radix = prefix == 88 || prefix == 120 ? 16 : prefix == 66 || prefix == 98 ? 2 : 10
        if radix != 10 { index += 2 }
        guard digits(radix) else { return nil }
        if radix != 2, current() == 46 {
            index += 1
            guard digits(radix) else { return nil }
        }
        let exponents: [UInt16] = radix == 16 ? [80, 112] : radix == 10 ? [69, 101] : []
        let exponent = current().map(exponents.contains) == true
        if exponent {
            index += 1
            if current() == 43 || current() == 45 { index += 1 }
            guard digits(10) else { return nil }
        }
        if let suffix = current(), [76, 108].contains(suffix) || (radix == 10 || exponent) && [68, 70, 100, 102].contains(suffix) {
            index += 1
        }
        return index
    }
}
