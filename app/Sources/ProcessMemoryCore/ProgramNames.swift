import Foundation

public enum ProgramListState: CaseIterable, Sendable {
    case notRead, known
    /// The program is just changing its list. The last one that is known stays until the next look.
    case changing
    case unreadable, gone
}

/// What a module's row says of its names. Functions without a name count too: they are rows as well.
public enum ProgramNamesState: Equatable, Sendable {
    case notLoaded
    /// Being read or waiting for it, with so many that can be used already.
    case loading(Int)
    /// `isAll` false: only the exported ones and the starts of functions, and nobody asks for more now.
    case names(Int, isAll: Bool, damage: [ImageDamage])
    case damaged(ImageFault)
    case stopped
    /// There was no room for them. They come again when they are asked for again.
    case letGo
}

public struct ProgramNamesProgress: Equatable, Sendable {
    /// Of the modules asked for: read whole, or not to be read.
    public let done: Int
    public let of: Int
    /// The one being read now.
    public let current: ProgramModule.ID?
    /// Counted are the names of methods from the classes, which come when all tables are there.
    public var isClasses = false
}

/// The names of a program's modules, read while somebody asks for them.
///
/// Four layers, each of use at once: the exported names and starts of functions, the whole table, the readable forms, and
/// for a module with Objective-C classes the names of their methods.
/// One module is read at a time: each layer for all modules asked for, those in view first, then the main file, then the
/// others. Without `follow` or `ask` nothing is read and nothing runs; there is no timer in it.
///
/// Every call but `look` returns at once. What was read for a module that is gone or no longer wanted is thrown away.
public final class ProgramNames: @unchecked Sendable {
    enum Layer: Int, CaseIterable, Comparable {
        case none, exports, whole, readable, classes
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    enum Mark: Equatable { case stopped, letGo, failed(ImageFault) }

    struct Slot {
        var layer = Layer.none
        var table: ImageTable?
        var readable: ProgramReadableIndex?
        /// Why nothing more is read until it is asked for again.
        var mark: Mark?
        /// The higher, the later it was asked for.
        var lastAsk: UInt64 = 0

        var bytes: Int { (table?.bytes ?? 0) + (readable?.bytes ?? 0) }
    }

    private struct Job {
        let id: UInt64
        let module: ProgramModule
        let layer: Layer
        /// Of the list it was started for, or of a newer one that still has the module.
        var number: UInt64
        var isWanted = true
    }

    private struct State {
        var list: ProgramModules?
        var listState = ProgramListState.notRead
        var stamp: UInt64?
        var cache: ProgramSharedCache?
        var slots: [ProgramModule.ID: Slot] = [:]
        var isFollowed = false
        var inView: [ProgramModule.ID] = [], asked: [ProgramModule.ID] = []
        var running: Job?
        var clock: UInt64 = 0, looks: UInt64 = 0, lastLook: UInt64 = 0, jobs: UInt64 = 0
    }

    private let source: any ProgramModuleSource
    private let memory: any ImageSource
    private let own: ProgramOwnCache?
    private let limit: Int
    private let run: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let onChange: @Sendable () -> Void
    private let lock = NSLock()
    private var state = State()

    /// `limit`: bytes for the names of all modules together. `own`: nil reads system libraries in the program too.
    /// `onChange` comes on the thread that read, after each layer and each new list.
    public init(modules source: any ProgramModuleSource, memory: any ImageSource, own: ProgramOwnCache? = nil, limit: Int = 256 << 20,
                run: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.global(qos: .utility).async(execute: $0) },
                onChange: @escaping @Sendable () -> Void = {}) {
        (self.source, self.memory, self.own, self.limit, self.run, self.onChange) = (source, memory, own, limit, run, onChange)
    }

    // MARK: The list

    public var listState: ProgramListState { lock.withLock { state.listState } }
    /// The last one that is known, also while the program changes it.
    public var modules: ProgramModules? { lock.withLock { state.list } }

    /// Looks whether the list changed and reads it if so. It reads the program, so not on the main thread; the caller says
    /// when. Of two at once the one that began later counts.
    @discardableResult
    public func look(isWanted: @escaping () -> Bool = { true }) -> ProgramListState {
        let (mine, known, last) = lock.withLock {
            state.looks += 1
            return (state.looks, state.listState == .known ? state.stamp : nil, state.listState)
        }
        guard last != .gone else { return .gone }
        var fresh: ProgramModules?, stamp: UInt64?, cache: ProgramSharedCache?, found = ProgramListState.changing
        do throws(ReadFault) {
            let before = try source.stamp()
            if before == known { return .known }
            if let files = try source.modules() {
                do throws(ImageFault) {
                    let all = try ProgramModules.read(files, memory, isWanted: isWanted)
                    // What was read while the program changed its list may be of both.
                    if try Self.asFault({ () throws(ReadFault) in try source.stamp() }) == before {
                        (fresh, stamp, cache, found) = (ProgramModules(all, number: mine), before, source.sharedCache(), .known)
                    }
                } catch {
                    switch error {
                    case .stopped: return last
                    case .targetGone: found = .gone
                    default: found = .unreadable
                    }
                }
            }
        } catch {
            found = error == .targetGone ? .gone : .unreadable
        }
        let result = lock.withLock {
            guard mine > state.lastLook, state.listState != .gone else { return state.listState }
            state.lastLook = mine
            state.listState = found
            if found == .gone { end() }
            if let fresh { (state.stamp, state.cache) = (stamp, cache); take(fresh) }
            return found
        }
        pump()
        onChange()
        return result
    }

    private static func asFault<T>(_ body: () throws(ReadFault) -> T) throws(ImageFault) -> T {
        do throws(ReadFault) { return try body() } catch { throw error == .targetGone ? .targetGone : .unreadable }
    }

    /// Locked. Keeps what was read for modules that stayed.
    private func take(_ fresh: ProgramModules) {
        let old = state.list
        // The same modules again: the number stays, so no answer is lost for nothing.
        if let old, old.all == fresh.all { return }
        func stayed(_ id: ProgramModule.ID) -> Bool {
            guard let new = fresh.module(id), let before = old?.module(id) else { return false }
            return new.isSame(as: before)
        }
        state.slots = state.slots.filter { stayed($0.key) }
        state.inView.removeAll { !stayed($0) }
        state.asked.removeAll { !stayed($0) }
        if let job = state.running {
            if stayed(job.module.id) { state.running?.number = fresh.number } else { state.running?.isWanted = false }
        }
        state.list = fresh
        if state.isFollowed, let main = fresh.main?.id, state.slots[main] == nil { touch([main]) }
    }

    /// Locked. Nobody asks any more.
    private func end() {
        (state.isFollowed, state.inView, state.asked) = (false, [], [])
        state.running?.isWanted = false
    }

    // MARK: What is wanted

    /// Somebody looks at these modules, the first one most. The main file is read after them. Say it again whenever the
    /// view changes; `leave` when it goes.
    public func follow(inView: [ProgramModule.ID]) {
        lock.withLock {
            guard state.listState != .gone else { return }
            let main = state.list?.main?.id
            let new = inView.filter { !state.inView.contains($0) } + (state.isFollowed ? [] : [main].compactMap { $0 })
            for id in new where state.slots[id]?.mark == .letGo { state.slots[id]?.mark = nil }
            (state.isFollowed, state.inView) = (true, inView)
            touch(inView + [main].compactMap { $0 })
            dropUnwanted()
        }
        pump()
    }

    /// The names of these modules, though they are not in view. Also starts one again that was stopped, let go or damaged.
    public func ask(for modules: [ProgramModule.ID]) {
        lock.withLock {
            guard state.listState != .gone else { return }
            for id in modules { state.slots[id]?.mark = nil }
            let known = Set(state.asked)
            state.asked += modules.filter { !known.contains($0) }
            touch(modules)
        }
        pump()
    }

    /// Reads no more of this module, or of any, until `ask`. What is there already can be used.
    public func stop(_ module: ProgramModule.ID? = nil) {
        lock.withLock {
            for one in wished() where module == nil || one.id == module {
                if isOpen(one) { state.slots[one.id, default: Slot()].mark = .stopped }
            }
            state.asked.removeAll { module == nil || $0 == module }
            dropUnwanted()
        }
        pump()
    }

    /// Nobody looks any more: the reading ends and nothing runs. What was read stays, up to the limit.
    public func leave() { lock.withLock { end() } }

    /// Locked. In the order in which they are read.
    private func wished() -> [ProgramModule] {
        guard let list = state.list else { return [] }
        var seen: Set<ProgramModule.ID> = [], main: [ProgramModule.ID] = []
        if state.isFollowed, let id = list.main?.id { main = [id] }
        return (state.inView + main + state.asked).compactMap { seen.insert($0).inserted ? list.module($0) : nil }
    }

    /// Locked. Whether anything is still to be read of it.
    private func isOpen(_ module: ProgramModule, below layer: Layer = .classes) -> Bool {
        guard module.head != nil else { return false }
        guard let slot = state.slots[module.id] else { return true }
        return slot.mark == nil && slot.layer < min(layer, module.hasClasses ? .classes : .readable)
    }

    /// Locked. The first one is asked for most.
    private func touch(_ modules: [ProgramModule.ID]) {
        for id in modules.reversed() where state.list?.module(id) != nil {
            state.clock += 1
            state.slots[id, default: Slot()].lastAsk = state.clock
        }
    }

    /// Locked. The reading ends when its module is no longer asked for.
    private func dropUnwanted() {
        guard let job = state.running else { return }
        if !wished().contains(where: { $0.id == job.module.id && isOpen($0) }) { state.running?.isWanted = false }
    }

    // MARK: Reading

    /// Starts the next piece of work when none is running. One that is no longer wanted runs until it notices.
    private func pump() {
        let next: (job: Job, slot: Slot, cache: ProgramSharedCache?)? = lock.withLock {
            guard state.running == nil, let list = state.list, state.listState != .gone else { return nil }
            let wished = wished()
            for layer in Layer.allCases.dropFirst() {
                guard let module = wished.first(where: { isOpen($0, below: layer) }) else { continue }
                state.jobs += 1
                let job = Job(id: state.jobs, module: module, layer: layer, number: list.number)
                state.running = job
                return (job, state.slots[module.id] ?? Slot(), state.cache)
            }
            return nil
        }
        guard let (job, slot, cache) = next else { return }
        let (id, memory, own) = (job.id, memory, own)
        run { [weak self] in
            let isWanted: @Sendable () -> Bool = { [weak self] in self?.isWanted(id) ?? false }
            guard isWanted() else { self?.finish(id, .failure(.stopped)); return }
            let result = Self.read(job, slot, memory, own, cache, isWanted)
            self?.finish(id, result)
        }
    }

    private func isWanted(_ id: UInt64) -> Bool { lock.withLock { state.running.map { $0.id == id && $0.isWanted } ?? false } }

    private static func read(_ job: Job, _ slot: Slot, _ memory: any ImageSource, _ own: ProgramOwnCache?,
                             _ cache: ProgramSharedCache?, _ isWanted: @escaping @Sendable () -> Bool) -> Result<Slot, ImageFault> {
        do throws(ImageFault) {
            guard let head = job.module.head else { throw .unreadable }
            if job.layer == .readable, let table = slot.table {
                return .success(Slot(layer: .readable, table: table, readable: try ProgramReadableIndex(table, isWanted: isWanted)))
            }
            let ours = own.flatMap { $0.holds(job.module, of: cache) ? $0 : nil }, source = ours?.memory ?? memory
            if job.layer == .classes, let table = slot.table {
                let work = ImageWork(isWanted)
                let found = try ImageClasses(head, ImageReader(source: source, work: work), selectors: ours?.selectors)
                let (joined, moved) = try table.joined(found, work)
                return .success(Slot(layer: .classes, table: joined, readable: slot.readable.map { ProgramReadableIndex($0, moved: moved) }))
            }
            let isFirst = job.layer == .exports
            let made = try ImageTable(head, from: isFirst ? ProgramExportsSource(source, head) : source, isWanted: isWanted)
            return .success(Slot(layer: isFirst ? .exports : .whole, table: made))
        } catch {
            return .failure(error)
        }
    }

    private func finish(_ id: UInt64, _ result: Result<Slot, ImageFault>) {
        lock.withLock {
            guard let job = state.running, job.id == id else { return }
            state.running = nil
            guard job.isWanted, job.number == state.list?.number, state.listState != .gone else { return }
            switch result {
            case .success(let new): keep(new, job.module.id)
            case .failure(.targetGone):
                state.listState = .gone
                end()
            case .failure(.stopped): break
            case .failure(let fault): state.slots[job.module.id, default: Slot()].mark = .failed(fault)
            }
        }
        pump()
        onChange()
    }

    // MARK: The limit

    /// Locked. Makes room by letting go of those not asked for longest. When the new one is itself the first to go, it is not
    /// taken, and those asked for even longer ago are not read for nothing.
    private func keep(_ new: Slot, _ id: ProgramModule.ID) {
        let old = state.slots[id] ?? Slot()
        guard new.bytes <= limit else {
            state.slots[id, default: Slot()].mark = .letGo
            return
        }
        state.slots[id] = Slot(layer: new.layer, table: new.table, readable: new.readable, mark: nil, lastAsk: old.lastAsk)
        var total = state.slots.values.reduce(0) { $0 + $1.bytes }
        while total > limit, let first = state.slots.filter({ $0.value.bytes > 0 }).min(by: { $0.value.lastAsk < $1.value.lastAsk }) {
            guard first.key != id else {
                state.slots[id] = old
                state.slots[id]?.mark = .letGo
                for one in wished() where isOpen(one) && (state.slots[one.id]?.lastAsk ?? 0) < old.lastAsk {
                    state.slots[one.id, default: Slot()].mark = .letGo
                }
                return
            }
            total -= first.value.bytes
            state.slots[first.key] = Slot(mark: .letGo, lastAsk: first.value.lastAsk)
        }
    }

    /// Goes up with each layer of a module's names that is there: an answer from before may lack some. 0: there are none.
    public func step(of id: ProgramModule.ID) -> Int { lock.withLock { state.slots[id]?.layer.rawValue ?? 0 } }

    /// What all names take, about.
    public var bytes: Int { lock.withLock { state.slots.values.reduce(0) { $0 + $1.bytes } } }

    // MARK: What there is

    /// Nil when nothing is asked for.
    public var progress: ProgramNamesProgress? {
        lock.withLock {
            let wished = wished()
            guard !wished.isEmpty else { return nil }
            let job = state.running.flatMap { $0.isWanted ? $0 : nil }, isClasses = job?.layer == .classes
            let open = wished.count { isOpen($0, below: isClasses ? .classes : .whole) }
            return ProgramNamesProgress(done: wished.count - open, of: wished.count, current: job?.module.id, isClasses: isClasses)
        }
    }

    public func state(of id: ProgramModule.ID) -> ProgramNamesState {
        lock.withLock {
            guard let module = state.list?.module(id) else { return .notLoaded }
            if let fault = module.fault { return .damaged(fault) }
            let slot = state.slots[id] ?? Slot(), count = slot.table?.count ?? 0
            if slot.layer >= .whole { return .names(count, isAll: true, damage: slot.table?.damage ?? []) }
            switch slot.mark {
            case .failed(let fault): return .damaged(fault)
            case .stopped: return .stopped
            case .letGo: return .letGo
            case nil: break
            }
            if wished().contains(where: { $0.id == id }) { return .loading(count) }
            guard slot.layer == .exports else { return .notLoaded }
            return .names(count, isAll: false, damage: ProgramExportsSource.damage(slot.table))
        }
    }

    /// What is there at this moment, for questions from any thread.
    public var view: ProgramNamesView {
        lock.withLock {
            let wished = wished()
            return ProgramNamesView(list: state.list, isChanging: state.listState == .changing, slots: state.slots,
                                    loading: Set(wished.filter { isOpen($0, below: .whole) }.map(\.id)),
                                    unfolded: Set(wished.filter { isOpen($0, below: .readable) }.map(\.id)),
                                    unclassed: Set(wished.filter { isOpen($0) }.map(\.id)))
        }
    }

    /// #3485: where the bytes of a module are read, for more than its names: our own copy of the shared cache when it is the same one
    /// (`isOurs`), else the program. With its table when that was read whole. It may read, so not on the main thread.
    package func bytes(of module: ProgramModule) -> (source: any ImageSource, isOurs: Bool, table: ImageTable?) {
        let (cache, slot) = lock.withLock { (state.cache, state.slots[module.id]) }
        let ours = own.flatMap { $0.holds(module, of: cache) ? $0 : nil }
        return (ours?.memory ?? memory, ours != nil, slot.flatMap { $0.layer >= .whole ? $0.table : nil })
    }

    /// One question, as in `names.answer { $0.names(of: addresses) }`. The modules that answered count as asked for, so their
    /// names are kept longer; it starts no reading. A long one, a filter or a name in all modules, not on the main thread.
    public func answer<Value>(_ question: (ProgramNamesView) -> ProgramAnswer<Value>) -> ProgramAnswer<Value> {
        let answer = question(view)
        lock.withLock { touch(answer.used) }
        return answer
    }

    /// Whether an answer is of the list that is known now.
    public func isCurrent<Value>(_ answer: ProgramAnswer<Value>) -> Bool { lock.withLock { answer.number == state.list?.number } }
}
