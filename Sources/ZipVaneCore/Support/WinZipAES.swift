import Foundation
import ZipVaneL10n
import CommonCrypto

/// WinZip AES primitives (AE-1 / AE-2), used for both writing and reading
/// AES-encrypted ZIP entries.
///
/// The scheme is: 1000 rounds of PBKDF2-HMAC-SHA1 over (password, salt) produce
/// an encryption key, a MAC key and a 2-byte verifier; the payload is encrypted
/// with AES-CTR using a little-endian block counter that starts at 1; the tail of
/// the entry is a truncated HMAC-SHA1 of the ciphertext.
enum WinZipAES {

    /// AES-256 的 salt 长度（本 App 只写这一档）。
    static let saltLength = 16
    static let verifierLength = 2
    static let macLength = 10
    /// salt + verifier + MAC, i.e. the per-entry overhead besides ciphertext.
    static let overhead = saltLength + verifierLength + macLength

    /// 规范按密钥长度分档：AES-128 salt=8、AES-192 salt=12、AES-256 salt=16。
    /// 读取端一律按 16 解会把 7-Zip/WinZip 打的 AES-128/192 包误判成密码错。
    static func saltLength(forStrength strength: Int) -> Int {
        switch strength {
        case 1: return 8    // AES-128
        case 2: return 12   // AES-192
        default: return saltLength
        }
    }

    static func overhead(forStrength strength: Int) -> Int {
        saltLength(forStrength: strength) + verifierLength + macLength
    }

    struct Keys {
        let encryption: [UInt8]
        let authentication: [UInt8]
        let verifier: [UInt8]
    }

    static func keyLength(forStrength strength: Int) -> Int {
        switch strength {
        case 1: return 16   // AES-128
        case 2: return 24   // AES-192
        default: return 32  // AES-256
        }
    }

    static func deriveKeys(password: String, salt: Data, strength: Int) throws -> Keys {
        let length = keyLength(forStrength: strength)
        var derived = [UInt8](repeating: 0, count: length * 2 + verifierLength)
        let passwordBytes = Array(password.utf8)
        let status: Int32 = passwordBytes.withUnsafeBufferPointer { pwd in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pwd.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: Int8.self) },
                    passwordBytes.count,
                    saltBytes.bindMemory(to: UInt8.self).baseAddress,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                    1000,
                    &derived,
                    derived.count
                )
            }
        }
        guard status == kCCSuccess else { throw ArchiveError.io(L10n.tr("AES 密钥派生失败（%@）", String(status))) }

        return Keys(
            encryption: Array(derived[0..<length]),
            authentication: Array(derived[length..<(length * 2)]),
            verifier: Array(derived[(length * 2)..<(length * 2 + verifierLength)])
        )
    }

    static func randomSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: saltLength)
        // SecRandomCopyBytes would need Security.framework; arc4random is
        // available everywhere and is a CSPRNG on Apple platforms.
        for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255) }
        return Data(bytes)
    }

    // MARK: - AES-CTR

    /// Encrypts or decrypts `data` in place (CTR is symmetric).
    /// `counter` is the little-endian block counter to start from; the returned
    /// counter is the next unused value.
    static func ctr(_ data: Data, key: [UInt8], counter: UInt64) throws -> (Data, UInt64) {
        guard !data.isEmpty else { return (data, counter) }
        let blockSize = 16
        let bytes = [UInt8](data)
        var output = [UInt8](repeating: 0, count: bytes.count)
        var value = counter
        var offset = 0

        // 4096 counters per batch keeps the CCCrypt call count low without
        // allocating anything large.
        while offset < bytes.count {
            let blocks = min((bytes.count - offset + blockSize - 1) / blockSize, 4096)
            var counters = [UInt8](repeating: 0, count: blocks * blockSize)
            for block in 0..<blocks {
                var v = value &+ UInt64(block)
                for index in 0..<blockSize {
                    counters[block * blockSize + index] = UInt8(truncatingIfNeeded: v & 0xFF)
                    v >>= 8
                }
            }
            let keystream = try encryptECB(Data(counters), key: key)
            let plain = [UInt8](keystream)
            let limit = min(blocks * blockSize, bytes.count - offset)
            for i in 0..<limit {
                output[offset + i] = bytes[offset + i] ^ plain[i]
            }
            offset += limit
            value &+= UInt64(blocks)
        }
        return (Data(output), value)
    }

    static func encryptECB(_ data: Data, key: [UInt8]) throws -> Data {
        guard !data.isEmpty else { return data }
        var output = Data(count: data.count)
        var written = 0
        let status = output.withUnsafeMutableBytes { outBytes -> Int32 in
            data.withUnsafeBytes { inBytes -> Int32 in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode),
                    key, key.count, nil,
                    inBytes.baseAddress, data.count,
                    outBytes.baseAddress, data.count,
                    &written
                )
            }
        }
        guard status == kCCSuccess, written == data.count else {
            throw ArchiveError.io(L10n.tr("AES 运算失败（%@）", String(status)))
        }
        return output
    }

    // MARK: - Authentication

    /// Streaming HMAC-SHA1 so the MAC can cover a multi-gigabyte payload.
    final class MACRecorder {
        private var context = CCHmacContext()
        private let key: [UInt8]

        init(key: [UInt8]) {
            self.key = key
            key.withUnsafeBufferPointer { pointer in
                CCHmacInit(&context, CCHmacAlgorithm(kCCHmacAlgSHA1), pointer.baseAddress, key.count)
            }
        }

        func update(_ data: Data) {
            guard !data.isEmpty else { return }
            data.withUnsafeBytes { raw in
                CCHmacUpdate(&context, raw.baseAddress, data.count)
            }
        }

        func finalize() -> Data {
            var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
            CCHmacFinal(&context, &digest)
            return Data(digest.prefix(WinZipAES.macLength))
        }
    }
}

/// Traditional PKWARE stream cipher, used both to read and to write legacy
/// ZIP encryption. Encryption schedules keys from the plaintext byte; the
/// 12-byte header ends with the CRC32 high byte so a wrong password is detected
/// before any payload is written.
final class ZipCrypto {
    private var key0: UInt32 = 0x1234_5678
    private var key1: UInt32 = 0x2345_6789
    private var key2: UInt32 = 0x3456_7890

    init(password: String) {
        for byte in Array(password.utf8) {
            updateKeys(byte)
        }
    }

    private func updateKeys(_ byte: UInt8) {
        key0 = CRC32.zipCryptoUpdate(key0, byte)
        key1 = (key1 &+ (key0 & 0xFF)) &* 134_775_813 &+ 1
        key2 = CRC32.zipCryptoUpdate(key2, UInt8(truncatingIfNeeded: key1 >> 24))
    }

    private var decryptByte: UInt8 {
        // Widen before multiplying: a 32-bit wrap here changes the keystream.
        let temp = UInt64(key2 | 2)
        return UInt8(truncatingIfNeeded: ((temp &* (temp ^ 1)) >> 8) & 0xFF)
    }

    func decrypt(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        var output = [UInt8](data)
        for i in 0..<output.count {
            let cipher = output[i]
            let plain = cipher ^ decryptByte
            output[i] = plain
            // PKWARE schedules keys from the *plaintext* byte, not the cipher.
            updateKeys(plain)
        }
        return Data(output)
    }

    func encrypt(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        var output = [UInt8](data)
        for i in 0..<output.count {
            let plain = output[i]
            output[i] = plain ^ decryptByte
            updateKeys(plain)
        }
        return Data(output)
    }

    /// Builds the 12-byte encryption header for an entry with the given CRC.
    func makeHeader(crc: UInt32, dosTime: UInt16, usesDataDescriptor: Bool) -> Data {
        var header = [UInt8](repeating: 0, count: 12)
        for i in 0..<11 { header[i] = UInt8.random(in: 0...255) }
        header[11] = usesDataDescriptor
            ? UInt8(truncatingIfNeeded: dosTime >> 8)
            : UInt8(truncatingIfNeeded: crc >> 24)
        return encrypt(Data(header))
    }
}

/// Decrypts one AES entry as a stream, keeping the CTR counter and the MAC
/// state across chunks so a 4 GB entry never has to be buffered.
final class AESStream {
    private let keys: WinZipAES.Keys
    private let mac: WinZipAES.MACRecorder
    private var counter: UInt64 = 1

    init(keys: WinZipAES.Keys) {
        self.keys = keys
        self.mac = WinZipAES.MACRecorder(key: keys.authentication)
    }

    func decrypt(_ data: Data) throws -> Data {
        let (plain, next) = try WinZipAES.ctr(data, key: keys.encryption, counter: counter)
        counter = next
        mac.update(data)   // the MAC covers ciphertext
        return plain
    }

    func finalize() -> Data { mac.finalize() }
}
