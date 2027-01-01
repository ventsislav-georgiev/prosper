/// #3678: one TCP connection over IPv4, as the kernel's own list names it. The caller names it by the kernel's id alone; all the rest
/// is the helper's own finding.
package struct HelperConnection: Sendable, Equatable {
    package struct End: Sendable, Equatable {
        /// 192.0.2.7 is 0xC0000207.
        package let address: UInt32, port: UInt16
        package init(address: UInt32, port: UInt16) { (self.address, self.port) = (address, port) }

        var text: String { [24, 16, 8, 0].map { "\(address >> $0 & 255)" }.joined(separator: ".") + ", port \(port)" }
    }

    /// Another one for each connection, as long as the Mac runs.
    package let id: UInt64
    /// The program that used it last, and the one it is used for. 0: that is the same one.
    package let owner: Int32, delegate: Int32
    package let local: End, remote: End
    package let isEstablished: Bool
    /// The number that this Mac accepts a reset with. It goes on with what comes in.
    package let next: UInt32

    package init(id: UInt64, owner: Int32, delegate: Int32 = 0, local: End, remote: End, isEstablished: Bool = true, next: UInt32) {
        (self.id, self.owner, self.delegate, self.local, self.remote, self.isEstablished, self.next) = (id, owner, delegate, local, remote, isEstablished, next)
    }

    package enum Look: Sendable, Equatable {
        case found(HelperConnection)
        case none
        /// It is there, and no IPv4.
        case otherKind
        /// With the errno.
        case unreadable(Int32)
    }

    /// The one the person was asked about, and established now.
    package func isStill(_ asked: HelperConnection) -> Bool {
        isEstablished && asked.isEstablished && id == asked.id && owner == asked.owner && delegate == asked.delegate && local == asked.local && remote == asked.remote
    }
}

/// What a request holds from add on.
package struct HelperHeldConnection: Sendable, Equatable {
    package let connection: HelperConnection
    /// The start of the program it is used for, if that is another one.
    let delegate: ProcessRef?
}

extension HelperEyes {
    /// For a request to close one: the connection, which this program must have. Whoever it is used for is judged as its owner is.
    /// `done` and nil: another kind of request.
    func held(_ action: HelperAction, of ref: ProcessRef, _ teams: Set<String>?) -> (HelperResult, HelperHeldConnection?) {
        guard case .close(let id) = action else { return (.done, nil) }
        switch connection(id) {
        case .none: return (.gone, nil)
        case .otherKind: return (.notThisWay, nil)
        case .unreadable: return (.unreadable, nil)
        case .found(let one):
            guard one.id == id, one.isEstablished else { return (.gone, nil) }
            guard one.owner == ref.pid else { return (.usedByAnother, nil) }
            guard one.delegate != 0, one.delegate != ref.pid else { return (.done, HelperHeldConnection(connection: one, delegate: nil)) }
            guard case .found(let other) = look(one.delegate) else { return (.unreadable, nil) }
            let (result, _, verdict) = judge(other, action, teams)
            guard result == .done, let verdict else { return (result == .done ? .unreadable : result, nil) }
            if let why = HelperResult(verdict) { return (why, nil) }
            return (.done, HelperHeldConnection(connection: one, delegate: other))
        }
    }

    /// Just before it is closed. The connection itself is read again by whoever closes it.
    func mayStill(_ held: HelperHeldConnection?, _ action: HelperAction, _ teams: Set<String>?) -> Bool {
        guard let delegate = held?.delegate else { return true }
        let (result, _, verdict) = judge(delegate, action, teams)
        return result == .done && verdict == .may
    }
}

extension HelperLimits {
    /// Every connection of the Mac, unlike the answer of the call `connections`: one that is missing would count as closed.
    package static let everyConnection = HelperLimits(entries: 1 << 20, bytes: 1 << 28, gap: 0)
}
