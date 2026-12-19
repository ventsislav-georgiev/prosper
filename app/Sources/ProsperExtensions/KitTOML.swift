import Foundation

// #2687 (docs/prosper-as-library.md section 3 step 14, phase 1): the `[contributes.kit]` table type, moved from
// Kit/KitManifest.swift with the manifest that holds it (`Contributes.kit`). The kit schema rules stay in the app.

/// The `[contributes.kit]` table as TOML gave it, before any schema rule. Decoding it never
/// throws, so a kit with a bad key, an unknown kind or a date value still loads as an extension and
/// the validator refuses it with a reason (never a decode failure, never a silent skip).
package enum KitTOML: Codable, Sendable, Equatable {
    case table([String: KitTOML])
    case array([KitTOML])
    case string(String)
    case integer(Int64)
    case double(Double)
    case bool(Bool)
    /// a TOML date or time, or a value the decoder would not hand over: no kit key takes one.
    case unsupported

    private struct Key: CodingKey {
        package var stringValue: String
        package var intValue: Int? { nil }
        package init(stringValue: String) { self.stringValue = stringValue }
        package init?(intValue: Int) { nil }
    }

    /// TOMLDecoder 0.4.5 hands a scalar to the parent's decoder with its token set (a single-value
    /// container), and a table or array to a fresh decoder whose single-value container throws.
    package init(from decoder: Decoder) throws {
        // #883 second line: TOMLGuard caps a header at 64 segments, but a `[[a]]` `[[a.a]]` … chain nests an
        // array and a table per segment (up to 128 levels), and other decoders have no guard. No kit key is this deep.
        guard decoder.codingPath.count <= TOMLGuard.maxDepth else { self = .unsupported; return }
        if let c = try? decoder.singleValueContainer() {
            if let b = try? c.decode(Bool.self) { self = .bool(b) }
            else if let i = try? c.decode(Int64.self) { self = .integer(i) }
            else if let d = try? c.decode(Double.self) { self = .double(d) }
            else if let s = try? c.decode(String.self) { self = .string(s) }
            else { self = .unsupported }
            return
        }
        if let c = try? decoder.container(keyedBy: Key.self) {
            var table: [String: KitTOML] = [:]
            for k in c.allKeys { table[k.stringValue] = (try? c.decode(KitTOML.self, forKey: k)) ?? .unsupported }
            self = .table(table)
            return
        }
        if var c = try? decoder.unkeyedContainer() {
            var items: [KitTOML] = []
            while !c.isAtEnd {
                guard let v = try? c.decode(KitTOML.self) else { items.append(.unsupported); break }
                items.append(v)
            }
            self = .array(items)
            return
        }
        self = .unsupported
    }

    package func encode(to encoder: Encoder) throws {
        switch self {
        case .table(let t):
            var c = encoder.container(keyedBy: Key.self)
            for (k, v) in t { try c.encode(v, forKey: Key(stringValue: k)) }
        case .array(let a):
            var c = encoder.unkeyedContainer()
            for v in a { try c.encode(v) }
        case .string(let s): var c = encoder.singleValueContainer(); try c.encode(s)
        case .integer(let i): var c = encoder.singleValueContainer(); try c.encode(i)
        case .double(let d): var c = encoder.singleValueContainer(); try c.encode(d)
        case .bool(let b): var c = encoder.singleValueContainer(); try c.encode(b)
        case .unsupported: var c = encoder.singleValueContainer(); try c.encodeNil()
        }
    }
}
