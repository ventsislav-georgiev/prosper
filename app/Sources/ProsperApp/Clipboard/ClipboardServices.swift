import AppKit
import ProsperEngineKernel
import CryptoKit
import Foundation
import ProsperCore

// The Mac side of ProsperCore's clipboard seams (#2560): the device key the store seals under. The core keeps the
// sealing (AES-GCM) and the derivation from a secret (`ClipboardCrypto.key(secret:)`); the secret itself, the
// DatabaseKey file, and the XCTest gate stay here. The core never reads either.
// #2562: and the Mac's half of ClipboardStore (below).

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

// MARK: - The Mac store (#2562)

// ClipboardStore itself is ProsperCore's. The Mac's half: the live instance, its folder, the defaults every store the
// app builds gets (the device key, the Settings cap, the "clip.persist" op, the quit flush), the NSImage add and the
// copy back onto the pasteboard.
@MainActor
extension ClipboardStore {
    /// #2363: the live store writes its index once per burst of copies, off main.
    static let shared = ClipboardStore(persistDelay: ClipboardStore.burstDelay)

    /// #617: under XCTest a fixed throwaway dir, never the operator's store: ClipboardCrypto's
    /// test key is random per process, so a stray write to `shared` would re-seal the real index.
    static var defaultDir: URL {
        if NSClassFromString("XCTestCase") != nil {
            return URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "prosper-xctest-clipboard", directoryHint: .isDirectory)
        }
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appending(path: "Prosper", directoryHint: .isDirectory)
            .appending(path: "clipboard", directoryHint: .isDirectory)
    }

    /// `dir` is a seam: tests pass a tempDir(), never the real store. #2363: `terminateCenter` is where
    /// a debounced store hears the app quit (tests pass a private center and post on it).
    /// #2562: the retention cap is `Preferences.clipboardHistoryMaxItems`, read on every use, as before the move.
    convenience init(dir base: URL = ClipboardStore.defaultDir, onBlobRead: (@Sendable (String) -> Void)? = nil,
                     onSeal: (@Sendable (UUID) -> Void)? = nil, keySource: @escaping ClipboardCrypto.KeySource = ClipboardCrypto.deviceKey,
                     persistDelay: TimeInterval = 0, terminateCenter: NotificationCenter = .default) {
        self.init(dir: base, onBlobRead: onBlobRead, onSeal: onSeal, keySource: keySource,
                  maxItems: { Preferences.clipboardHistoryMaxItems }, persistDelay: persistDelay,
                  measurePersist: {
                      // #2359 op, kept around this same function: since #2363 it times only the main thread's share.
                      let perfOp = Perf.begin("clip.persist")
                      return { Perf.end("clip.persist", perfOp) }
                  })
        // #2363: a quit with an index write still pending writes it before the app exits. The app's
        // willTerminate observers all run before AppDelegate's atexit { _exit(0) } (AppDelegate.swift).
        // The token is never removed: the observer holds the store weakly.
        if persistDelay > 0 {
            _ = terminateCenter.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flush() }
            }
        }
    }

    /// Adds an image entry, persisting PNG bytes to a blob file; the row shows the image's point size.
    func addImage(_ image: NSImage, pngData: Data, encrypt: Bool = true) {
        let size = image.size
        addImage(pngData: pngData, width: Int(size.width), height: Int(size.height), encrypt: encrypt)
    }

    /// Writes the entry back onto the general pasteboard.
    func copyToPasteboard(_ item: ClipboardItem) {
        let pb = Pasteboard.general
        pb.clearContents()
        switch item.kind {
        case .text, .link, .email, .color:
            if let blob = item.blobFile,
               let data = readBlob(blob),
               let text = String(data: data, encoding: .utf8) {
                pb.setString(text, forType: .string)
            }
        case .image:
            if let blob = item.blobFile,
               let data = readBlob(blob),
               let image = NSImage(data: data) {
                pb.writeObjects([image])
            }
        case .file:
            if let path = item.sourcePath {
                pb.writeObjects([URL(fileURLWithPath: path) as NSURL])
            }
        }
    }
}
