import Foundation

/// #3376: a step of the keyboard.
public enum ByteMove: Equatable, Sendable {
    case left, right, rowStart, rowEnd, first, last
    /// Whole rows, up below zero.
    case rows(Int)
}

/// The chosen bytes: a true range of addresses. A chosen number of 4 bytes is all 4 of them, so what is told, copied
/// and coloured is the same.
public struct ByteSelection: Equatable, Sendable {
    /// The number where it began, and the one where it is now.
    public let anchor: ClosedRange<UInt64>
    public let head: ClosedRange<UInt64>

    public var range: ClosedRange<UInt64> {
        min(anchor.lowerBound, head.lowerBound)...max(anchor.upperBound, head.upperBound)
    }
    /// Nil for all 2^64 bytes, which no number here can hold.
    public var count: UInt64? {
        let (count, over) = (range.upperBound - range.lowerBound).addingReportingOverflow(1)
        return over ? nil : count
    }

    private init(_ anchor: ClosedRange<UInt64>, _ head: ClosedRange<UInt64>) { (self.anchor, self.head) = (anchor, head) }

    public init(at address: UInt64, in layout: ByteLayout) {
        let number = layout.number(at: address)
        self.init(number, number)
    }

    public init(all layout: ByteLayout) {
        self.init(layout.number(at: layout.span.lowerBound), layout.number(at: layout.span.upperBound))
    }

    public func extended(to address: UInt64, in layout: ByteLayout) -> ByteSelection {
        ByteSelection(anchor, layout.number(at: address))
    }

    /// Another way to show: grown to whole numbers of it.
    public func fitted(to layout: ByteLayout) -> ByteSelection {
        func whole(_ part: ClosedRange<UInt64>) -> ClosedRange<UInt64> {
            layout.number(at: part.lowerBound).lowerBound...layout.number(at: part.upperBound).upperBound
        }
        return ByteSelection(whole(anchor), whole(head))
    }

    public func moved(_ move: ByteMove, extending: Bool, in layout: ByteLayout) -> ByteSelection {
        let span = layout.span, at = head.lowerBound, row = layout.row(of: at)
        let to: UInt64
        switch move {
        case .left: to = at > span.lowerBound ? at - 1 : at
        case .right: to = head.upperBound < span.upperBound ? head.upperBound + 1 : at
        case .rowStart: to = layout.row(row).range.lowerBound
        case .rowEnd: to = layout.row(row).range.upperBound
        case .first: to = span.lowerBound
        case .last: to = span.upperBound
        case .rows(let rows):
            to = layout.address(row: ByteLayout.moved(row, by: rows, last: layout.lastRow), place: layout.place(of: at))
        }
        return extending ? extended(to: to, in: layout) : ByteSelection(at: to, in: layout)
    }
}
