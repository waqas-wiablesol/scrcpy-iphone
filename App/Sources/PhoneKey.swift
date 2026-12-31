import Foundation
import ScrcpyCore
import Security

/// This iPhone's own ADB key. Android phones remember it when their user picks
/// "Always allow", so it is kept in the keychain.
final class PhoneKey: AdbSigner {
    let publicKeyPayload: [UInt8]
    private let key: SecKey

    private static let attributes: [String: Any] = [
        kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
        kSecAttrKeySizeInBits as String: 2048,
    ]
    private static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "adb-key",
        kSecAttrAccount as String: "adb-key",
    ]

    private init(_ key: SecKey) throws {
        guard let publicKey = SecKeyCopyPublicKey(key),
              let data = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
        else { throw AdbError("Could not read this iPhone's ADB key.") }
        let (modulus, exponent) = try AdbPublicKey.parsePKCS1([UInt8](data))
        publicKeyPayload = try AdbPublicKey.payload(modulus: modulus, exponent: exponent, name: "scrcpy@iphone")
        self.key = key
    }

    static func load() throws -> PhoneKey {
        if let data = stored() {
            var attributes = Self.attributes
            attributes[kSecAttrKeyClass as String] = kSecAttrKeyClassPrivate
            if let key = SecKeyCreateWithData(data as CFData, attributes as CFDictionary, nil) {
                return try PhoneKey(key)
            }
        }
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
              let data = SecKeyCopyExternalRepresentation(key, nil) as Data?
        else { throw AdbError("Could not create an ADB key on this iPhone.") }
        store(data)
        return try PhoneKey(key)
    }

    func sign(token: [UInt8]) throws -> [UInt8] {
        guard let signature = SecKeyCreateSignature(
            key, .rsaSignatureDigestPKCS1v15SHA1, Data(token) as CFData, nil
        ) as Data? else { throw AdbError("Could not sign in with this iPhone's ADB key.") }
        return [UInt8](signature)
    }

    // Some ways of installing an app outside the App Store leave it without a
    // keychain. A protected file in the app's own folder is used then.
    private static var file: URL? {
        try? FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("adb-key")
    }

    private static func stored() -> Data? {
        var query = item
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data {
            return data
        }
        return file.flatMap { try? Data(contentsOf: $0) }
    }

    private static func store(_ data: Data) {
        var query = item
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemDelete(item as CFDictionary)
        if SecItemAdd(query as CFDictionary, nil) == errSecSuccess { return }
        if var url = file {
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
    }
}
