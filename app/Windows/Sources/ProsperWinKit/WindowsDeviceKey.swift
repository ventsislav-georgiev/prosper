// The Windows device key (#2568, docs/windows-app-design.md section 4 "Device key"): 32 random bytes from
// BCryptGenRandom, sealed with DPAPI (CryptProtectData, user scope, CRYPTPROTECT_UI_FORBIDDEN) into the data folder's
// device.key; read back with CryptUnprotectData. It is the Windows twin of the Mac's DatabaseKey file
// (app/Sources/ProsperApp/DatabaseKey.swift) and feeds the clipboard store the same way: the secret given to
// `ClipboardCrypto.key(secret:)` is the 32 bytes as 64 lowercase hex characters, the String the Mac's
// `DatabaseKey.fetchOrCreate` returns. DPAPI binds the file to this Windows user, stronger than the Mac file's mask.
//
// #1285, as on the Mac: a device.key that exists but cannot be read, does not unprotect, or does not unprotect to
// exactly 32 bytes THROWS, and is never overwritten or deleted. The store then shows its key notice and keeps clips in
// memory instead of sealing new history under a new key that orphans the old one. A new key is written to a temp file
// and moved into place with MoveFileExW WITHOUT MOVEFILE_REPLACE_EXISTING, so the move fails when any device.key
// appeared meanwhile (the link(2) of the Mac); the key in that file is then used.
import Foundation
import ProsperCore

#if os(Windows)
import WinSDK
#endif

public enum WindowsDeviceKey {
    public static let byteCount = 32

    public enum KeyError: Error, Equatable {
        /// BCryptGenRandom returned this NTSTATUS.
        case randomFailed(Int32)
        /// CryptProtectData failed with this GetLastError.
        case protectFailed(UInt32)
        /// The file exists but could not be read.
        case unreadable
        /// The file exists but CryptUnprotectData failed with this GetLastError (another user's file, a corrupt
        /// file, a file from another machine).
        case unprotectFailed(UInt32)
        /// The file unprotected to this many bytes, not 32.
        case wrongLength(Int)
        /// Writing the temp file or moving it into place failed, and no readable key file is there.
        case persistFailed(UInt32)
        /// DPAPI is Windows only.
        case unsupportedPlatform
    }

    /// The clipboard secret for `key`: lowercase hex, two characters per byte, the form the Mac's DatabaseKey returns
    /// and feeds to `ClipboardCrypto.key(secret:)` (ClipboardServices.swift `fileKey`).
    public static func secret(_ key: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(key.count * 2)
        for byte in key {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// The store's key source over the device key file at `url`: every call reads (or, the first time, creates) the
    /// key, like the Mac's `ClipboardCrypto.fileKey`. A failed fetch throws: there is no fallback secret (#1285).
    public static func keySource(at url: URL) -> ClipboardCrypto.KeySource {
        { ClipboardCrypto.key(secret: secret(try fetchOrCreate(at: url))) }
    }

    /// Returns the key in `url`, or creates, seals and stores one when no file exists. #1285: an existing file that
    /// does not read back as a 32-byte key throws and is left untouched.
    public static func fetchOrCreate(at url: URL) throws -> [UInt8] {
        if let existing = try fetch(at: url) { return existing }
        let key = try randomKey()
        do {
            try persist(key, to: url)
        } catch {
            // Another process created the file first: use its key (a file that does not read throws here).
            if let theirs = try fetch(at: url) { return theirs }
            throw error
        }
        return key
    }

    /// The stored key, or nil only when no file exists at `url`. Anything else that is not a sealed 32-byte key
    /// throws, so fetchOrCreate never replaces it.
    public static func fetch(at url: URL) throws -> [UInt8]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let sealed: Data
        do { sealed = try Data(contentsOf: url) } catch { throw KeyError.unreadable }
        let key = try unprotect(Array(sealed))
        guard key.count == byteCount else { throw KeyError.wrongLength(key.count) }
        return key
    }

    // MARK: - Win32

    /// Writes the sealed `key` to a temp file beside `url`, then moves it to `url` only when no file is there.
    /// Internal so the tests can show an existing file is never replaced.
    static func persist(_ key: [UInt8], to url: URL) throws {
        let sealed = try protect(key)
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw KeyError.persistFailed(0)
        }
        let temp = dir.appendingPathComponent(".device.key.\(UUID().uuidString)", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            try Data(sealed).write(to: temp)  // a fresh UUID name: nothing to overwrite
        } catch {
            throw KeyError.persistFailed(0)
        }
        try moveIntoPlace(temp, url)
    }

    #if os(Windows)
    static func randomKey() throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = bytes.withUnsafeMutableBufferPointer { buffer in
            BCryptGenRandom(nil, buffer.baseAddress, ULONG(buffer.count), Win32.bcryptUseSystemPreferredRNG)
        }
        guard status >= 0 else { throw KeyError.randomFailed(status) }
        return bytes
    }

    /// CryptProtectData, user scope (no CRYPTPROTECT_LOCAL_MACHINE), no prompt. The output blob is LocalFree'd.
    static func protect(_ plain: [UInt8]) throws -> [UInt8] {
        var input = plain
        var output = DATA_BLOB()
        let ok = input.withUnsafeMutableBufferPointer { buffer -> Bool in
            var blob = DATA_BLOB(cbData: DWORD(buffer.count), pbData: buffer.baseAddress)
            return CryptProtectData(&blob, nil, nil, nil, nil, Win32.cryptProtectUIForbidden, &output)
        }
        guard ok else { throw KeyError.protectFailed(GetLastError()) }
        defer { _ = LocalFree(output.pbData) }
        guard let bytes = output.pbData else { return [] }
        return Array(UnsafeBufferPointer(start: bytes, count: Int(output.cbData)))
    }

    /// CryptUnprotectData, no prompt. The plaintext blob is zeroed, then LocalFree'd.
    static func unprotect(_ sealed: [UInt8]) throws -> [UInt8] {
        guard !sealed.isEmpty else { throw KeyError.unprotectFailed(0) }
        var input = sealed
        var output = DATA_BLOB()
        let ok = input.withUnsafeMutableBufferPointer { buffer -> Bool in
            var blob = DATA_BLOB(cbData: DWORD(buffer.count), pbData: buffer.baseAddress)
            return CryptUnprotectData(&blob, nil, nil, nil, nil, Win32.cryptProtectUIForbidden, &output)
        }
        guard ok else { throw KeyError.unprotectFailed(GetLastError()) }
        defer { _ = LocalFree(output.pbData) }
        guard let bytes = output.pbData else { return [] }
        let count = Int(output.cbData)
        let plain = Array(UnsafeBufferPointer(start: bytes, count: count))
        bytes.update(repeating: 0, count: count)
        return plain
    }

    /// MoveFileExW(temp, url, MOVEFILE_WRITE_THROUGH): never MOVEFILE_REPLACE_EXISTING, so an existing device.key
    /// makes the move fail and stays as it was.
    static func moveIntoPlace(_ temp: URL, _ url: URL) throws {
        let moved = nativePath(temp).withCString(encodedAs: UTF16.self) { from in
            nativePath(url).withCString(encodedAs: UTF16.self) { to in
                MoveFileExW(from, to, Win32.moveFileWriteThrough)
            }
        }
        guard moved else { throw KeyError.persistFailed(GetLastError()) }
    }

    /// The path Foundation itself hands the file system (drive letter, no leading slash); `path` if it has none.
    private static func nativePath(_ url: URL) -> String {
        url.withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } } ?? url.path
    }
    #else
    // DPAPI is Windows only. The Mac build keeps the type (so ProsperWinKit and its tests compile) and fails closed.
    static func randomKey() throws -> [UInt8] { throw KeyError.unsupportedPlatform }
    static func protect(_ plain: [UInt8]) throws -> [UInt8] { throw KeyError.unsupportedPlatform }
    static func unprotect(_ sealed: [UInt8]) throws -> [UInt8] { throw KeyError.unsupportedPlatform }
    static func moveIntoPlace(_ temp: URL, _ url: URL) throws { throw KeyError.unsupportedPlatform }
    #endif
}
