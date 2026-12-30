import Foundation
import ProsperDCH

/// #2867: one sentence said to all sessions ("tell dobby to …", "what waits on me"), understood by fixed English forms.
/// Pure: the field's text and the sessions' names in, a meaning out. Nothing is sent, read or logged here. It never
/// guesses: two ways to read a sentence are a list to pick from, and a near name is only ever offered.
enum SessionTalkPhrase {

    /// What a session can be called: its dch name or its shown title.
    struct Name: Equatable, Sendable {
        let key: AgentSessionKey
        let name: String
        let title: String
        /// #3286: what its Mac is called, for "api on mini"; none for a session of this Mac.
        var macs: [String] = []
    }

    enum Question: Equatable, Sendable { case waiting, errors, finished, running }

    /// `all` stays a word here: which sessions can take a message is the plan's to say.
    enum Targets: Equatable, Sendable {
        case all
        case sessions([AgentSessionKey])   // as said, each once, never empty
    }

    enum Order: Equatable, Sendable {
        case message(Targets, words: String)   // the field's own bytes, first to last visible character
        case stop(Targets)
        case open(AgentSessionKey)
    }

    enum Meaning: Equatable, Sendable {
        case answer(Question)
        case order(Order)
        case pick([Order])   // two or more, each whole: what is done if the person picks that one
        case noSession(said: String, near: [AgentSessionKey])   // at most three near ones, the nearest first
        case notUnderstood
    }

    static func read(_ text: String, names: [Name]) -> Meaning {
        let sentence = Sentence(text)
        guard sentence.inkEnd > 0 else { return .answer(.waiting) }
        let words = sentence.words
        if words.count <= 5, let question = questions[words.map { contractions[$0.key] ?? $0.key }.joined(separator: " ")] {
            return .answer(question)
        }
        guard let verb = words.first, verb.loose else { return .notUnderstood }
        let form: Form
        switch verb.key {
        case "tell": form = .tell
        case "ask": form = .ask
        case "stop": form = .stop
        case "open", "show": form = .open
        default: return .notUnderstood
        }
        return Reader(sentence: sentence, form: form, names: names).meaning()
    }

    private static let questions: [String: Question] = [
        "what waits on me": .waiting, "what is waiting": .waiting, "who needs me": .waiting, "who waits": .waiting,
        "what failed": .errors, "any errors": .errors,
        "what is done": .finished, "who finished": .finished,
        "what is running": .running, "status": .running,
    ]
    private static let contractions = ["what's": "what is"]
    /// Never a session, whatever its title: such a session is reached by its other name.
    private static let everyone: Set<String> = ["all", "everyone"]
    private static let reserved: Set<String> = ["all", "everyone", "me"]

    private enum Form { case tell, ask, stop, open }

    // MARK: The words of a text

    /// A word as it is compared: lower case, without the punctuation around it. Spaces, "-" and "_" all part words.
    private struct Word {
        var key: String
        var start: Int      // UTF-8 offsets in the text, without the punctuation around the word
        var inkEnd: Int
        var end: Int        // with the punctuation behind it: what comes after "to" or "NAME:" starts here
        var loose: Bool     // not joined to a neighbour by "-" or "_": only such a "to" or "and" has its own meaning
        var comma: Bool
        var colon: Bool
    }

    private struct Sentence {
        let bytes: [UInt8]
        let words: [Word]
        let inkEnd: Int   // behind the last character that is no space; 0: there is none

        init(_ text: String) {
            let bytes = Array(text.utf8)
            var words: [Word] = [], inkEnd = 0
            var at = 0, core = -1, coreEnd = 0
            var comma = false, colon = false, joined = false, curly = false

            func close(joinedNext: Bool, end: Int) {
                defer { (core, comma, colon, curly, joined) = (-1, false, false, false, joinedNext) }
                guard core >= 0 else { return }
                // lowercased() asks no locale (Unicode's own table, as en_US_POSIX): a Turkish system changes nothing.
                var key = String(decoding: bytes[core..<coreEnd], as: UTF8.self).lowercased()
                if curly { key = String(key.map { $0 == "\u{2019}" || $0 == "\u{2018}" ? "'" : $0 }) }
                words.append(Word(key: key, start: core, inkEnd: coreEnd, end: end, loose: !joined && !joinedNext,
                                  comma: comma, colon: colon))
            }

            for scalar in text.unicodeScalars {
                let v = scalar.value
                let next = at + (v < 0x80 ? 1 : v < 0x800 ? 2 : v < 0x10000 ? 3 : 4)
                switch Self.kind(scalar) {
                case .space:
                    close(joinedNext: false, end: at)
                    at = next
                    continue
                case .dash:
                    close(joinedNext: true, end: at)
                case .colon:
                    if core >= 0 {
                        colon = true
                    } else if let last = words.indices.last {   // "dobby : …"
                        words[last].colon = true
                        words[last].end = next
                    }
                    close(joinedNext: false, end: next)
                case .edge:
                    if v == 0x2C {
                        if core >= 0 { comma = true } else if let last = words.indices.last { words[last].comma = true }
                    }
                    if v == 0x2019 || v == 0x2018 { curly = true }
                case .letter:
                    if core < 0 { core = at }
                    coreEnd = next
                    comma = false
                }
                at = next
                inkEnd = next
            }
            close(joinedNext: false, end: at)
            (self.bytes, self.words, self.inkEnd) = (bytes, words, inkEnd)
        }

        private enum Kind { case space, dash, colon, edge, letter }

        private static func kind(_ scalar: Unicode.Scalar) -> Kind {
            let v = scalar.value
            if v < 0x80 {
                if v >= 0x61, v <= 0x7A { return .letter }
                switch v {
                case 0x20, 0x09...0x0D: return .space
                case 0x2D, 0x5F: return .dash
                case 0x3A: return .colon
                case 0x21, 0x22, 0x27, 0x2C, 0x2E, 0x3B, 0x3F: return .edge   // ! " ' , . ; ?
                default: return .letter
                }
            }
            switch v {
            case 0x2018...0x201F, 0x2026, 0xAB, 0xBB: return .edge                       // curly quotes, …, « »
            case 0x200E, 0x200F, 0x061C, 0x202A...0x202E, 0x2066...0x2069: return .edge  // marks of text direction
            default: return scalar.properties.isWhitespace ? .space : .letter
            }
        }

        /// The text from an offset to its last visible character, without the spaces in front.
        func tail(from offset: Int) -> String {
            guard offset < inkEnd else { return "" }
            let tail = String(decoding: bytes[offset..<inkEnd], as: UTF8.self)
            return String(tail.unicodeScalars.drop { $0.properties.isWhitespace })
        }
    }

    // MARK: Who is meant

    private struct Reader {
        let sentence: Sentence
        let form: Form
        let names: [Name]
        private var words: [Word] { sentence.words }

        /// A session under one of its names, as words.
        private struct Known { let keys: [String]; let who: Int }

        /// One way to cut the sentence. `who` nil: all.
        private struct Cut: Hashable {
            var who: [Int]?
            var rest: Int      // the first word behind the names
            var offset: Int    // where the message's own text starts
        }

        /// The most names looked at for one sentence, in every reading of it. A person's never comes near it; one made to have thousands of
        /// readings ends as not understood, not as a slow launcher or half a list.
        private static let budget = 3_000

        init(sentence: Sentence, form: Form, names: [Name]) {
            (self.sentence, self.form, self.names) = (sentence, form, names)
        }

        func meaning() -> Meaning {
            let known = knownNames()
            var byFirst: [String: [Known]] = [:]
            for one in known { byFirst[one.keys[0], default: []].append(one) }   // knownNames gives no empty one

            let words = self.words
            var cuts: [Cut] = [], seen = Set<Cut>()
            var steps = 0
            var lastSlot = 1        // the last place a name was looked for: where an unknown one stands
            var halfSaid = false    // names, then nothing to do: "tell dobby to"
            var slots: [(at: Int, who: [Int])] = [(1, [])]   // where a name can start, and those before it

            func finish(_ who: [Int]?, rest: Int, offset: Int) {
                if form == .tell || form == .ask, offset >= sentence.inkEnd { halfSaid = true; return }
                steps += who?.count ?? 0
                var once = Set<Int>()
                let cut = Cut(who: who.map { $0.filter { once.insert($0).inserted } }, rest: rest, offset: offset)
                // The same sessions in another order are the same reading.
                if seen.insert(Cut(who: cut.who?.sorted(), rest: rest, offset: offset)).inserted { cuts.append(cut) }
            }
            /// The sentence behind a name that ends before word `next`.
            func after(_ next: Int, _ who: [Int]?) {
                switch form {
                case .stop, .open:
                    if next == words.count { finish(who, rest: next, offset: sentence.inkEnd) }
                case .tell, .ask:
                    if form == .tell, words[next - 1].colon { finish(who, rest: next, offset: words[next - 1].end) }
                    if next < words.count, isWord("to", next) { finish(who, rest: next + 1, offset: words[next].end) }
                }
                guard let who, form != .open, next < words.count else { return }
                if isWord("and", next) {
                    slots.append((next + 1, who))
                } else if words[next - 1].comma {
                    slots.append((next, who))
                }
            }

            while let (slot, who) = slots.popLast() {
                lastSlot = max(lastSlot, slot)
                guard slot < words.count else { continue }
                if who.isEmpty, form != .open, everyone.contains(words[slot].key), words[slot].loose { after(slot + 1, nil) }
                for one in byFirst[words[slot].key] ?? [] {
                    steps += 1
                    guard steps <= Self.budget else { return .notUnderstood }
                    let next = slot + one.keys.count
                    guard next <= words.count, one.keys.indices.allSatisfy({ one.keys[$0] == words[slot + $0].key }) else { continue }
                    after(next, who + [one.who])
                }
            }

            cuts.sort { a, b in   // all first, then in the order of the sessions
                let x = a.who ?? [], y = b.who ?? []
                return x == y ? a.offset < b.offset : x.lexicographicallyPrecedes(y)
            }
            let orders = cuts.compactMap(order)
            if let only = orders.first { return orders.count == 1 ? .order(only) : .pick(orders) }
            guard !halfSaid, let said = unknown(at: lastSlot) else { return .notUnderstood }
            return .noSession(said: String(decoding: sentence.bytes[words[said.lowerBound].start..<words[said.upperBound].inkEnd],
                                           as: UTF8.self),
                              near: near(said.map { words[$0].key }.joined(separator: " "), known))
        }

        private func isWord(_ key: String, _ at: Int) -> Bool { words[at].loose && words[at].key == key }

        private func order(_ cut: Cut) -> Order? {
            let targets: Targets = cut.who.map { .sessions($0.map { names[$0].key }) } ?? .all
            switch form {
            case .stop: return .stop(targets)
            case .open: return cut.who?.first.map { .open(names[$0].key) }
            case .tell, .ask:
                // "stop" only when it is the whole order: "stop the server" is a message.
                if cut.rest == words.count - 1, isWord("stop", cut.rest) { return .stop(targets) }
                return .message(targets, words: sentence.tail(from: cut.offset))
            }
        }

        private func knownNames() -> [Known] {
            var known: [Known] = []
            known.reserveCapacity(names.count * 2)
            for (who, one) in names.enumerated() {
                let name = Sentence(one.name).words.map(\.key)
                let title = one.title == one.name ? name : Sentence(one.title).words.map(\.key)
                for keys in title == name ? [name] : [name, title] where !keys.isEmpty {
                    if keys.count == 1, reserved.contains(keys[0]) { continue }
                    known.append(Known(keys: keys, who: who))
                    for mac in one.macs {
                        let its = Sentence(mac).words.map(\.key)
                        if !its.isEmpty { known.append(Known(keys: keys + ["on"] + its, who: who)) }
                    }
                }
            }
            return known
        }

        // MARK: A name nobody has

        /// The words of the name that starts at `slot` and is no session's; nil when the sentence has no such name:
        /// nothing there, a reserved word, or a message with no "to" behind it.
        private func unknown(at slot: Int) -> ClosedRange<Int>? {
            let words = self.words
            var last: Int?, ended = false, cut = form == .stop || form == .open
            for at in slot..<max(slot, words.count) {
                if form == .tell || form == .ask, isWord("to", at) { cut = true; break }
                if form != .open, isWord("and", at) || (at > slot && words[at - 1].comma) { ended = true }
                if !ended { last = at }
                if form == .tell, words[at].colon { cut = true; break }
            }
            guard cut, let last else { return nil }
            if last == slot, reserved.contains(words[slot].key) { return nil }
            return slot...last
        }

        private func near(_ said: String, _ known: [Known]) -> [AgentSessionKey] {
            let distance = EditDistance(said)
            var best: [Int: Int] = [:]
            for one in known {
                let name = one.keys.joined(separator: " ")
                let score: Int
                if name.hasPrefix(said + " ") || name.hasSuffix(" " + said) || said.hasPrefix(name + " ") || said.hasSuffix(" " + name) {
                    score = 1   // "qa" for "dobby qa", "the server" for "server"
                } else if let edits = distance.to(name) {
                    score = edits
                } else {
                    continue
                }
                best[one.who] = min(best[one.who] ?? score, score)
            }
            return best.sorted { ($0.value, $0.key) < ($1.value, $1.key) }.prefix(3).map { names[$0.key].key }
        }
    }

    /// Edits between one short text and many, in one pass over each (Myers 1999, a column of the table as bits), so 200
    /// titles cost well under a millisecond. Bytes, not characters: it only orders what is offered.
    private struct EditDistance {
        private var places = [UInt64](repeating: 0, count: 256)
        private let count: Int

        init(_ text: String) {
            let bytes = Array(text.utf8)
            count = bytes.count
            guard count <= 64 else { return }
            for (i, byte) in bytes.enumerated() { places[Int(byte)] |= 1 << UInt64(i) }
        }

        /// nil: too far to be a slip of the ear (over a third of the shorter one), or too long to be a name said.
        func to(_ other: String) -> Int? {
            let length = other.utf8.count
            guard count > 0, count <= 64 else { return nil }
            let most = max(1, (min(count, length) + 1) / 3)
            guard abs(length - count) <= most else { return nil }
            var up = ~UInt64(0), down = UInt64(0), edits = count
            let bottom = UInt64(1) << UInt64(count - 1)
            for byte in other.utf8 {
                let same = places[Int(byte)]
                let across = (((same & up) &+ up) ^ up) | same | down
                var right = down | ~(across | up)
                var left = up & across
                if right & bottom != 0 { edits += 1 }
                if left & bottom != 0 { edits -= 1 }
                right = (right << 1) | 1
                left <<= 1
                up = left | ~((same | down) | right)
                down = right & (same | down)
            }
            return edits <= most ? edits : nil
        }
    }
}
