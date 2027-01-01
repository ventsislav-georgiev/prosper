import Foundation

/// Many rows moved by one distance, before it is done: what each chosen row's address says now and would say then.
public struct KeptShift: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case shifted
        /// Counts from the row above it, and that one moves: moved once, its own text stays.
        case withParent
        /// The same, but where it would stand is no address.
        case lost
        /// It would leave the address space.
        case refused
        case group
    }

    public struct Row: Equatable, Sendable {
        public let id: KeptID
        /// Both empty for a group.
        public let old: String
        public let new: String
        public let outcome: Outcome
        let place: KeptPlace?
    }

    public let distance: PlaceDistance
    /// The chosen rows in the order shown, each once.
    public let rows: [Row]
    /// Rows that were not chosen and move too, since they count from one that does.
    public let along: Int
    /// Rows, chosen or not, that have an address now and would have none.
    public let lost: Int
    /// #3508: the first of them in the order shown.
    public let firstLost: KeptID?
}

extension KeptList {
    /// The preview. Nothing changes until it is handed to `apply`.
    public func shift(_ ids: Set<KeptID>, by distance: PlaceDistance) throws(KeptRefusal) -> KeptShift {
        let chosen = tree.chosen(ids)
        guard !chosen.isEmpty else { throw .nothingChosen }
        guard chosen.contains(where: { self[$0]?.isGroup == false }) else { throw .groupsHaveNoAddress }
        var rows: [KeptShift.Row] = [], moved: [KeptID: PlaceState] = [:], along = 0, lost = 0, firstLost: KeptID?
        for id in tree.withAllBelow(tree.top) {
            let isChosen = ids.contains(id)
            guard let data = self[id]?.data else {
                if isChosen { rows.append(KeptShift.Row(id: id, old: "", new: "", outcome: .group, place: nil)) }
                continue
            }
            let old = PlaceText.whole(data.place)
            if data.place.base == .parent, let parent = parent(of: id), let above = moved[parent] {
                let state = workedOut(data, parent: above)
                moved[id] = state
                var isLost = false
                if case .at? = address(of: id), case .nowhere = state { isLost = true }
                // Counts from a pointer row that moves: nobody knows yet where that one leads.
                if state == .nowhere(.notFollowed) { isLost = false }
                if isLost { (lost, firstLost) = (lost + 1, firstLost ?? id) }
                if isChosen {
                    rows.append(KeptShift.Row(id: id, old: old, new: old, outcome: isLost ? .lost : .withParent, place: data.place))
                } else {
                    along += 1
                }
            } else if isChosen {
                let place = shifted(id, data, by: distance)
                if let place {
                    var new = data
                    new.place = place
                    moved[id] = workedOut(new, parent: self.parent(of: id).flatMap { address(of: $0) })
                }
                rows.append(KeptShift.Row(id: id, old: old, new: place.map(PlaceText.whole) ?? old,
                                          outcome: place == nil ? .refused : .shifted, place: place ?? data.place))
            }
        }
        return KeptShift(distance: distance, rows: rows, along: along, lost: lost, firstLost: firstLost)
    }

    /// Nil when the text, or the value where it stands now, would leave the address space.
    /// Of a pointer row the first pointer moves, and its steps stay.
    private func shifted(_ id: KeptID, _ data: KeptData, by distance: PlaceDistance) -> KeptPlace? {
        if data.path != nil {
            if let base = base(of: id), UInt64(exactly: Int128(base) + distance.value) == nil { return nil }
        } else if case .at(let address)? = self.address(of: id) {
            let first = Int128(address) + distance.value
            guard UInt64(exactly: first) != nil, UInt64(exactly: first + Int128(data.kind.size - 1)) != nil else { return nil }
        }
        return data.place.shifted(by: distance)
    }
}
