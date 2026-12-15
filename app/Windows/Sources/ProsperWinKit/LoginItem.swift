// Start at login (#2579, W10; docs/windows-app-design.md section 4 "Start at login", section 6 row W10): the value
// `Prosper` under HKCU\Software\Microsoft\Windows\CurrentVersion\Run, data `"<install dir>\Prosper.exe" --background`,
// toggled from the tray's "Start at login" item (checked while the value is there).
//
// The registry sits behind `RunKey` (Win32RunKey below), so the toggle is plain Swift: the rows run it on the Mac and
// on the runner over a fake, and the one Windows row that writes the real Run key does so under a test value name
// ("ProsperTest-<uuid>") and deletes it, never under "Prosper".
import Foundation

#if os(Windows)
import WinSDK
#endif

/// What reading the Run value gave.
public enum RunKeyRead: Equatable, Sendable {
    case value(String)
    case missing
    /// RegGetValueW's error (not ERROR_FILE_NOT_FOUND).
    case failed(UInt32)
}

/// The seam around the Run key. Write and delete return nil on success, else the Win32 error; deleting a value that
/// is not there is a success.
public protocol RunKey: AnyObject {
    func read(name: String) -> RunKeyRead
    func write(name: String, value: String) -> UInt32?
    func delete(name: String) -> UInt32?
}

/// Start at login over a `RunKey`.
public final class LoginItem {
    /// The production value name.
    public static let valueName = "Prosper"
    /// The argument the Run value starts Prosper with (main.swift runs the shell for it, as for no argument).
    public static let backgroundArgument = "--background"

    public enum State: Equatable, Sendable {
        case off
        /// The value starts this exe.
        case on
        /// The value is there but starts something else (another install folder): Windows still starts a Prosper at
        /// login, so the tray shows it checked; turning it off deletes it, turning it on again writes this exe.
        case otherCommand(String)
        /// The key could not be read (the error); the tray shows it unchecked and a click tries to turn it on.
        case unknown(UInt32)
    }

    private let key: any RunKey
    private let name: String
    /// `"<exe>" --background`.
    public let command: String
    /// Where failures are told (main.swift: stderr).
    public var report: (String) -> Void = { _ in }

    public init(key: any RunKey, name: String = LoginItem.valueName, exePath: String) {
        self.key = key
        self.name = name
        command = LoginItem.command(exePath: exePath)
    }

    /// The Run value's data for `exePath`: the path quoted (install folders have spaces), then `--background`.
    public static func command(exePath: String) -> String {
        "\"\(exePath)\" \(backgroundArgument)"
    }

    public var state: State {
        switch key.read(name: name) {
        case .missing: return .off
        case .failed(let error): return .unknown(error)
        case .value(let value): return value == command ? .on : .otherCommand(value)
        }
    }

    /// The tray item's check mark: Windows starts a Prosper at login.
    public var isEnabled: Bool {
        switch state {
        case .on, .otherCommand: return true
        case .off, .unknown: return false
        }
    }

    /// Writes (`enabled`) or deletes the value. True when the key now matches; a refused call is reported.
    @discardableResult
    public func setEnabled(_ enabled: Bool) -> Bool {
        if enabled {
            if let error = key.write(name: name, value: command) {
                report("start at login: writing the Run value failed, error \(error)")
                return false
            }
            return true
        }
        if let error = key.delete(name: name) {
            report("start at login: deleting the Run value failed, error \(error)")
            return false
        }
        return true
    }

    /// The tray's click: turns it off when it is on (either kind), else on. True when the key changed as asked.
    @discardableResult
    public func toggle() -> Bool {
        setEnabled(!isEnabled)
    }
}

#if os(Windows)
/// The real HKCU Run key, through the value-level calls (RegGetValueW, RegSetKeyValueW, RegDeleteKeyValueW), so no
/// key handle is held.
public final class Win32RunKey: RunKey {
    public static let subKey = #"Software\Microsoft\Windows\CurrentVersion\Run"#
    /// HKEY_CURRENT_USER, `((HKEY)(ULONG_PTR)((LONG)0x80000001))`: a cast macro the importer does not bring in; the
    /// LONG cast sign-extends it on 64-bit.
    static var currentUser: HKEY? { HKEY(bitPattern: UInt(bitPattern: Int(Int32(bitPattern: 0x8000_0001)))) }

    public init() {}

    public func read(name: String) -> RunKeyRead {
        Self.subKey.withCString(encodedAs: UTF16.self) { subKey in
            name.withCString(encodedAs: UTF16.self) { value -> RunKeyRead in
                var size: DWORD = 0
                let flags = DWORD(RRF_RT_REG_SZ)
                var status = RegGetValueW(Self.currentUser, subKey, value, flags, nil, nil, &size)
                if status == LSTATUS(ERROR_FILE_NOT_FOUND) { return .missing }
                guard status == LSTATUS(ERROR_SUCCESS) else { return .failed(UInt32(bitPattern: status)) }
                // size is in bytes and counts the terminating NUL. A value that grew between the two calls fails the
                // second with ERROR_MORE_DATA and reads as `.failed` (the tray shows it unchecked; the next menu
                // reads again).
                var units = [UInt16](repeating: 0, count: Int(size) / 2 + 1)
                var bytes = DWORD(units.count * 2)
                status = units.withUnsafeMutableBytes {
                    RegGetValueW(Self.currentUser, subKey, value, flags, nil, $0.baseAddress, &bytes)
                }
                if status == LSTATUS(ERROR_FILE_NOT_FOUND) { return .missing }
                guard status == LSTATUS(ERROR_SUCCESS) else { return .failed(UInt32(bitPattern: status)) }
                let count = min(Int(bytes) / 2, units.count)
                let text = units.prefix(count).prefix { $0 != 0 }
                return .value(String(decoding: text, as: UTF16.self))
            }
        }
    }

    public func write(name: String, value: String) -> UInt32? {
        var units = Array(value.utf16)
        units.append(0)
        let status = Self.subKey.withCString(encodedAs: UTF16.self) { subKey in
            name.withCString(encodedAs: UTF16.self) { valueName in
                units.withUnsafeBytes {
                    RegSetKeyValueW(Self.currentUser, subKey, valueName, DWORD(REG_SZ), $0.baseAddress,
                                    DWORD($0.count))
                }
            }
        }
        return status == LSTATUS(ERROR_SUCCESS) ? nil : UInt32(bitPattern: status)
    }

    public func delete(name: String) -> UInt32? {
        let status = Self.subKey.withCString(encodedAs: UTF16.self) { subKey in
            name.withCString(encodedAs: UTF16.self) { RegDeleteKeyValueW(Self.currentUser, subKey, $0) }
        }
        if status == LSTATUS(ERROR_SUCCESS) || status == LSTATUS(ERROR_FILE_NOT_FOUND) { return nil }
        return UInt32(bitPattern: status)
    }

    /// This process's exe (GetModuleFileNameW), the path the Run value starts. Nil when it cannot be read.
    public static func exePath() -> String? {
        var capacity = 260
        while capacity <= 32_768 {
            var buffer = [UInt16](repeating: 0, count: capacity)
            let length = Int(GetModuleFileNameW(nil, &buffer, DWORD(capacity)))
            if length == 0 { return nil }
            if length < capacity { return String(decoding: buffer.prefix(length), as: UTF16.self) }
            capacity *= 2  // truncated: the call filled the buffer
        }
        return nil
    }
}
#endif
