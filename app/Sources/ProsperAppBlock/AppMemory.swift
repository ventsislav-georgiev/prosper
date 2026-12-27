import CoreGraphics

/// #3111: what the reader of one block knows about password fields from its looks so far. What was one once stays one: a program
/// that shows the password tells a plain text field, or puts another one in its place. It holds elements, places and the names of
/// the fields, never a value or a text. A window here is the nearest window, sheet, drawer or popover, so a field in a sheet is the
/// same from every look.
/// Known limits. A password field without a name, whose successor has none either, is missed when the page was scrolled before the
/// password was shown, or after a complete look without the field. A program that shows the password as a plain LABEL in the place of
/// the field, as some database, FTP and mail programs do, is not caught; only the element that was the field itself stays secret
/// when it turns into a label.
final class AppMemory<Element: Hashable & Sendable> {
    private struct Place: Equatable {
        var home: Element
        /// From the corner of `home`; nil when nobody knows where.
        var rect: CGRect?
        /// Of `home` at that time.
        var size: CGSize?
    }

    /// Without places: it is gone and forgotten, and only counts when this very element comes back.
    /// `isField`: people type into it. False: its kind could never be read.
    private struct Field { var places: [Place] = [], isField = false, name: String? }

    /// `maybe`: a doubt, which hides a field in this look only. `yes`: it is a password field from now on.
    enum Match { case no, maybe, yes }

    static var most: Int { 200 }
    private static var mostPlaces: Int { 20 }
    private static var mostPlain: Int { 2_000 }

    private var fields: [Element: Field] = [:]
    /// Text fields that a look found at a place and to be plain ones, with all password fields known by now. One that is missing
    /// here is only judged again, and so is one that has another name than it had then.
    private var plain: [Element: String] = [:]
    /// A field did not fit in. Nobody knows which, so from now on every text field may be one.
    private(set) var isOver = false
    /// What the password fields of a window were called, until it closes: a tab that comes back may show one as plain.
    private var names: [Element: Set<String>] = [:]
    private static var mostNames: Int { 50 }

    var isFull: Bool { isOver || count >= Self.most }
    /// Those with a place.
    var count: Int { fields.values.filter { !$0.places.isEmpty }.count }
    var homes: Set<Element> { Set(fields.values.flatMap { $0.places.map(\.home) }).union(names.keys) }

    func holds(_ element: Element) -> Bool { fields[element] != nil }
    func isField(_ element: Element) -> Bool { fields[element]?.isField == true }
    func isPlain(_ element: Element, _ facts: AppFacts) -> Bool { plain[element] == Self.name(facts) ?? "" }

    /// Some field in this window counts.
    func guards(_ home: Element) -> Bool { isOver || fields.values.contains { $0.places.contains { $0.home == home } } }

    /// It is called as a password field of this window is or was.
    func knows(_ facts: AppFacts, in home: Element) -> Bool { Self.name(facts).map { names[home]?.contains($0) == true } ?? false }

    /// The name of a text field; nil when it has none.
    static func name(_ facts: AppFacts) -> String? {
        [facts.title, facts.placeholder].lazy.compactMap { $0.map(AppText.folded) }.first { !$0.isEmpty }
    }

    /// Whether a text field at `rect` is or may be the successor of a remembered one. `met`: what this look met so far. `isWhole`:
    /// the look is over and saw all of the window, so what it did not meet is gone.
    func match(_ rect: CGRect, _ name: String?, in home: Element, size: CGSize?, met: Set<Element>, isWhole: Bool) -> Match {
        if isOver { return .maybe }
        var match = Match.no
        if let name, names[home]?.contains(name) == true, !met.contains(where: { fields[$0]?.name == name }) {
            if isWhole { return .yes }
            match = .maybe
        }
        for (element, field) in fields where field.places.contains(where: { $0.home == home }) {
            let isMet = met.contains(element)
            for place in field.places where place.home == home {
                guard let old = place.rect, let spots = Self.spots(place, now: size) else {
                    // One that is there was not replaced. Of one that never had a place the name must fit, or a field no one
                    // sees would hide all others for good. After a move of the window it may be anywhere.
                    let hadPlace = field.places.contains { $0.home == home && $0.rect != nil }
                    if !isMet, hadPlace || name == nil || field.name == nil || name == field.name { match = .maybe }
                    continue
                }
                guard spots.contains(where: { Self.lies(rect, over: $0, height: old.height) }) else { continue }
                // In a window of another size the field itself may still tell its new place, later in this look.
                if field.isField, place.size == size || isMet || isWhole { return .yes }
                match = .maybe
            }
            if !isMet, let name, name == field.name {
                if isWhole { return .yes }
                match = .maybe
            }
        }
        return match
    }

    /// Over by half of the smaller one. An editor that is shown where the field was is no successor of it, but a password field can
    /// be a line of a point or two with drawn boxes over it, so what is not high in itself always counts.
    private static func lies(_ rect: CGRect, over old: CGRect, height: CGFloat) -> Bool {
        if rect.height > 3 * height, rect.height > 60 { return false }
        return shared(old, rect) * 2 >= min(old.width * old.height, rect.width * rect.height)
    }

    private static func shared(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let both = a.intersection(b)
        return both.isNull ? 0 : both.width * both.height
    }

    /// Where the field may be now. In a window of another size it moved along: with the left edge, the middle or the right edge,
    /// and the same from the top to the bottom; a stretched one lies over one of these. nil: nobody knows.
    private static func spots(_ place: Place, now: CGSize?) -> [CGRect]? {
        guard let old = place.rect, let size = place.size, let now else { return nil }
        if size == now { return [old] }
        let dx = now.width - size.width, dy = now.height - size.height
        let across = [old.minX, old.minX + dx / 2, old.minX + dx], down = [old.minY, old.minY + dy / 2, old.minY + dy]
        return across.flatMap { x in down.map { CGRect(x: x, y: $0, width: old.width, height: old.height) } }
    }

    // MARK: what a look finds

    /// Only at the end of a look that is used.
    func meet(_ element: Element, _ facts: AppFacts) {
        if plain.count >= Self.mostPlain { plain = [:] }
        plain[element] = Self.name(facts) ?? ""
    }

    /// `rect`: nil when it cannot be told; then the place from before stays. With a new place all plain ones are judged again.
    func found(_ element: Element, _ facts: AppFacts, in home: Element, rect: CGRect?, size: CGSize?) {
        plain[element] = nil
        if fields[element] == nil, fields.count >= Self.most {
            guard let gone = fields.first(where: { $0.value.places.isEmpty })?.key else { (isOver, plain) = (true, [:]); return }
            fields[gone] = nil
        }
        var field = fields[element] ?? Field()
        let isTyped = AppRole.typed.contains(facts.role ?? "")
        if facts.isSecure || isTyped { field.isField = true }
        // That of a label or a button could be the password, and that of a field used anew is another's.
        if facts.isSecure || isTyped && field.name == nil { field.name = Self.name(facts) ?? field.name }
        if let rect, let size {
            field.places.removeAll { $0.home == home && $0.size != size }
            let place = Place(home: home, rect: rect, size: size)
            if !field.places.contains(place) { field.places.append(place); plain = [:] }
            let here = field.places.filter { $0.home == home }
            if here.count > Self.mostPlaces {   // one that covers them all, so that none is lost
                field.places.removeAll { $0.home == home }
                field.places.append(Place(home: home, rect: here.compactMap(\.rect).reduce(rect) { $0.union($1) }, size: size))
            }
        } else if !field.places.contains(where: { $0.home == home }) {
            field.places.append(Place(home: home))
            plain = [:]
        }
        fields[element] = field
        guard facts.isSecure, let name = field.name, names[home, default: []].count < Self.mostNames else { return }
        if names[home, default: []].insert(name).inserted { plain = [:] }
    }

    /// The window moved during the look, so where the field was is not sure.
    func doubt(_ element: Element, in home: Element) {
        guard let field = fields[element], !field.places.contains(where: { $0.home == home && $0.rect == nil }) else { return }
        fields[element]?.places.append(Place(home: home))
    }

    // MARK: what is over

    /// Its kind could not be read before; now it was, and no one types into it.
    func letGo(_ element: Element) { if !isField(element) { fields[element] = nil } }

    /// After a complete look at `home`: a place where no text field is any more is forgotten. `seen`: the remembered elements that
    /// the look met; `texts`: all text fields there. A field that lies over a place only a little still keeps it, and one with the
    /// name of a field that is gone keeps all of its places.
    func forget(in home: Element, size: CGSize?, seen: [Element: CGRect?], texts: [(element: Element, rect: CGRect?, name: String?)]) {
        for (element, field) in fields where field.places.contains(where: { $0.home == home }) {
            let isMet = seen[element] != nil, met = seen[element] ?? nil
            if isMet, met == nil { continue }   // it is there, but nobody knows where
            if !isMet, let name = field.name, texts.contains(where: { $0.name == name }) { continue }
            fields[element]?.places.removeAll { place in
                guard place.home == home else { return false }
                if let met, place.rect == met { return false }
                let spots = Self.spots(place, now: size)
                return !texts.contains { text in
                    guard text.element != element else { return false }
                    guard let spots, let rect = text.rect else { return true }
                    return spots.contains { Self.shared($0, rect) > 0 }
                }
            }
        }
    }

    /// The window is no more.
    func drop(_ home: Element) {
        names[home] = nil
        for (element, field) in fields where field.places.contains(where: { $0.home == home }) {
            let rest = field.places.filter { $0.home != home }
            if rest.isEmpty { fields[element] = nil } else { fields[element]?.places = rest }
        }
    }

    func clear() { (fields, plain, isOver, names) = ([:], [:], false, [:]) }
}
