import CryptoKit
import Foundation
import ProsperCore

// The Mac side of ProsperCore's clipboard seams (#2560): the device key the store seals under. The core keeps the
// sealing (AES-GCM) and the derivation from a secret (`ClipboardCrypto.key(secret:)`); the secret itself, the
// DatabaseKey file, and the XCTest gate stay here. The core never reads either.

extension ClipboardCrypto {
    /// The default source: the device secret (DatabaseKey's file) via SHA-256.
    /// #617: under XCTest a random per-process key, so no test reads or creates the
    /// operator's device key (DatabaseKey writes it when missing).
    static let deviceKey: KeySource = {
        if NSClassFromString("XCTestCase") != nil { return ClipboardCrypto.testKey }
        return try ClipboardCrypto.fileKey(DatabaseKey.keyFileURL)
    }
    private static let testKey = SymmetricKey(size: .bits256)

    /// The key from the device secret file at `url`. #1285: a failed fetch throws; there is no
    /// fallback secret, so nothing is ever sealed under a key anyone could compute.
    static func fileKey(_ url: URL) throws -> SymmetricKey {
        key(secret: try DatabaseKey.fetchOrCreate(at: url))
    }
}
