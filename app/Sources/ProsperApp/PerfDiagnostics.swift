import Foundation
import MetricKit

/// #2285: the MetricKit subscriber, installed by PerfRecorder while "Record performance diagnostics" is on. It only
/// hands each payload's JSON to the store, whose queue parses and writes it (never main).
final class PerfMetricSubscriber: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    let store: PerfStore
    init(store: PerfStore) { self.store = store }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads { store.ingestDiagnostics(p.jsonRepresentation()) }
    }
}

/// #2285: MetricKit diagnostic payload JSON (`MXDiagnosticPayload.jsonRepresentation()`) to PerfRecords. The payload
/// is untrusted: size-capped, decoded with JSONSerialization and type checks, numbers range-checked before any
/// conversion, binary names reduced to a fixed character set. A record keeps the hang duration (hangs), the kind
/// (other diagnostics) and the top frames of the call stack as "binaryName+0xoffset": no metadata, versions, UUIDs,
/// addresses, exception messages or paths.
enum PerfDiagnostics {
    static let maxPayloadBytes = 8 << 20
    static let maxPerKind = 64
    static let maxFrames = 16
    static let maxNameBytes = 64
    static let maxHangMs: Double = 86_400_000
    /// Payload array key to record kind.
    static let sections: [(key: String, kind: String)] = [
        ("hangDiagnostics", "hang"), ("crashDiagnostics", "crash"), ("cpuExceptionDiagnostics", "cpu"),
        ("diskWriteExceptionDiagnostics", "disk"), ("appLaunchDiagnostics", "launch"),
    ]
    static let diagKinds: Set<String> = ["crash", "cpu", "disk", "launch"]

    static func records(_ json: Data, now: Date) -> [PerfRecord] {
        guard json.count <= maxPayloadBytes,
              let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return [] }
        let t = time(root["timeStampEnd"], now: now.timeIntervalSince1970)
        var out: [PerfRecord] = []
        for (key, kind) in sections {
            guard let list = root[key] as? [Any] else { continue }
            for case let d as [String: Any] in list.prefix(maxPerKind) {
                let frames = topFrames(d["callStackTree"])
                if kind == "hang" {
                    guard let ms = durationMs((d["diagnosticMetaData"] as? [String: Any])?["hangDuration"]) else { continue }
                    out.append(PerfRecord(t: t, type: "hang", ms: ms, frames: frames))
                } else {
                    out.append(PerfRecord(t: t, type: "diag", ms: 0, kind: kind, frames: frames))
                }
            }
        }
        return out
    }

    /// The payload's end time ("yyyy-MM-dd HH:mm:ss Z"); `now` when missing, unparsable or in the future, so no day
    /// file is ever dated ahead of today (prune deletes oldest first and would never reach it).
    static func time(_ v: Any?, now: Double) -> Double {
        guard let s = v as? String, s.utf8.count <= 40 else { return now }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        guard let t = f.date(from: s)?.timeIntervalSince1970, t.isFinite, t >= 0, t <= now else { return now }
        return t
    }

    /// A locale-formatted number: space groups (each group after the first exactly 3 digits, first 1-3), "," or "." as
    /// the decimal separator (the last one when both appear), a lone "," a thousands separator only when every "," is
    /// followed by exactly 3 digits and the integer part is 1-3 digits ("1,500" = 1500, "1,5" = 1.5). A lone "." with a
    /// 1-3 digit integer part and exactly 3 digits after it ("1.500") is a thousands separator when the locale groups
    /// by "." (de_DE: 1500) and a decimal otherwise (en_US: 1.5). Else nil.
    private static func number(_ tokens: ArraySlice<Substring>, locale: Locale) -> Double? {
        if tokens.count > 1 {
            guard let f = tokens.first, (1...3).contains(f.utf8.count), tokens.dropFirst().allSatisfy({ $0.utf8.count >= 3 }),
                  tokens.dropFirst().dropLast().allSatisfy({ $0.utf8.count == 3 }),
                  tokens.last!.prefix(while: { $0.isNumber }).utf8.count == 3 else { return nil }
            // the last group may carry a decimal part ("1 500,5"), checked by the parse below
        }
        let n = tokens.joined()
        guard !n.isEmpty, n.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "," || $0 == ".") }) else { return nil }
        let commas = n.filter { $0 == "," }.count, dots = n.filter { $0 == "." }.count
        if commas > 0 && dots > 0 {
            guard let dec = n.last(where: { $0 == "," || $0 == "." }) else { return nil }
            let group: Character = dec == "," ? "." : ","
            guard n.filter({ $0 == dec }).count == 1, n.lastIndex(of: group)! < n.firstIndex(of: dec)! else { return nil }
            let g = n.prefix(while: { $0 != dec }).split(separator: group, omittingEmptySubsequences: false)
            guard g[0].count <= 3, g.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
            return Double(n.filter { $0 != group }.map { $0 == dec ? "." : $0 }.map(String.init).joined())
        }
        if commas == 0 {
            if dots == 1, locale.groupingSeparator == ".", let i = n.firstIndex(of: "."), (1...3).contains(n.distance(from: n.startIndex, to: i)),
               n.distance(from: i, to: n.endIndex) == 4 { return Double(n.filter { $0 != "." }) }
            return dots <= 1 ? Double(n) : nil
        }
        let groups = n.split(separator: ",", omittingEmptySubsequences: false)
        if groups[0].utf8.count <= 3, groups.dropFirst().allSatisfy({ $0.utf8.count == 3 }) { return Double(groups.joined()) }
        return commas == 1 ? Double(n.replacingOccurrences(of: ",", with: ".")) : nil
    }

    /// "20 sec", "1,500 ms", "1.5 min" (MetricKit writes a formatted measurement) to ms; nil when unreadable or outside
    /// 0 ... maxHangMs.
    static func durationMs(_ v: Any?, locale: Locale = .current) -> Double? {
        guard let s = v as? String, s.utf8.count <= 32 else { return nil }
        // Space, U+202F (narrow no-break) and U+00A0 separate the number from the unit and also group thousands.
        let parts = s.split(whereSeparator: { $0 == " " || $0 == "\u{202F}" || $0 == "\u{00A0}" })
        guard parts.count >= 2, let x = number(parts.dropLast(), locale: locale), x.isFinite else { return nil }
        let scale: Double
        switch parts[parts.count - 1].lowercased() {
        case "ms": scale = 1
        case "s", "sec", "secs", "second", "seconds": scale = 1000
        case "min", "mins", "minute", "minutes": scale = 60_000
        default: return nil
        }
        let ms = x * scale
        guard ms.isFinite, ms >= 0, ms <= maxHangMs else { return nil }
        return (ms * 100).rounded() / 100
    }

    /// The innermost frames of the thread-attributed call stack (else the first), walking each frame's first sub-frame
    /// (its caller), at most `maxFrames`, iteratively so a deep tree costs no recursion.
    static func topFrames(_ tree: Any?) -> [String] {
        guard let stacks = (tree as? [String: Any])?["callStacks"] as? [Any] else { return [] }
        let dicts = stacks.prefix(4096).compactMap { $0 as? [String: Any] }
        guard let stack = dicts.first(where: { $0["threadAttributed"] as? Bool == true }) ?? dicts.first else { return [] }
        var frame = (stack["callStackRootFrames"] as? [Any])?.first as? [String: Any]
        var out: [String] = []
        while let f = frame, out.count < maxFrames {
            out.append(name(f))
            frame = (f["subFrames"] as? [Any])?.first as? [String: Any]
        }
        return out
    }

    /// "binaryName+0xoffset": the name cut to `maxNameBytes` with every byte outside [A-Za-z0-9._+?-] made "_", "?"
    /// when absent; the offset only when it is a whole number in UInt64 range.
    static func name(_ f: [String: Any]) -> String {
        let raw = (f["binaryName"] as? String).map { String($0.utf8.prefix(maxNameBytes).map { allowed($0) ? Character(UnicodeScalar($0)) : "_" }) }
        let base = (raw?.isEmpty ?? true) ? "?" : raw!
        guard let n = f["offsetIntoBinaryTextSegment"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return base }
        let d = n.doubleValue
        guard d.isFinite, d >= 0, d < 0x1p64, d == d.rounded() else { return base }
        return base + "+0x" + String(n.uint64Value, radix: 16)
    }

    private static func allowed(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x2E || b == 0x5F
            || b == 0x2B || b == 0x2D || b == 0x3F
    }

    /// A stored frame, checked again on read: the write-side character set plus the "+0x" hex suffix, bounded length.
    static func isFrame(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= maxNameBytes + 19 && s.utf8.allSatisfy(allowed)
    }

    /// QA v1082 on #2286: an op name as perf.report echoes it, letters and dots only (the signpost names are
    /// lowerCamel, e.g. "agents.paneOpen"), at most 64 bytes.
    static func isOpName(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 64 && s.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x41 && $0 <= 0x5A) || $0 == 0x2E }
    }
}
