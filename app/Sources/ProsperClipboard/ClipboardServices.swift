import AppKit
import ProsperEngineKernel
import CryptoKit
import Foundation
@_spi(ProsperApp) import ProsperCore

// The Mac side of ProsperCore's clipboard seams (#2560): the device key the store seals under. The core keeps the
// sealing (AES-GCM) and the derivation from a secret (`ClipboardCrypto.key(secret:)`); the secret itself, the
// DatabaseKey file, and the XCTest gate stay here. The core never reads either.
// #2562: and the Mac's half of ClipboardStore (below).
// #2701: moved to ProsperClipboard. DatabaseKey stays in the app (the typing history, the agent sessions and licensing
// read it too), so the file's key reaches this target through `deviceFileKey`, which the app sets at launch.

extension ClipboardCrypto {
    /// The default source: the device secret (DatabaseKey's file) via SHA-256.
    /// #617: under XCTest a random per-process key, so no test reads or creates the
    /// operator's device key (DatabaseKey writes it when missing).
    package static let deviceKey: KeySource = {
        if NSClassFromString("XCTestCase") != nil { return ClipboardCrypto.testKey }
        return try ClipboardCrypto.deviceFileKey()
    }
    private static let testKey = SymmetricKey(size: .bits256)

    /// #2701: the key from the device secret file (the app's `ClipboardCrypto.fileKey(DatabaseKey.keyFileURL)`, set by
    /// `ClipboardSeams.install()` at launch). Inert until then: it throws, so nothing is sealed under a key anyone could
    /// compute and the store asks again on its next write (#1285).
    package nonisolated(unsafe) static var deviceFileKey: KeySource = { throw DeviceSecretUnavailable() }

    /// #2701: what the inert `deviceFileKey` throws.
    package struct DeviceSecretUnavailable: Error, Equatable {
        package init() {}
    }
}

// #2701: the retention cap's read, moved with the store's defaults (from ProsperApp/EngineSettings.swift) so this target
// reads it straight from AppDefaults.store, the store `Preferences.defaults` is.
extension EngineSettings {
    /// Max retained unpinned clipboard entries; unset reads 500, a stored value is clamped to the history range.
    package var clipboardHistoryMaxItems: Int {
        let range = SettingsKeys.Defaults.clipboardHistoryMaxRange
        if store.object(forKey: Key.clipboardHistoryMaxItems) == nil { return SettingsKeys.Defaults.clipboardHistoryMaxItems }
        let v = store.integer(forKey: Key.clipboardHistoryMaxItems)
        return min(max(v, range.lowerBound), range.upperBound)
    }
}

// MARK: - The Mac store (#2562)

// ClipboardStore itself is ProsperCore's. The Mac's half: the live instance, its folder, the defaults every store the
// app builds gets (the device key, the Settings cap, the "clip.persist" op, the quit flush), the NSImage add and the
// copy back onto the pasteboard.
@MainActor
extension ClipboardStore {
    /// #2363: the live store writes its index once per burst of copies, off main.
    package static let shared = ClipboardStore(persistDelay: ClipboardStore.burstDelay)

    /// #617: under XCTest a fixed throwaway dir, never the operator's store: ClipboardCrypto's
    /// test key is random per process, so a stray write to `shared` would re-seal the real index.
    package static var defaultDir: URL {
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
    /// #2701: read here as `EngineSettings(store: AppDefaults.store)`, the same store and clamp that getter reads.
    package convenience init(dir base: URL = ClipboardStore.defaultDir, onBlobRead: (@Sendable (String) -> Void)? = nil,
                     onSeal: (@Sendable (UUID) -> Void)? = nil, keySource: @escaping ClipboardCrypto.KeySource = ClipboardCrypto.deviceKey,
                     persistDelay: TimeInterval = 0, terminateCenter: NotificationCenter = .default) {
        self.init(dir: base, onBlobRead: onBlobRead, onSeal: onSeal, keySource: keySource,
                  maxItems: { EngineSettings(store: AppDefaults.store).clipboardHistoryMaxItems }, persistDelay: persistDelay,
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
    package func addImage(_ image: NSImage, pngData: Data, encrypt: Bool = true) {
        let size = image.size
        addImage(pngData: pngData, width: Int(size.width), height: Int(size.height), encrypt: encrypt)
    }

    /// Writes the entry back onto the general pasteboard.
    package func copyToPasteboard(_ item: ClipboardItem) {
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
