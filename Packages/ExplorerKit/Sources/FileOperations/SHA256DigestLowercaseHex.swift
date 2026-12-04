import CryptoKit

extension SHA256Digest {
    private static let hexDigits = Array("0123456789abcdef".utf8)

    var lowercaseHex: String {
        String(unsafeUninitializedCapacity: Self.byteCount * 2) { output in
            withUnsafeBytes { bytes in
                for (index, byte) in bytes.enumerated() {
                    output[index * 2] = Self.hexDigits[Int(byte >> 4)]
                    output[index * 2 + 1] = Self.hexDigits[Int(byte & 15)]
                }
                return bytes.count * 2
            }
        }
    }
}
