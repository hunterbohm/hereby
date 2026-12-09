import CryptoKit
import Foundation

/// Hereby's sealed box, the same bytes as `hereby-review/web/box.mjs`: HKDF-SHA256 over the secret, then AES-256-GCM.
/// The kind and the id are bound into every seal, so a review box never opens as an answer and a box never opens under
/// another id.
public enum HerebyBox {
    public enum Failure: Error, Equatable {
        case notBase64
        case malformedBox
        case wrongKeyOrTampered
        case notJSON
    }

    private static let accessInfo = "hereby/review-access/v1"
    private static let keyInfo = "hereby/review-key/v1"
    private static let tagLength = 16

    public static func b64u(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Reads the URL-safe alphabet only, the one form every Hereby box and id is written in.
    public static func unb64u(_ text: String) throws -> Data {
        let urlSafe = text.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"): true
            default: false
            }
        }
        guard urlSafe, text.utf8.count % 4 != 1 else { throw Failure.notBase64 }
        var standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        standard += String(repeating: "=", count: (4 - standard.count % 4) % 4)
        guard let data = Data(base64Encoded: standard) else { throw Failure.notBase64 }
        return data
    }

    public static func newSecret() -> String { b64u(random(32)) }

    /// An id starts with a letter, a digit or `_`, because a command line reads a leading `-` as an option.
    public static func newId() -> String {
        while true {
            let id = b64u(random(16))
            if !id.hasPrefix("-") { return id }
        }
    }

    public static func derive(secret: String, info: String, byteCount: Int = 32) throws -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: try unb64u(secret)), salt: Data(count: 32),
                               info: Data(info.utf8), outputByteCount: byteCount)
    }

    /// The bearer token a phone shows Hereby Relay for one review. The relay keeps only its hash.
    public static func access(secret: String) throws -> String {
        try derive(secret: secret, info: accessInfo, byteCount: 32).withUnsafeBytes { b64u(Data($0)) }
    }

    /// The id Hereby Relay files a drop under. The relay sees only this hash of the drop's key, and the same key always
    /// lands in the same slot, so a newer drop replaces the older one. Same bytes as `box.mjs`'s `dropId`.
    public static func dropId(secret: String, key name: String) throws -> String {
        try derive(secret: secret, info: "hereby/drop-id/v1:\(name)", byteCount: 16).withUnsafeBytes { b64u(Data($0)) }
    }

    public static func accessHash(secret: String) throws -> String {
        b64u(Data(SHA256.hash(data: Data(try access(secret: secret).utf8))))
    }

    public static func seal<T: Encodable>(secret: String, kind: String, id: String, value: T) throws -> SealedBox {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let nonce = AES.GCM.Nonce()
        let sealed = try AES.GCM.seal(try encoder.encode(value), using: try derive(secret: secret, info: keyInfo),
                                      nonce: nonce, authenticating: aad(kind, id))
        return SealedBox(iv: b64u(Data(nonce)), ct: b64u(sealed.ciphertext + sealed.tag))
    }

    public static func open<T: Decodable>(secret: String, kind: String, id: String, box: SealedBox,
                                          as type: T.Type = T.self) throws -> T {
        let body = try unb64u(box.ct)
        guard body.count >= tagLength, let nonce = try? AES.GCM.Nonce(data: try unb64u(box.iv)) else {
            throw Failure.malformedBox
        }
        let key = try derive(secret: secret, info: keyInfo)
        let plain: Data
        do {
            let sealed = try AES.GCM.SealedBox(nonce: nonce, ciphertext: body.dropLast(tagLength), tag: body.suffix(tagLength))
            plain = try AES.GCM.open(sealed, using: key, authenticating: aad(kind, id))
        } catch {
            throw Failure.wrongKeyOrTampered
        }
        do {
            return try JSONDecoder().decode(type, from: plain)
        } catch {
            throw Failure.notJSON
        }
    }

    private static func aad(_ kind: String, _ id: String) -> Data { Data("hereby/\(kind)/v1:\(id)".utf8) }

    private static func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}
