// The launcher's currency rate cache in the data folder (#2579, QA q1583 n1): `<data folder>\currency-rates.json`.
//
// The core's CurrencyService keeps its day's rates in a `CurrencyRateStore` (ProsperCore). `UserDefaults.standard` on
// Windows is corelibs' plist outside the data folder (`%LOCALAPPDATA%\<name>.plist`, W1): not isolated by
// PROSPER_DATA_ROOT and left behind by the uninstaller. `CurrencyRateFile` is a plain class over one JSON file, not a
// UserDefaults subclass: no corelibs UserDefaults or CFPreferences code runs for it (an earlier UserDefaults subclass
// here was in the classes whose Windows test step hung, #2579 r1). Only the value types the service stores are kept:
// a String (the day), a Date (the fetch time) and a [String: Double] (the rates); any other value is reported and not
// saved.
//
// CurrencyService is an actor and the store is not Sendable, so every call comes from that one actor: no lock. A set
// writes the file at once (three small writes a day); nothing needs a flush at WM_ENDSESSION (QA q1578).
import Foundation
import ProsperCore

extension DataFolder {
    /// The launcher's currency rate cache.
    public var currencyCacheFile: URL { root.appendingPathComponent("currency-rates.json", isDirectory: false) }
}

/// CurrencyService's rate store over one JSON file (see the header).
public final class CurrencyRateFile: CurrencyRateStore {
    /// A stored value, typed, so a read gives back exactly the Swift type that was set on both platforms.
    enum Stored: Codable, Equatable {
        case string(String)
        case date(Double)
        case rates([String: Double])

        init?(_ value: Any) {
            if let string = value as? String {
                self = .string(string)
            } else if let date = value as? Date {
                self = .date(date.timeIntervalSince1970)
            } else if let rates = value as? [String: Double] {
                self = .rates(rates)
            } else {
                return nil
            }
        }

        var value: Any {
            switch self {
            case .string(let string): return string
            case .date(let seconds): return Date(timeIntervalSince1970: seconds)
            case .rates(let rates): return rates
            }
        }
    }

    public let file: URL
    private var values: [String: Stored] = [:]
    private let report: (String) -> Void

    /// Reads `file` when it is there. A file that does not decode starts empty (reported) and is replaced by the
    /// next `set`.
    public init(file: URL, report: @escaping (String) -> Void = { _ in }) {
        self.file = file
        self.report = report
        guard let data = try? Data(contentsOf: file) else { return }
        if let values = try? JSONDecoder().decode([String: Stored].self, from: data) {
            self.values = values
        } else {
            report("currency cache: \(file.lastPathComponent) does not decode; starting empty")
        }
    }

    /// The value stored under `key`, as the Swift type it was set as.
    public func object(forKey defaultName: String) -> Any? {
        values[defaultName]?.value
    }

    public func string(forKey defaultName: String) -> String? {
        object(forKey: defaultName) as? String
    }

    public func dictionary(forKey defaultName: String) -> [String: Any]? {
        object(forKey: defaultName) as? [String: Any]
    }

    /// Stores `value` (nil removes the key) and writes the file. A type the file does not keep is reported, not saved.
    public func set(_ value: Any?, forKey defaultName: String) {
        if let value {
            guard let stored = Stored(value) else {
                report("currency cache: \(defaultName) has a type the file does not keep; not saved")
                return
            }
            values[defaultName] = stored
        } else {
            values[defaultName] = nil
        }
        do {
            let data = try JSONEncoder().encode(values)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            report("currency cache: writing \(file.lastPathComponent) failed: \(error)")
        }
    }
}
