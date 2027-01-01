import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3514: what counts as a text in the memory of a program, and the look through all of it. Nothing here opens a program.
final class ProcessMemoryTextFinderTests: XCTestCase {
    private struct Hit: Equatable { let at: Int, length: Int, form: TextForm }
    private static let base: UInt64 = 0x10000

    private func wide(_ text: String) -> [UInt8] { text.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] } }

    /// `cut`: the bytes come in parts of so many.
    private func find(_ bytes: [UInt8], at base: UInt64 = base, least: Int = 5, typed: String = "", limits: MemoryTextsLimits = .init(), cut: Int = .max) -> [Hit] {
        finder(bytes, at: base, least: least, typed: typed, limits: limits, cut: cut).places.map { Hit(at: Int($0.address - base), length: Int($0.length), form: $0.form) }
    }
    private func finder(_ bytes: [UInt8], at base: UInt64 = base, least: Int = 5, typed: String = "", limits: MemoryTextsLimits = .init(), cut: Int = .max) -> MemoryTextFinder {
        var finder = MemoryTextFinder(least: least, typed: typed, limits: limits)
        bytes.withUnsafeBytes { all in
            var at = 0
            while at < all.count {
                let count = min(cut, all.count - at)
                if !finder.take(UnsafeRawBufferPointer(rebasing: all[at..<at + count]), at: base + UInt64(at), isWanted: { true }) { break }
                at += count
            }
        }
        finder.end()
        return finder
    }

    // MARK: the rule

    func testBothReadingsAreFoundAndNoPlaceTwice() {
        let plain = Array("Hello world".utf8), other = wide("Здравей")
        XCTAssertEqual(find([0, 0] + plain + [0] + other + [0, 0]), [Hit(at: 2, length: 11, form: .utf8), Hit(at: 14, length: 14, form: .utf16)])
        // Each pair of these is a letter of UTF-16, with a zero behind them: still one text of one byte each.
        XCTAssertEqual(find(Array("Hello worlds".utf8) + [0, 0]), [Hit(at: 0, length: 12, form: .utf8)])
        let cyrillic = Array("Здравей, свят".utf8)
        XCTAssertEqual(find(cyrillic + [0, 0, 0]), [Hit(at: 0, length: cyrillic.count, form: .utf8)])
        // A table of short words is none in either reading.
        XCTAssertEqual(find((0..<40).flatMap { _ in Array("abc".utf8) + [0] }), [])
        // A table of names stands there as its names.
        XCTAssertEqual(find((0..<3).flatMap { _ in Array("abcdefgh".utf8) + [0] }).map(\.form), [.utf8, .utf8, .utf8])
        // Chinese in UTF-16 has stretches that look like ASCII: they are not texts of their own.
        let chinese = wide(String(repeating: "中文信息处理系统", count: 4) + "乎久也习乡" + String(repeating: "中文信息处理系统", count: 2))
        XCTAssertEqual(find([0, 0] + chinese + [0, 0]), [Hit(at: 2, length: chinese.count, form: .utf16)])
        XCTAssertEqual(find([0] + wide("Hello")), [], "only at even addresses")
        // Names with one or two zeros behind them: with their zeros they would be letters of UTF-16, one after the other.
        for zeros in [1, 2, 3] {
            let names = ["first", "second", "thirds", "another"], bytes: [UInt8] = names.flatMap { (name: String) -> [UInt8] in Array(name.utf8) + [UInt8](repeating: 0, count: zeros) }
            XCTAssertEqual(find(bytes).map(\.length), names.map(\.utf8.count), "\(zeros)")
            XCTAssertEqual(Set(find(bytes).map(\.form)), [.utf8], "\(zeros)")
        }
        // And the other way round: UTF-16 right behind the zero of a name.
        XCTAssertEqual(find(Array("first".utf8) + [0] + wide("Здравей") + [0, 0]), [Hit(at: 0, length: 5, form: .utf8), Hit(at: 6, length: 14, form: .utf16)])
    }

    /// Random bytes with texts in them: whatever is found, no byte is in two, they come in order, and parts of any size change nothing.
    func testWhateverComesNoByteIsInTwoTexts() {
        var random = SystemRandomNumberGenerator()
        for round in 0..<30 {
            var bytes: [UInt8] = []
            while bytes.count < 6000 {
                switch Int.random(in: 0..<5, using: &random) {
                case 0: bytes += (0..<Int.random(in: 1..<40)).map { _ in UInt8.random(in: 0...255) }
                case 1: bytes += wide(String("Привет 中文信息处理系统 Hello".shuffled().prefix(Int.random(in: 1..<20))))
                case 2: bytes += Array(String("Привет 中文信息 Hello, e\u{301}".shuffled().prefix(Int.random(in: 1..<20))).utf8)
                case 3: bytes += [0, 0, 0]
                default: bytes += (0..<Int.random(in: 1..<30)).map { _ in UInt8.random(in: 0x30...0x7A) }
                }
            }
            let all = find(bytes)
            for (one, next) in zip(all, all.dropFirst()) { XCTAssertLessThanOrEqual(one.at + one.length, next.at, "round \(round)") }
            for cut in [1, 7, 4096] { XCTAssertEqual(find(bytes, cut: cut), all, "round \(round), \(cut)") }
            XCTAssertFalse(all.isEmpty)
        }
    }

    func testWhatIsTooShortOrHasNoLetterIsNone() {
        func one(_ text: String, least: Int = 5) -> [Int] {
            let narrow = find([0, 0] + Array(text.utf8) + [0, 0], least: least), both = find([0, 0] + wide(text) + [0, 0], least: least)
            XCTAssertEqual(narrow.count, both.count, text)
            return narrow.map(\.length)
        }
        XCTAssertEqual(one("abcd"), [])
        XCTAssertEqual(one("abcd", least: 4), [4])
        XCTAssertEqual(one("abcde"), [5])
        for none in ["aaaaaaaa", "--------", " .,;-!? ", "\t\n \t\n ", "éééééé"] { XCTAssertEqual(one(none), [], none) }
        XCTAssertEqual(one("a-------"), [8])
        XCTAssertEqual(one("line 1\r\n\tline 2"), [15])
        XCTAssertEqual(one("(1) $5 \u{2192} 7 \u{20AC}!"), ["(1) $5 \u{2192} 7 \u{20AC}!".utf8.count])
        XCTAssertEqual(one("abc\u{7}de"), [], "a control character ends it")
        XCTAssertEqual(one("ab\u{FFFD}cde"), [])
    }

    func testBrokenBytesEndATextAndAreNotInIt() {
        let plain = Array("Hello".utf8)
        for broken in [[0xFF], [0xC3], [0xC0, 0x80], [0xED, 0xA0, 0x80], [0xE2, 0x82], [0xF5, 0x80, 0x80, 0x80], [0xF4, 0x90, 0x80, 0x80], [0xF0, 0x80, 0x80, 0x80], [0xE0, 0x80, 0x80], [0x80]] as [[UInt8]] {
            XCTAssertEqual(find(plain + broken + plain), [Hit(at: 0, length: 5, form: .utf8), Hit(at: 5 + broken.count, length: 5, form: .utf8)], "\(broken)")
        }
        let other = wide("Hello")
        for half in [[0x00, 0xD8], [0x00, 0xDC], [0x3D, 0xD8, 0x3D, 0xD8]] as [[UInt8]] {
            XCTAssertEqual(find(other + half + other), [Hit(at: 0, length: 10, form: .utf16), Hit(at: 10 + half.count, length: 10, form: .utf16)], "\(half)")
        }
        XCTAssertEqual(find(Array("Hell\u{1F600}".utf8)).map(\.length), [8])
        XCTAssertEqual(find(wide("Hell\u{1F600}")).map(\.length), [12])
    }

    /// #3530: the run of UTF-16 that is open at the end of the text began further behind its start than a text is kept long.
    func testATextLongerThanIsKeptIsWeighedWithItsTrueEnd() {
        // These two are no character of UTF-16, so its run begins anew behind them. The control character is no zero: both readings wait.
        let text = Array((String(repeating: "Здравей", count: 2) + "\r\r" + String(repeating: "свят", count: 20)).utf8), bytes = text + [7, 0] + Array("Hello".utf8) + [0]
        let hello = Hit(at: text.count + 2, length: 5, form: .utf8)
        XCTAssertEqual(find(bytes), [Hit(at: 0, length: text.count, form: .utf8), hello])
        XCTAssertEqual(find(bytes, limits: .init(longest: 8)), [Hit(at: 0, length: 8, form: .utf8), hello])
        XCTAssertEqual(find(wide("Здравей") + [0, 0], limits: .init(longest: 7)), [Hit(at: 0, length: 6, form: .utf16)], "whole units")
    }

    func testAnAccentBelongsToTheTextButBeginsNone() {
        let text = "Cafe\u{301}s"
        XCTAssertEqual(find(Array(text.utf8)).map(\.length), [7])
        XCTAssertEqual(find([0xCC, 0x81] + Array(text.utf8)), [Hit(at: 2, length: 7, form: .utf8)])
        XCTAssertEqual(find(wide("\u{301}" + text) + [0, 0]), [Hit(at: 2, length: 12, form: .utf16)])
    }

    // MARK: the filter

    func testTheFilterLooksAtTheWholeTextWithoutCase() {
        let long = "Begin " + String(repeating: "x1", count: 6000) + " Needle " + String(repeating: "y2", count: 3000)
        var bytes = Array(long.utf8)
        bytes += [0, 0]
        bytes += Array("other".utf8) + [0]
        bytes += wide("a NEEDLE") + [0, 0]
        XCTAssertEqual(find(bytes, typed: "nEEdle").map(\.length), [long.utf8.count, 16])
        XCTAssertEqual(find(bytes, typed: "Needles"), [])
        XCTAssertEqual(find(bytes, typed: "").count, 3)
        // Over the border of two parts of a long text, wherever it lies.
        for before in 4080...4100 {
            XCTAssertEqual(find(Array((String(repeating: "ab", count: before / 2) + "Ключ" + String(repeating: "cd", count: 900)).utf8), typed: "кЛЮЧ").count, 1, "\(before)")
        }
        XCTAssertEqual(find(wide("Крепост") + [0, 0], typed: "РЕПО").count, 1)
        XCTAssertEqual(find(wide("Крепост") + [0, 0], typed: "REPO").count, 0)
        // What does not fit the filter still covers its bytes.
        XCTAssertEqual(find(Array("Hello worlds".utf8) + [0, 0], typed: "zzz"), [])
    }

    // MARK: limits, and the end of what is wanted

    func testAtALimitItKeepsWhatItHasAndSaysWhich() {
        let bytes: [UInt8] = (0..<10).flatMap { (n: Int) -> [UInt8] in Array("text \(n)".utf8) + [0] }, stride = MemoryLayout<MemoryTextFinder.Place>.stride
        XCTAssertLessThanOrEqual(stride * MemoryTextsLimits.mostTexts, MemoryTextsLimits.mostBytes)
        for (limits, count, full) in [(MemoryTextsLimits(texts: 3), 3, .texts), (MemoryTextsLimits(bytes: 4 * stride + 1), 4, .bytes), (MemoryTextsLimits(texts: 10), 10, nil)] as [(MemoryTextsLimits, Int, MemoryTextsFound.End?)] {
            let finder = finder(bytes, limits: limits)
            XCTAssertEqual(finder.places.count, count)
            XCTAssertEqual(finder.full, full)
            XCTAssertEqual(finder.places.first?.address, Self.base)
        }
    }

    func testItAsksWithinAPieceWhetherItIsStillWanted() {
        var finder = MemoryTextFinder(least: 5, typed: ""), looks = 0
        let bytes: [UInt8] = (0..<20_000).flatMap { (_: Int) -> [UInt8] in Array("some text".utf8) + [0] }
        let isWhole = bytes.withUnsafeBytes { finder.take($0, at: 0, isWanted: { looks += 1; return looks < 3 }) }
        XCTAssertFalse(isWhole)
        XCTAssertEqual(looks, 3)
        XCTAssertEqual(finder.places.count, 2 * MemoryTextFinder.stretch / 10)
    }

    // MARK: what is shown

    func testALongTextIsShownUpToAWholeCharacter() throws {
        func shown(_ text: String, _ form: TextForm = .utf8) -> String? {
            let bytes = form == .utf8 ? Array(text.utf8) : wide(text), wanted = MemoryTextFinder.wanted(UInt32(bytes.count))
            return MemoryTextFinder.shown(Array(bytes.prefix(wanted)), form, isAll: wanted == bytes.count).map { form.text($0) }
        }
        XCTAssertEqual(shown("Hello"), "Hello")
        XCTAssertEqual(shown(String(repeating: "a", count: 3000)), String(repeating: "a", count: 1024))
        for front in 0..<4 {
            let text = String(repeating: "a", count: front) + String(repeating: "\u{1F600}", count: 400)
            XCTAssertEqual(shown(text), String(text.prefix(front + (1024 - front) / 4)))
            XCTAssertEqual(shown(text, .utf16), String(text.prefix(front + (1024 - 2 * front) / 4)))
        }
        // The accent would be over the end, so its letter is left out too.
        XCTAssertEqual(shown(String(repeating: "a", count: 1022) + "e\u{301}" + String(repeating: "b", count: 500)), String(repeating: "a", count: 1022))
        let tower = try XCTUnwrap(shown("e" + String(repeating: "\u{301}", count: 2000)))
        XCTAssertEqual(tower.utf8.count, 1023)
        for changed in [[0x48, 0, 0x6C, 0x6C, 0x6F], [0x48, 0xFF, 0x6C, 0x6C, 0x6F], [0, 0, 0, 0, 0], [0x48, 0x65, 0x6C, 0x6C, 0xC3]] as [[UInt8]] {
            XCTAssertTrue(MemoryTextFinder.shown(changed, .utf8, isAll: true) == nil, "\(changed)")
        }
        XCTAssertTrue(MemoryTextFinder.shown([0x48, 0, 0, 0xD8], .utf16, isAll: true) == nil)
    }

    // MARK: a whole program

    private func job(_ target: FakeTarget, _ wish: MemoryTextsWish = MemoryTextsWish(number: 7), limits: MemoryTextsLimits = .init(), isWhole: Bool = true) -> MemoryTextsJob {
        MemoryTextsJob(MemoryTextsJob.Source(memory: target, map: { _ throws(ReadFault) in
            MachMap(regions: try target.regions().map { MachRegion(memory: $0, protection: 3, tag: 1) }, isWhole: isWhole)
        }), wish, limits: limits)
    }
    private func found(_ job: MemoryTextsJob) throws -> (places: [MemoryTextFinder.Place], news: MemoryTextsFound) {
        guard case .found(let held, let news) = job.run() else { throw XCTSkip("no list") }
        return (held.places, news)
    }

    func testTextsOverABorderOfPiecesAndAtBothEndsOfARegion() throws {
        let piece = UInt64(MemoryTextsJob.piece), target = FakeTarget([(0x10000, [UInt8](repeating: 0, count: Int(piece) * 2)), (0x10000 + 2 * piece, [UInt8](repeating: 0, count: 0x4000)), (1 << 40, [UInt8](repeating: 0, count: 0x4000))])
        var wanted: [UInt64: Int] = [:]
        func put(_ bytes: [UInt8], _ at: UInt64) {
            for (offset, byte) in bytes.enumerated() { target.put(byte, at: at + UInt64(offset)) }
            wanted[at] = bytes.count
        }
        put(Array("first".utf8), 0x10000)
        put(Array("over the börder".utf8), 0x10000 + piece - 11)
        put(wide("two regions"), 0x10000 + 2 * piece - 8)
        put(wide("ended"), 0x10000 + 2 * piece + 0x4000 - 10)
        put(Array("alone".utf8), 1 << 40)
        put(Array("the end".utf8), 1 << 40 + 0x4000 - 7)
        let (places, news) = try found(job(target))
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: places.map { ($0.address, Int($0.length)) }), wanted)
        XCTAssertEqual(news, MemoryTextsFound(number: 7, count: UInt64(wanted.count), end: .done))
    }

    func testAPageThatCannotBeReadEndsATextAndIsSaid() throws {
        let target = FakeTarget(pages: 4)
        for page in 0..<4 as Range<UInt64> {
            for (offset, byte) in "Hello".utf8.enumerated() { target.put(byte, at: 0x10000 + (page + 1) * 0x4000 - 5 + UInt64(offset)) }
        }
        target.spoil(page: 0x14000)
        for isShort in [false, true] {
            target.isShort = isShort
            let (places, news) = try found(job(target))
            XCTAssertEqual(places.map(\.address), [0x13FFB, 0x1BFFB, 0x1FFFB])
            XCTAssertEqual(news, MemoryTextsFound(number: 7, count: 3, end: .done, notRead: 0x4000))
        }
        XCTAssertEqual(news(.done, 3, notRead: 0x4000).words(locale: Locale(identifier: "en_US")), "16 kB could not be read, so texts can be missing.")
    }

    private func news(_ end: MemoryTextsFound.End, _ count: UInt64, notRead: UInt64 = 0) -> MemoryTextsFound { MemoryTextsFound(number: 1, count: count, end: end, notRead: notRead) }

    func testCancelLimitsAndTheEndOfTheProgram() throws {
        func full() -> FakeTarget { FakeTarget([(0x10000, (0..<(3 * MemoryTextsJob.piece / 8)).flatMap { _ in Array("letters".utf8) + [0] })]) }
        let target = full(), cancelled = job(target)
        target.onRead = { if $0 == 2 { cancelled.cancel() } }
        let (places, news) = try found(cancelled)
        XCTAssertEqual(places.count, MemoryTextsJob.piece / 8, "what was found until then stays")
        XCTAssertEqual(news.end, .cancelled)
        XCTAssertEqual(target.reads, 2)
        // In the last piece too: all was read, and not all looked at.
        let last = full(), inLast = job(last)
        last.onRead = { if $0 == 3 { inLast.cancel() } }
        XCTAssertEqual(try found(inLast).news.end, .cancelled)
        let limited = try found(job(target, limits: MemoryTextsLimits(texts: 10)))
        XCTAssertEqual(limited.news, MemoryTextsFound(number: 7, count: 10, end: .texts))
        XCTAssertEqual(target.reads, 3, "nothing is read behind the limit")
        target.end()
        guard case .gone = job(target).run() else { return XCTFail("gone") }
        let later = full()
        later.onRead = { [weak later] in if $0 == 2 { later?.end() } }
        guard case .gone = job(later).run() else { return XCTFail("gone meanwhile") }
        guard case .stopped(.nothingToRead) = job(FakeTarget([])).run(), case .stopped(.unreadable) = job(FakeTarget([]), isWhole: false).run() else { return XCTFail("nothing") }
    }

    func testEveryEndHasItsOwnWords() {
        let locale = Locale(identifier: "en_US")
        XCTAssertTrue(news(.done, 5).words(locale: locale) == nil)
        var all = [MemoryTextsFound.End.cancelled, .texts, .bytes].compactMap { news($0, 1_000_000).words(locale: locale) } + MemoryTextsStop.allCases.map(\.words)
        all += [MemoryNo.textsRun, .textsGone, .badTexts].compactMap(\.words)
        XCTAssertEqual(Set(all).count, 8)
        XCTAssertTrue(all.allSatisfy { $0.hasSuffix(".") })
        XCTAssertTrue(all[1].contains("1,000,000"))
        XCTAssertTrue(all[2].contains("64 MB"))
    }

    func testThePagesOfTheWishAreThoseOfASearch() {
        XCTAssertEqual(MemoryTextsWish(number: 1).filter, .usual)
        XCTAssertEqual(MemoryTextsWish.pages(readOnlyToo: false), .usual)
        var both = RegionFilter.usual
        both.writable = .either
        XCTAssertEqual(MemoryTextsWish.pages(readOnlyToo: true), both)
        for (wish, isRight) in [(MemoryTextsWish(number: 1), true), (.init(number: 0), false), (.init(number: 1, least: 2), false), (.init(number: 1, least: 3), true), (.init(number: 1, least: 64), true), (.init(number: 1, least: 65), false),
                                (.init(number: 1, typed: String(repeating: "\u{1F600}", count: 64)), true), (.init(number: 1, typed: String(repeating: "a", count: 65)), false)] { XCTAssertEqual(wish.makesSense, isRight, "\(wish)") }
    }

    /// Says how long it takes; no time turns it red. With PROSPER_HEAVY_TESTS=1 it is 256 MB.
    func testTheSpeedOfMadeUpMemory() {
        let size = (ProcessInfo.processInfo.environment["PROSPER_HEAVY_TESTS"] == "1" ? 256 : 16) << 20
        // A quarter texts, a quarter numbers, half empty.
        var part: [UInt8] = (0..<1024).flatMap { (n: Int) -> [UInt8] in Array("Name of a thing \(n % 10)".utf8) + [UInt8](repeating: 0, count: 7) }
        part += (0..<3072).flatMap { (n: Int) -> [UInt8] in withUnsafeBytes(of: UInt64(n) &* 0x9E37_79B9_7F4A_7C15) { Array($0) } }
        part += [UInt8](repeating: 0, count: 49_152)
        var finder = MemoryTextFinder(least: 5, typed: ""), at = 0
        let from = DispatchTime.now().uptimeNanoseconds
        part.withUnsafeBytes { part in
            while at < size {
                _ = finder.take(part, at: UInt64(at), isWanted: { true })
                at += part.count
            }
        }
        print("#3514 speed: \(size >> 20) MB in \(Double(DispatchTime.now().uptimeNanoseconds - from) / 1e9) s, \(finder.places.count) texts")
        XCTAssertGreaterThan(finder.places.count, 1024)
    }
}
