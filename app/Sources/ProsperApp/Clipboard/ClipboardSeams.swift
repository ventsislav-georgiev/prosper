import CryptoKit
import Foundation
import ProsperClipboard
import ProsperCore

// #2701 (docs/prosper-as-library.md section 3 step 12, part 12b): the app halves of ProsperClipboard's seams. The
// monitor, the Mac store and the board moved to ProsperClipboard; DatabaseKey stays here (the typing history, the agent
// sessions and licensing read it too), so the device file's key reaches the target through the seam set below.

/// #2701: the app's name for the moved board. ApplicationServices (through AppKit) declares a `Pasteboard` too; while the
/// enum was ProsperApp's own it shadowed that one, and imported from ProsperClipboard a type lookup of `Pasteboard.SavedClip`
/// is ambiguous. A module-local name wins inside ProsperApp, as before the move.
typealias Pasteboard = ProsperClipboard.Pasteboard

extension ClipboardCrypto {
    /// The key from the device secret file at `url`. #1285: a failed fetch throws; there is no
    /// fallback secret, so nothing is ever sealed under a key anyone could compute.
    /// #2701: stays in the app with DatabaseKey; `ClipboardSeams.install()` hands it to ProsperClipboard.
    static func fileKey(_ url: URL) throws -> SymmetricKey {
        key(secret: try DatabaseKey.fetchOrCreate(at: url))
    }
}

/// #2701: `install()` runs at launch (AppDelegate, next to LauncherSeams.install()); `Saved` puts back what a row replaced.
@MainActor
enum ClipboardSeams {
    /// The device secret file's key, as ProsperClipboard's `ClipboardCrypto.deviceKey` reads it outside XCTest.
    static func install() {
        ClipboardCrypto.deviceFileKey = { try ClipboardCrypto.fileKey(DatabaseKey.keyFileURL) }
    }

    /// The seam as it was, for a row's tearDown.
    @MainActor struct Saved {
        let deviceFileKey = ClipboardCrypto.deviceFileKey

        func restore() {
            ClipboardCrypto.deviceFileKey = deviceFileKey
        }
    }
}
