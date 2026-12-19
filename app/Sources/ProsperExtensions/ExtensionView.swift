import Foundation

/// The declarative UI contract between an extension and the host (ADR-002 §D7).
///
/// A `mode = "view"` command returns a JSON-encoded component **tree**; the host
/// decodes it into these value types and renders them as native SwiftUI — the
/// extension describes *structure*, never pixels, and ships no UI code. Inspired
/// by Raycast's component model and VSCode's strict contribution surface.
///
/// The supported root components are `list`, `detail`, `form`, `grid` and `chart`. This
/// is the entire v1 (api_level 1) UI surface — intentionally small, native, and
/// strictly typed so the look stays consistent and fast.
package enum ExtensionViewNode: Decodable, Equatable, Sendable {
    case list(ListNode)
    case detail(DetailNode)
    case form(FormNode)
    case grid(GridNode)
    case loading(LoadingNode)
    case converter(ConverterNode)
    case chart(ChartNode)

    private enum TypeKey: String, CodingKey { case type }

    package init(from decoder: Decoder) throws {
        let tag = try decoder.container(keyedBy: TypeKey.self).decode(String.self, forKey: .type)
        switch tag {
        case "list":      self = .list(try ListNode(from: decoder))
        case "detail":    self = .detail(try DetailNode(from: decoder))
        case "form":      self = .form(try FormNode(from: decoder))
        case "grid":      self = .grid(try GridNode(from: decoder))
        case "loading":   self = .loading(try LoadingNode(from: decoder))
        case "converter": self = .converter(try ConverterNode(from: decoder))
        case "chart":     self = .chart(try ChartNode(from: decoder))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: try decoder.container(keyedBy: TypeKey.self),
                debugDescription: "unknown view component \"\(tag)\"")
        }
    }

    /// Decode a JSON component tree returned by an extension's view handler.
    package static func decode(json: String) throws -> ExtensionViewNode {
        try JSONDecoder().decode(ExtensionViewNode.self, from: Data(json.utf8))
    }

    /// A built-in indeterminate spinner shown by the host while an async view
    /// command or action runs. Extensions never have to build this themselves.
    package static func spinner(_ title: String? = nil, subtitle: String? = nil) -> ExtensionViewNode {
        .loading(LoadingNode(title: title, subtitle: subtitle, progress: nil))
    }

    package var title: String? {
        switch self {
        case .list(let n):      return n.title
        case .detail(let n):    return n.title
        case .form(let n):      return n.title
        case .grid(let n):      return n.title
        case .loading(let n):   return n.title
        case .converter(let n): return n.title
        case .chart(let n):     return n.title
        }
    }

    /// The text the runner's Enter key copies when this tree is shown inline (e.g.
    /// the primary translation). First list/grid item title, or the detail body.
    package var primaryCopyText: String {
        switch self {
        case .list(let n):    return n.items.first?.title ?? ""
        case .grid(let n):    return n.items.first?.title ?? ""
        case .detail(let n):  return n.markdown
        case .converter(let n): return n.right.value ?? ""
        case .form, .loading, .chart: return ""
        }
    }
}

/// A button the user can trigger on an item, a form, or a detail view. When
/// fired, the host calls the extension's action handler with `id` (and, for
/// forms, the collected field values).
package struct ExtensionAction: Decodable, Equatable, Identifiable, Sendable {
    package let id: String
    package let title: String
    package let icon: String?
    /// Optional opaque value passed back to the extension (e.g. an item key).
    package let value: String?
}

package struct ListNode: Decodable, Equatable, Sendable {
    package let title: String?
    /// Optional trailing header text (e.g. Translate's "Detected: EN"), shown as a
    /// chip beside the title. Purely informational — not an item.
    package let subtitle: String?
    package let searchable: Bool?
    package let items: [ListItem]
    /// Visual style of the inline list. `"cards"` (default) = stacked
    /// reading-focused cards with full wrapped text (Translate). `"rows"` =
    /// compact Raycast launcher rows with a leading icon and a trailing category
    /// label (the `open` app launcher — matches the native `o ` results 1:1).
    package let style: String?

    package var isSearchable: Bool { searchable ?? false }
    /// True when the extension asked for compact launcher rows rather than cards.
    package var isRowStyle: Bool { style == "rows" }
}

package struct ListItem: Decodable, Equatable, Identifiable, Sendable {
    package let id: String
    package let title: String
    package let subtitle: String?
    package let icon: String?
    /// Trailing accessory text (e.g. a shortcut, a count).
    package let accessory: String?
    package let actions: [ExtensionAction]?
    /// Absolute file path whose Finder icon is shown as the leading glyph instead
    /// of an SF Symbol (e.g. an app bundle's real icon in the `open` launcher).
    package let image: String?
    /// Absolute file path / URL the host opens natively when this row is
    /// committed (Enter / click) — e.g. an app bundle to launch. Lets a declarative
    /// extension list trigger a native side-effect without a Lua action round-trip.
    package let launch: String?
    /// A web/deeplink URL the host opens natively when this row is committed
    /// (e.g. a bookmark). Routed through the same URL-open + favicon path as
    /// Quicklinks, so http(s) rows show the page's favicon. Distinct from
    /// `launch` (which is treated as a file/app-bundle path).
    package let url: String?
    /// True marks an in-progress placeholder row: the host renders a small
    /// indeterminate spinner next to the title (Translate's "Finding
    /// alternatives…" while enrichment streams in).
    package let loading: Bool?
    /// True renders `title` as block markdown (headings, bullet/numbered lists,
    /// code fences, inline bold/italic/code) instead of plain text — used by
    /// QuickChat for the local model's rich-text answers.
    package let markdown: Bool?
    /// #2621: in a live panel, a node drawn under the row's text (a v1 view ignores it, as it ignores unknown keys).
    package var content: PanelSlot? = nil

    package var allActions: [ExtensionAction] { actions ?? [] }
    /// #2621: the row's panel node as a list (empty outside a panel, or when the limits dropped it).
    package var panelNodes: [PanelNode] { content?.node.map { [$0] } ?? [] }
    package var isLoading: Bool { loading ?? false }
    package var isMarkdown: Bool { markdown ?? false }
}

package struct DetailNode: Decodable, Equatable, Sendable {
    package let title: String?
    /// Markdown body, rendered natively.
    package let markdown: String
    package let actions: [ExtensionAction]?
    /// #2621: in a live panel, nodes drawn under the markdown (a v1 view ignores them).
    package var children: PanelChildren? = nil

    package var allActions: [ExtensionAction] { actions ?? [] }
}

package struct GridNode: Decodable, Equatable, Sendable {
    package let title: String?
    package let columns: Int?
    package let items: [ListItem]

    package var columnCount: Int { max(1, columns ?? 3) }
}

/// A loading state. `progress` absent / null → an indeterminate (infinite)
/// spinner; a value in 0…1 → a determinate (progressive) bar with a percentage.
/// Built by `host.ui.loading{ title=, subtitle=, progress= }`, and also shown
/// automatically by the host while an async view command or action is in flight.
package struct LoadingNode: Decodable, Equatable, Sendable {
    package let title: String?
    package let subtitle: String?
    package let progress: Double?

    /// Clamped to 0…1; nil stays nil (indeterminate).
    package var clampedProgress: Double? { progress.map { min(max($0, 0), 1) } }
}

package struct FormNode: Decodable, Equatable, Sendable {
    package let title: String?
    package let fields: [FormField]
    package let actions: [ExtensionAction]?

    package var allActions: [ExtensionAction] { actions ?? [] }
}

package enum FormFieldKind: String, Decodable, Equatable, Sendable {
    case text, password, toggle, dropdown, number, textarea
}

package struct FormField: Decodable, Equatable, Identifiable, Sendable {
    package let id: String
    package let label: String
    package let kind: FormFieldKind
    package let value: String?
    package let options: [String]?
    package let placeholder: String?

    package var allOptions: [String] { options ?? [] }
    package var defaultValue: String { value ?? "" }
}

/// One side of a `converter`: a labelled, editable text pane.
package struct ConverterPane: Decodable, Equatable, Sendable {
    package let label: String?
    package let placeholder: String?
    package let value: String?
}

/// A live, bidirectional two-pane transform window (e.g. Base64 encode/decode).
/// Editing the LEFT pane runs the `forward` extension function over its text and
/// writes the result into the RIGHT pane; editing the RIGHT pane runs `backward`
/// into the LEFT. `forward`/`backward` are the names of global Lua functions in
/// the owning extension's VM — each takes the edited text and returns the
/// transformed string. This is the canonical "window with predefined controls"
/// an extension opens via `host.window.open` (ADR-002 §D7).
package struct ConverterNode: Decodable, Equatable, Sendable {
    package let title: String?
    package let left: ConverterPane
    package let right: ConverterPane
    /// Global Lua function name: left text → right text.
    package let forward: String
    /// Global Lua function name: right text → left text.
    package let backward: String
    /// Render the panes with a monospaced font (default true — most converters
    /// deal in code-like text such as Base64 / hex / JSON).
    package let mono: Bool?

    package var isMonospaced: Bool { mono ?? true }
}

/// A line or bar chart, built by `host.ui.chart{ title=, kind="line"|"bar", x_label=,
/// y_label=, series={ {name=, points={ {x=, y=}, ... }}, ... }, empty_text= }` (#2023).
/// The tree comes from an extension, so decoding is the trust boundary: more than
/// `maxSeries` series, `maxPoints` points in one series or `maxTotalPoints` across
/// all series is a decode error (each count is checked before that list's elements
/// are decoded), and a point whose x or y is
/// null (Lua's NaN/inf encode as null) or non-finite is dropped.
package struct ChartNode: Decodable, Equatable, Sendable {
    static let maxSeries = 12
    static let maxPoints = 1000
    /// Across all series: bounds the marks one chart draws (12 x 1000 would be 12,000).
    static let maxTotalPoints = 2000

    package enum Kind: String, Decodable, Equatable, Sendable { case line, bar }

    /// x is categorical text (a date or tier label) or a number.
    package enum X: Equatable, Sendable {
        case text(String)
        case number(Double)

        package var label: String {
            switch self {
            case .text(let s): return s
            case .number(let d): return d.formatted()
            }
        }
        package var number: Double {
            if case .number(let d) = self { return d }
            return 0
        }
    }

    package struct Point: Equatable, Sendable {
        package let x: X
        package let y: Double
    }

    package struct Series: Equatable, Sendable {
        package let name: String
        package let points: [Point]
    }

    package let title: String?
    package let kind: Kind
    package let xLabel: String?
    package let yLabel: String?
    package let series: [Series]
    package let emptyText: String?
    /// A numeric x axis only when every point's x is a number; otherwise every x is drawn as text.
    package let isNumericX: Bool

    package var emptyMessage: String { emptyText ?? "No data" }
    /// At most maxTotalPoints, so the sum cannot overflow.
    package var pointCount: Int { series.reduce(0) { $0 + $1.points.count } }
    package var isEmpty: Bool { pointCount == 0 }
    package var accessibilitySummary: String {
        "\(title ?? "Chart"), \(series.count) series, \(pointCount) points"
    }

    private enum Keys: String, CodingKey { case title, kind, series, x_label, y_label, empty_text }
    private enum SeriesKeys: String, CodingKey { case name, points }
    private enum PointKeys: String, CodingKey { case x, y }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        kind = try c.decode(Kind.self, forKey: .kind)
        xLabel = try c.decodeIfPresent(String.self, forKey: .x_label)
        yLabel = try c.decodeIfPresent(String.self, forKey: .y_label)
        emptyText = try c.decodeIfPresent(String.self, forKey: .empty_text)

        var out: [Series] = []
        var total = 0
        if var sc = try Self.list(c, .series) {
            guard (sc.count ?? 0) <= Self.maxSeries else {
                throw DecodingError.dataCorruptedError(
                    in: sc, debugDescription: "chart has more than \(Self.maxSeries) series")
            }
            while !sc.isAtEnd {
                let s = try sc.nestedContainer(keyedBy: SeriesKeys.self)
                var points: [Point] = []
                if var pc = try Self.list(s, .points) {
                    guard (pc.count ?? 0) <= Self.maxPoints else {
                        throw DecodingError.dataCorruptedError(
                            in: pc, debugDescription: "chart series has more than \(Self.maxPoints) points")
                    }
                    // Each count is <= maxPoints and the running total is checked every series, so no overflow.
                    total += pc.count ?? 0
                    guard total <= Self.maxTotalPoints else {
                        throw DecodingError.dataCorruptedError(
                            in: pc, debugDescription: "chart has more than \(Self.maxTotalPoints) points in total")
                    }
                    points.reserveCapacity(pc.count ?? 0)
                    while !pc.isAtEnd {
                        let p = try pc.nestedContainer(keyedBy: PointKeys.self)
                        // A missing x or y key throws; null (Lua NaN/inf) or non-finite drops the point.
                        if try p.decodeNil(forKey: .x) || p.decodeNil(forKey: .y) { continue }
                        let y = try p.decode(Double.self, forKey: .y)
                        let x: X
                        if let text = try? p.decode(String.self, forKey: .x) {
                            x = .text(text)
                        } else {
                            x = .number(try p.decode(Double.self, forKey: .x))
                        }
                        guard y.isFinite, x.number.isFinite else { continue }
                        points.append(Point(x: x, y: y))
                    }
                }
                out.append(Series(name: try s.decodeIfPresent(String.self, forKey: .name) ?? "", points: points))
            }
        }
        series = out
        isNumericX = out.allSatisfy { $0.points.allSatisfy { if case .number = $0.x { true } else { false } } }
    }

    /// The list at `key`, or nil when absent, null, or `{}` (Lua encodes an empty table as an object).
    private static func list<K: CodingKey>(
        _ c: KeyedDecodingContainer<K>, _ key: K
    ) throws -> UnkeyedDecodingContainer? {
        guard c.contains(key), try !c.decodeNil(forKey: key) else { return nil }
        if (try? c.decode([String: Bool].self, forKey: key))?.isEmpty == true { return nil }
        return try c.nestedUnkeyedContainer(forKey: key)
    }
}
