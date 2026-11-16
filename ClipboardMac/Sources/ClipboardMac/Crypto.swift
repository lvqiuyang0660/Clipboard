import Foundation
import CommonCrypto

// MARK: - 与 Windows 端 Sync.cs / Cipher 1:1 对齐
//
//   encKey = SHA256(master || "enc")
//   macKey = SHA256(master || "mac")
//   Seal   = IV(16) || AES-256-CBC-PKCS7(plain) || HMAC-SHA256(macKey, IV||cipher)(32)
//   Open   = 先验 MAC（Encrypt-then-MAC），再解密
//
// 配对临时密钥：PBKDF2-HMAC-**SHA1**(code, "ClipboardHelper-LAN-Pair-v1", 20000, 32)
// .NET Rfc2898DeriveBytes 默认 PRF 是 HMAC-SHA1；CryptoKit 没有 PBKDF2，必须走 CommonCrypto。

func pbkdf2SHA1(password: String, salt: [UInt8], rounds: UInt32, keyLength: Int) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: keyLength)
    let status = password.withCString { (pass: UnsafePointer<CChar>) -> Int32 in
        salt.withUnsafeBufferPointer { (saltBuf: UnsafeBufferPointer<UInt8>) -> Int32 in
            out.withUnsafeMutableBufferPointer { (outBuf: UnsafeMutableBufferPointer<UInt8>) -> Int32 in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pass,
                    password.utf8.count,
                    saltBuf.baseAddress,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                    rounds,
                    outBuf.baseAddress,
                    keyLength
                )
            }
        }
    }
    return status == kCCSuccess ? out : []
}

func deriveFromCode(_ code: String) -> [UInt8] {
    pbkdf2SHA1(
        password: code,
        salt: Array("ClipboardHelper-LAN-Pair-v1".utf8),
        rounds: 20000,
        keyLength: 32
    )
}

func hmacSHA256(key: [UInt8], data: [UInt8]) -> [UInt8] {
    var mac = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    key.withUnsafeBufferPointer { keyBuf in
        data.withUnsafeBufferPointer { dataBuf in
            mac.withUnsafeMutableBufferPointer { macBuf in
                CCHmac(
                    CCHmacAlgorithm(kCCHmacAlgSHA256),
                    keyBuf.baseAddress, key.count,
                    dataBuf.baseAddress, data.count,
                    macBuf.baseAddress
                )
            }
        }
    }
    return mac
}

func aesCBC(operation: Int, data: [UInt8], key: [UInt8], iv: [UInt8]) -> [UInt8]? {
    guard key.count == kCCKeySizeAES256, iv.count == kCCBlockSizeAES128 else { return nil }
    let capacity = data.count + kCCBlockSizeAES128
    var out = [UInt8](repeating: 0, count: capacity)
    var moved: size_t = 0

    let status = key.withUnsafeBufferPointer { (keyBuf: UnsafeBufferPointer<UInt8>) -> CCCryptorStatus in
        iv.withUnsafeBufferPointer { (ivBuf: UnsafeBufferPointer<UInt8>) -> CCCryptorStatus in
            data.withUnsafeBufferPointer { (dataBuf: UnsafeBufferPointer<UInt8>) -> CCCryptorStatus in
                out.withUnsafeMutableBufferPointer { (outBuf: UnsafeMutableBufferPointer<UInt8>) -> CCCryptorStatus in
                    var written: size_t = 0
                    let s = CCCrypt(
                        CCOperation(operation),
                        CCAlgorithm(kCCAlgorithmAES128),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyBuf.baseAddress, key.count,
                        ivBuf.baseAddress,
                        dataBuf.baseAddress, data.count,
                        outBuf.baseAddress, capacity,
                        &written
                    )
                    moved = written
                    return s
                }
            }
        }
    }

    guard status == kCCSuccess else { return nil }
    return Array(out.prefix(moved))
}

func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for i in 0..<a.count { diff |= a[i] ^ b[i] }
    return diff == 0
}

struct Cipher {
    let encKey: [UInt8]
    let macKey: [UInt8]

    init(master: [UInt8]) {
        encKey = sha256Bytes(master + Array("enc".utf8))
        macKey = sha256Bytes(master + Array("mac".utf8))
    }

    func seal(_ plain: [UInt8]) -> [UInt8]? {
        let iv = randomBytes(16)
        guard let cipher = aesCBC(operation: Int(kCCEncrypt), data: plain, key: encKey, iv: iv) else {
            return nil
        }
        let macInput = iv + cipher
        return macInput + hmacSHA256(key: macKey, data: macInput)
    }

    func open(_ data: [UInt8]) -> [UInt8]? {
        // 至少 IV(16) + 一个 AES 块(16) + MAC(32)
        guard data.count >= 16 + 16 + 32 else { return nil }
        let macInput = Array(data.prefix(data.count - 32))
        let mac = Array(data.suffix(32))
        guard constantTimeEqual(mac, hmacSHA256(key: macKey, data: macInput)) else { return nil }
        let iv = Array(macInput.prefix(16))
        let cipher = Array(macInput.dropFirst(16))
        return aesCBC(operation: Int(kCCDecrypt), data: cipher, key: encKey, iv: iv)
    }
}
