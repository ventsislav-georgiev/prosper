import Foundation

/// #3561: what the windows of the Process Inspector get instead of a `MemoryTool`: it has no word for changing a program, and no way to
/// the tool behind it. Only the file that makes the tools makes one (ProcessMemoryReachTests). Any thread; the answers come on the tool's.
package final class MemoryReading: Sendable {
    package typealias Answer = @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void

    private let tool: any MemoryTool
    private let looks: Looks

    /// `make` gets the news that the tool has to tell; they go on to `news`. nil: there is no tool.
    package init?(news: @escaping @Sendable (MemoryNews) -> Void, _ make: (_ news: @escaping @Sendable (MemoryNews) -> Void) -> (any MemoryTool)?) {
        let looks = Looks()
        guard let tool = make({
            looks.hear($0)
            news($0)
        }) else { return nil }
        (self.tool, self.looks) = (tool, looks)
    }

    // MARK: the five

    package func regions(_ filter: RegionFilter, from: Int, _ answer: @escaping Answer) { ask(.regions(filter, from: from), answer) }
    package func values(_ spots: [MemorySpot], _ answer: @escaping Answer) { ask(.values(spots), answer) }
    /// How it goes and how it ends comes as `MemoryNews`.
    package func findTexts(_ wish: MemoryTextsWish, _ answer: @escaping Answer) {
        guard looks.begin(wish.number) else { return answer(.failure(.over)) }
        tool.ask(.findTexts(wish)) { [looks] in
            if case .failure = $0 { looks.end(wish.number) }
            answer($0)
        }
    }
    /// Also after `endAccess`.
    package func stopTexts(keeps: Bool, _ answer: @escaping Answer) { tool.ask(.stopTexts(keeps: keeps), answer) }
    package func texts(number: UInt32, from: Int, count: Int, _ answer: @escaping Answer) { ask(.texts(number: number, from: from, count: count), answer) }

    private func ask(_ question: MemoryAsk, _ answer: @escaping Answer) {
        guard !looks.isOver else { return answer(.failure(.over)) }
        tool.ask(question, answer)
    }

    // MARK: for the desk

    /// A look for texts runs: from its start, before the tool answered, to its end.
    package var isLooking: Bool { looks.isLooking }
    /// Nothing is read for anybody from here on; a look for texts that runs goes on.
    package func endAccess() { looks.endAccess() }

    private final class Looks: @unchecked Sendable {      // all under `lock`
        private let lock = NSLock()
        /// More than one for a moment: a new look takes the place of the one before, and each says how it ended.
        private var running: Set<UInt32> = [], isEnded = false

        var isLooking: Bool { lock.withLock { !running.isEmpty } }
        var isOver: Bool { lock.withLock { isEnded } }
        func endAccess() { lock.withLock { isEnded = true } }
        func begin(_ number: UInt32) -> Bool {
            lock.withLock {
                if !isEnded { running.insert(number) }
                return !isEnded
            }
        }
        func end(_ number: UInt32) { lock.withLock { _ = running.remove(number) } }
        func hear(_ news: MemoryNews) {
            switch news {
            case .textsFound(let found): end(found.number)
            case .textsStopped(let number, _): end(number)
            case .over: lock.withLock { running = [] }
            default: break
            }
        }
    }
}
