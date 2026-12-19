#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// At-rest encryption for clipboard history blobs and the index.
///
/// Clipboard contents (full text, image PNG bytes) and the index that previews
/// them are sensitive — they routinely hold passwords, tokens, and private
/// messages. They are encrypted on disk with AES-GCM (authenticated) under a
/// 256-bit key derived from the same device secret that backs
/// the typing-history database (`DatabaseKey`), so no new secret is introduced
/// and the key never lands on disk in plaintext. CryptoKit ships with the OS —
/// no added dependency. #2560: elsewhere (Windows, Linux) swift-crypto's `Crypto`, the same API.
///
/// Sealed boxes are stored in CryptoKit's `combined` form (nonce ‖ ciphertext ‖
/// tag), so each blob is self-describing. `decryptOrPlaintext` migrates clips
/// written by older, unencrypted builds: if a payload doesn't authenticate as a
/// sealed box it's treated as legacy plaintext and re-encrypted on next write.
public enum ClipboardCrypto {

    /// #1285: where a store gets its key; throws while the device secret is unavailable.
    /// ClipboardStore asks again on its next write until one call succeeds (never pinned).
    /// #2560: the app supplies it (Mac: `ClipboardCrypto.deviceKey`, the DatabaseKey file's secret through `key(secret:)`).
    public typealias KeySource = @Sendable () throws -> SymmetricKey

    /// The key from a device secret: SHA-256 of its UTF-8 bytes. #1285: the app reads the secret and
    /// throws when it cannot; there is no fallback secret, so nothing is ever sealed under a key anyone could compute.
    public static func key(secret: String) -> SymmetricKey {
        SymmetricKey(data: SHA256.hash(data: Data(secret.utf8)))
    }

    /// Encrypts `plaintext` into a self-contained sealed box (nonce ‖ ct ‖ tag).
    public static func encrypt(_ plaintext: Data, key: SymmetricKey) throws -> Data {
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else {
            throw CocoaError(.coderInvalidValue)
        }
        return combined
    }

    /// Decrypts a sealed box produced by `encrypt`. Throws if tampered/wrong key.
    public static func decrypt(_ ciphertext: Data, key: SymmetricKey) throws -> Data {
        let box = try AES.GCM.SealedBox(combined: ciphertext)
        return try AES.GCM.open(box, using: key)
    }

    /// Returns decrypted bytes, or — for blobs written by a pre-encryption build
    /// that fail to authenticate as a sealed box — the bytes unchanged. Lets old
    /// histories keep working; the next write re-persists them encrypted.
    @_spi(ProsperApp) public static func decryptOrPlaintext(_ data: Data, key: SymmetricKey) -> Data {
        (try? decrypt(data, key: key)) ?? data
    }
}
