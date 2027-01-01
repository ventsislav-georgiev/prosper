import Foundation

/// #3561: what the windows of the Process Inspector get instead of a `MemoryTool`: it has no word for changing a program, and no way to
/// the tool behind it. Only the file that makes the tools makes one (ProcessMemoryReachTests). Any thread; the answers come on the tool's.
package final class MemoryReading: Sendable {
    package typealias Answer = @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void

    private let tool: any MemoryTool
    private let end = End()

    /// `make` gets `news` for what the tool has to tell. nil: there is no tool.
    package init?(news: @escaping @Sendable (MemoryNews) -> Void, _ make: (_ news: @escaping @Sendable (MemoryNews) -> Void) -> (any MemoryTool)?) {
        guard let tool = make(news) else { return nil }
        self.tool = tool
    }

    // MARK: the five

    package func regions(_ filter: RegionFilter, from: Int, _ answer: @escaping Answer) { ask(.regions(filter, from: from), answer) }
    package func values(_ spots: [MemorySpot], _ answer: @escaping Answer) { ask(.values(spots), answer) }
    /// How it goes and how it ends comes as `MemoryNews`.
    package func findTexts(_ wish: MemoryTextsWish, _ answer: @escaping Answer) { ask(.findTexts(wish), answer) }
    package func stopTexts(keeps: Bool, _ answer: @escaping Answer) { ask(.stopTexts(keeps: keeps), answer) }
    package func texts(number: UInt32, from: Int, count: Int, _ answer: @escaping Answer) { ask(.texts(number: number, from: from, count: count), answer) }

    private func ask(_ question: MemoryAsk, _ answer: @escaping Answer) {
        guard !end.isThere else { return answer(.failure(.over)) }
        tool.ask(question, answer)
    }

    // MARK: for the desk

    /// Nothing is asked for anybody from here on.
    package func endAccess() { end.come() }

    private final class End: @unchecked Sendable {      // under `lock`
        private let lock = NSLock()
        private var isOver = false
        var isThere: Bool { lock.withLock { isOver } }
        func come() { lock.withLock { isOver = true } }
    }
}
