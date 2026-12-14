import Foundation
import ProsperCore
@testable import ProsperWinKit
import XCTest

/// #2568 (W3): the DPAPI device key and the data folder, with real Win32 on the Windows runner, in temp folders only.
/// The #1285 rule is the point: a device.key that does not read back as a sealed 32-byte key throws and stays
/// byte-identical. Windows only: on the Mac (where `swift build --build-tests` must pass) one row skips.
#if os(Windows)
final class WindowsDeviceKeyTests: XCTestCase {
    private func keyFile(_ label: String = #function) throws -> URL {
        DataFolder(parent: try tempFolder(label)).deviceKeyFile
    }

    /// First use creates device.key (the folder too), 32 bytes; every later read gives the same bytes and leaves the
    /// file as it was (no second key is written).
    func testCreateThenRereadGivesTheSameKeyAndKeepsTheFile() throws {
        let url = try keyFile()
        XCTAssertTrue(try WindowsDeviceKey.fetch(at: url) == nil, "no file yet reads as nil")
        let first = try WindowsDeviceKey.fetchOrCreate(at: url)
        XCTAssertEqual(first.count, 32)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "the key was not persisted")
        let fileAfterCreate = try Data(contentsOf: url)
        XCTAssertNotEqual(Array(fileAfterCreate), first, "device.key holds the key in the clear")

        XCTAssertEqual(try WindowsDeviceKey.fetch(at: url), first)
        XCTAssertEqual(try WindowsDeviceKey.fetchOrCreate(at: url), first)
        XCTAssertEqual(try Data(contentsOf: url), fileAfterCreate, "a reread rewrote device.key")
    }

    /// Two files get two different keys (BCryptGenRandom, not a constant).
    func testTwoFilesGetDifferentKeys() throws {
        let a = try WindowsDeviceKey.fetchOrCreate(at: try keyFile("a"))
        let b = try WindowsDeviceKey.fetchOrCreate(at: try keyFile("b"))
        XCTAssertEqual(a.count, 32)
        XCTAssertNotEqual(a, b)
    }

    /// #1285: a corrupt device.key throws from fetch and from fetchOrCreate, and is never replaced or deleted.
    func testCorruptKeyFileThrowsAndIsLeftByteIdentical() throws {
        let url = try keyFile()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let corrupt = Data("not a DPAPI blob, a fake corrupt device key".utf8)
        try corrupt.write(to: url)

        XCTAssertThrowsError(try WindowsDeviceKey.fetch(at: url))
        XCTAssertThrowsError(try WindowsDeviceKey.fetchOrCreate(at: url))
        XCTAssertThrowsError(try WindowsDeviceKey.keySource(at: url)())
        XCTAssertEqual(try Data(contentsOf: url), corrupt, "the corrupt key file was changed")
    }

    /// An empty device.key is corrupt too.
    func testEmptyKeyFileThrowsAndIsLeftAlone() throws {
        let url = try keyFile()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        XCTAssertThrowsError(try WindowsDeviceKey.fetchOrCreate(at: url))
        XCTAssertEqual(try Data(contentsOf: url), Data(), "the empty key file was changed")
    }

    /// A file that DPAPI unprotects, but to 16 bytes, is not a device key: it throws and stays.
    func testSealedBlobOfTheWrongLengthThrowsAndIsLeftAlone() throws {
        let url = try keyFile()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let short = Data(try WindowsDeviceKey.protect([UInt8](repeating: 7, count: 16)))
        try short.write(to: url)
        XCTAssertThrowsError(try WindowsDeviceKey.fetchOrCreate(at: url)) { error in
            XCTAssertEqual(error as? WindowsDeviceKey.KeyError, .wrongLength(16))
        }
        XCTAssertEqual(try Data(contentsOf: url), short, "the short key file was changed")
    }

    /// The store of a key never moves over an existing device.key (no MOVEFILE_REPLACE_EXISTING), the guard for a
    /// second process that created the file first.
    func testPersistNeverReplacesAnExistingFile() throws {
        let url = try keyFile()
        let original = try WindowsDeviceKey.fetchOrCreate(at: url)
        let before = try Data(contentsOf: url)
        XCTAssertThrowsError(try WindowsDeviceKey.persist([UInt8](repeating: 1, count: 32), to: url))
        XCTAssertEqual(try Data(contentsOf: url), before, "persist replaced an existing device.key")
        XCTAssertEqual(try WindowsDeviceKey.fetch(at: url), original)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(".device.key.") }
        XCTAssertTrue(leftovers.isEmpty, "temp files left behind: \(leftovers)")
    }

    /// DPAPI round trip of arbitrary bytes, user scope.
    func testProtectUnprotectRoundTrips() throws {
        let plain: [UInt8] = Array(0..<32)
        let sealed = try WindowsDeviceKey.protect(plain)
        XCTAssertNotEqual(sealed, plain)
        XCTAssertEqual(try WindowsDeviceKey.unprotect(sealed), plain)
    }

    /// The secret is the Mac's form: 64 lowercase hex characters, two per byte (DatabaseKey's `%02x`).
    func testSecretIsTheLowercaseHexTheMacFeeds() {
        let key: [UInt8] = [0x00, 0x0F, 0xA0, 0xFF] + [UInt8](repeating: 0x5C, count: 28)
        let secret = WindowsDeviceKey.secret(key)
        XCTAssertEqual(secret.count, 64)
        XCTAssertTrue(secret.hasPrefix("000fa0ff5c5c"), secret)
        XCTAssertEqual(secret, key.map { String(format: "%02x", $0) }.joined())
    }
}

/// The store half of W3, main-actor isolated like ClipboardStore itself (ProsperCore's ClipboardStoreTests does the
/// same).
@MainActor
final class WindowsDeviceKeyStoreTests: XCTestCase {
    /// A ClipboardStore (ProsperCore) sealed under the device key: a text round-trips through a second store on the
    /// same folder, and the blob on disk is not the text.
    func testClipboardStoreSealedUnderTheDeviceKeyRoundTrips() throws {
        let folder = try DataFolder(parent: try tempFolder()).create()
        let source = WindowsDeviceKey.keySource(at: folder.deviceKeyFile)
        let text = "a fake clip https://example.com"

        let first = ClipboardStore(dir: folder.clipboardDir, keySource: source, maxItems: { 500 })
        first.addText(text)
        first.flush()
        XCTAssertEqual(first.items.count, 1)

        let second = ClipboardStore(dir: folder.clipboardDir, keySource: source, maxItems: { 500 })
        let item = try XCTUnwrap(second.items.first)
        XCTAssertEqual(second.items.count, 1)
        XCTAssertEqual(second.text(for: item), text)
        let blob = try XCTUnwrap(item.blobFile)
        XCTAssertNotEqual(try Data(contentsOf: folder.clipboardDir.appendingPathComponent(blob)), Data(text.utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.deviceKeyFile.path))
    }
}

/// The data folder's layout and first-use creation, under a temp parent.
final class DataFolderTests: XCTestCase {
    func testCreateUnderATempRootMakesTheSubfoldersAndNamesTheFiles() throws {
        let parent = try tempFolder()
        let folder = try DataFolder(parent: parent).create()
        var isDir: ObjCBool = false
        for dir in [folder.root, folder.clipboardDir, folder.logsDir] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue,
                          "\(dir.lastPathComponent) was not created")
        }
        XCTAssertEqual(folder.root.lastPathComponent, "Prosper")
        XCTAssertEqual(folder.root.deletingLastPathComponent().standardizedFileURL.path, parent.standardizedFileURL.path)
        XCTAssertEqual(folder.settingsFile.lastPathComponent, "settings.json")
        XCTAssertEqual(folder.snippetsFile.lastPathComponent, "snippets.json")
        XCTAssertEqual(folder.deviceKeyFile.lastPathComponent, "device.key")
        for file in [folder.settingsFile, folder.snippetsFile, folder.deviceKeyFile, folder.clipboardDir, folder.logsDir] {
            XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL.path, folder.root.standardizedFileURL.path)
        }
        // Second use: an existing folder is fine.
        XCTAssertNoThrow(try folder.create())
    }

    /// SHGetKnownFolderPath answers, and the standard folder sits in it. Read only: nothing is created there.
    func testStandardFolderIsProsperUnderLocalAppData() throws {
        let local = try DataFolder.localAppData()
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: local.path, isDirectory: &isDir) && isDir.boolValue, local.path)
        let standard = try DataFolder.standard()
        XCTAssertEqual(standard.root.lastPathComponent, "Prosper")
        XCTAssertEqual(standard.root.deletingLastPathComponent().standardizedFileURL.path, local.standardizedFileURL.path)
    }
}
#else
/// The Mac build of the Windows test target: the rows above call Win32, so here one row says why there are none.
final class WindowsDeviceKeyTests: XCTestCase {
    func testWindowsOnly() throws {
        throw XCTSkip("ProsperWinKit rows run on Windows (windows-core.yml, Test app/Windows)")
    }
}
#endif
