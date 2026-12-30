import AppKit

/// #3230: the widths the person gave to columns, by the columns' stored names and at the usual text size. A column without one
/// has its usual width, and the name what the others leave.
enum ProcessColumnWidths {
    static let range = 20.0...PlainListLayout.widest
    /// The widest a double click on an edge makes a column.
    static let widestFit: CGFloat = 600

    /// Whatever is no width in the range is passed over. A name that only a newer version knows stays.
    static func known(_ stored: Any?) -> [String: Double] {
        var widths: [String: Double] = [:]
        for case let (name, width as Double) in stored as? [String: Any] ?? [:] where range.contains(width) { widths[name] = width }
        return widths
    }
}

extension ProcessColumn {
    /// By hand it gets no narrower.
    var leastWidth: CGFloat { self == .name ? 120 : 40 }
    /// The name takes what the others leave, and at least this.
    static let leastNameLeft: CGFloat = 160
}

/// #3230: what a set keeps besides its columns.
struct ProcessColumnSetLook: Equatable, Sendable {
    /// Of the set's own columns; one without has its usual width.
    var widths: [String: Double] = [:]
    /// The stored name of the column. nil: as a tree.
    var sort: String?
    var ascending = false

    init() {}
    @MainActor init(_ model: ProcessInspectorModel) {
        let names = Set(model.columns.map(\.rawValue))
        widths = model.widths.filter { names.contains($0.key) }
        if let now = model.tree.sort { (sort, ascending) = (now.column.rawValue, now.ascending) }
    }
    /// nil: a set of a version before this, or a damaged one: only its columns count.
    init?(stored: [String: Any]) {
        guard let kept = stored["widths"] as? [String: Any] else { return nil }
        widths = ProcessColumnWidths.known(kept)
        sort = stored["sort"] as? String
        ascending = stored["ascending"] as? Bool ?? false
    }

    var kept: [String: Any] {
        var all: [String: Any] = ["widths": widths]
        if let sort { (all["sort"], all["ascending"]) = (sort, ascending) }
        return all
    }
    func order(in columns: [ProcessColumn]) -> ProcessSort? {
        sort.flatMap(ProcessColumn.init).flatMap { columns.contains($0) ? ProcessSort(column: $0, ascending: ascending) : nil }
    }
}

extension ProcessInspectorModel {
    /// For the app's own window: the numbers of the Mac's language, and the widths that were kept.
    func takeKeptLook(_ locale: Locale = .current) {
        numbers = ProcessDigits(locale)
        frame.numbers.style = numbers
        change(widths: Preferences.processInspectorColumnWidths)
        keepWidths = { Preferences.processInspectorColumnWidths = $0 }
    }

    /// Under the mouse it is written when the edge is let go, by `saveWidths`.
    func widen(_ column: ProcessColumn, to width: Double) {
        guard width.isFinite else { return }
        var new = widths
        new[column.rawValue] = min(max(width, ProcessColumnWidths.range.lowerBound), ProcessColumnWidths.range.upperBound)
        change(widths: new, isSaved: false)
    }

    func resetWidths() { change(widths: [:]) }

    /// The columns of a set, and its widths and its order where it has them.
    func show(_ set: ProcessColumnSet) {
        if let look = set.look {
            var new = widths
            for column in set.columns { new[column.rawValue] = look.widths[column.rawValue] }
            change(widths: new)
        }
        show(set.columns)
        if let look = set.look { sort(by: look.order(in: set.columns)) }
    }
}
