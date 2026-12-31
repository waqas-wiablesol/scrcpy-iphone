import Foundation

/// Proves to the target who we are. The app implements it with the iPhone's
/// own key functions.
public protocol AdbSigner: AnyObject {
    /// PKCS#1 v1.5 signature of a token that is already a SHA-1 sized digest.
    func sign(token: [UInt8]) throws -> [UInt8]
    /// See `AdbPublicKey.payload`.
    var publicKeyPayload: [UInt8] { get }
}

public enum AdbPublicKey {
    private static let words = 64

    /// The text adbd stores and shows, ending in a zero byte.
    public static func payload(modulus: [UInt8], exponent: UInt32, name: String) throws -> [UInt8] {
        let encoded = try androidEncoding(modulus: modulus, exponent: exponent)
        return Array("\(Data(encoded).base64EncodedString()) \(name)".utf8) + [0]
    }

    /// Android's RSAPublicKey layout, from libcrypto_utils android_pubkey_encode:
    /// u32 words, u32 n0inv, modulus LE, R^2 mod n LE, u32 exponent.
    static func androidEncoding(modulus: [UInt8], exponent: UInt32) throws -> [UInt8] {
        let bytes = Array(modulus.drop { $0 == 0 })
        guard bytes.count == words * 4, bytes[0] & 0x80 != 0, bytes[bytes.count - 1] & 1 == 1 else {
            throw AdbError("The ADB key must be a 2048-bit RSA key.")
        }
        // Least significant word first.
        let n: [UInt32] = (0..<words).map { bytes.be32(bytes.count - 4 * ($0 + 1)) }

        // Newton's method doubles the number of correct low bits each round.
        var inverse = n[0]
        for _ in 0..<5 { inverse = inverse &* (2 &- n[0] &* inverse) }

        // 2^2048 - n equals 2^2048 mod n, as n has its top bit set. Doubling
        // it 2048 times gives 2^4096 mod n.
        var r = subtract([UInt32](repeating: 0, count: words), n)
        for _ in 0..<(words * 32) {
            let carry = r[words - 1] >> 31 == 1
            for i in stride(from: words - 1, to: 0, by: -1) { r[i] = r[i] << 1 | r[i - 1] >> 31 }
            r[0] <<= 1
            if carry || !isLess(r, n) { r = subtract(r, n) }
        }

        var out: [UInt8] = []
        out.appendLE32(UInt32(words))
        out.appendLE32(0 &- inverse)
        for word in n { out.appendLE32(word) }
        for word in r { out.appendLE32(word) }
        out.appendLE32(exponent)
        return out
    }

    private static func isLess(_ a: [UInt32], _ b: [UInt32]) -> Bool {
        for i in stride(from: words - 1, through: 0, by: -1) where a[i] != b[i] { return a[i] < b[i] }
        return false
    }

    /// a - b, wrapping around at 2^2048.
    private static func subtract(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        var result = a
        var borrow: UInt64 = 0
        for i in 0..<words {
            let value = UInt64(a[i]) &- UInt64(b[i]) &- borrow
            result[i] = UInt32(truncatingIfNeeded: value)
            borrow = value >> 63
        }
        return result
    }

    /// Reads modulus and exponent from a PKCS#1 RSAPublicKey.
    public static func parsePKCS1(_ der: [UInt8]) throws -> (modulus: [UInt8], exponent: UInt32) {
        var position = 0
        func element(_ tag: UInt8) throws -> Range<Int> {
            guard position + 2 <= der.count, der[position] == tag else { throw AdbError("Unreadable RSA key.") }
            var length = Int(der[position + 1])
            position += 2
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard (1...3).contains(count), position + count <= der.count else {
                    throw AdbError("Unreadable RSA key.")
                }
                length = der[position..<(position + count)].reduce(0) { $0 << 8 | Int($1) }
                position += count
            }
            guard position + length <= der.count else { throw AdbError("Unreadable RSA key.") }
            return position..<(position + length)
        }
        _ = try element(0x30)
        let modulus = try element(0x02)
        position = modulus.upperBound
        let exponent = try element(0x02)
        guard exponent.count <= 4 else { throw AdbError("Unreadable RSA key.") }
        return (Array(der[modulus]), der[exponent].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
    }
}
