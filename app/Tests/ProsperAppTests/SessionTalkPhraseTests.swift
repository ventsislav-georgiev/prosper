import Foundation
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2867: what a sentence said to all sessions means. Pure: no session, no dch, no window.
final class SessionTalkPhraseTests: XCTestCase {

    typealias Phrase = SessionTalkPhrase

    static func key(_ name: String) -> AgentSessionKey { AgentSessionKey(dir: "/tmp/dch-test", name: name) }
    static func one(_ name: String, _ title: String? = nil) -> Phrase.Name {
        Phrase.Name(key: key(name), name: name, title: title ?? name)
    }
    static let few = [one("n1", "dobby"), one("n2", "dobby qa"), one("api"), one("api-qa"), one("web", "The Web_Site")]

    func read(_ text: String, _ names: [Phrase.Name] = few) -> Phrase.Meaning { Phrase.read(text, names: names) }
    func message(_ keys: String..., words: String) -> Phrase.Order { .message(.sessions(keys.map(Self.key)), words: words) }
    func stop(_ keys: String...) -> Phrase.Order { .stop(.sessions(keys.map(Self.key))) }
    func open(_ key: String) -> Phrase.Order { .open(Self.key(key)) }
    func none(_ said: String, _ near: String...) -> Phrase.Meaning { .noSession(said: said, near: near.map(Self.key)) }

    func check(_ rows: [(String, Phrase.Meaning)], _ names: [Phrase.Name] = few, line: UInt = #line) {
        for (text, meaning) in rows { XCTAssertEqual(read(text, names), meaning, "\"\(text)\"", line: line) }
    }

    // MARK: The sentences

    func testQuestions() {
        check([
            ("", .answer(.waiting)), ("  \n\t\u{A0} ", .answer(.waiting)),
            ("what waits on me", .answer(.waiting)), ("What waits on me?", .answer(.waiting)),
            ("what's waiting", .answer(.waiting)), ("What\u{2019}s  waiting?", .answer(.waiting)),
            ("what is waiting", .answer(.waiting)), ("who needs me", .answer(.waiting)),
            ("what failed", .answer(.errors)), ("Any errors?", .answer(.errors)),
            ("what is done", .answer(.finished)), ("What\u{2019}s done?", .answer(.finished)), ("who finished", .answer(.finished)),
            ("what is running", .answer(.running)), ("\u{201C}Status.\u{201D}", .answer(.running)),
        ])
    }

    func testOrders() {
        check([
            ("tell dobby to run the tests", .order(message("n1", words: "run the tests"))),
            ("tell dobby: run the tests", .order(message("n1", words: "run the tests"))),
            ("tell dobby:run the tests", .order(message("n1", words: "run the tests"))),
            ("tell dobby : run the tests", .order(message("n1", words: "run the tests"))),
            ("ask dobby to run the tests", .order(message("n1", words: "run the tests"))),
            ("tell dobby and api to rest", .order(message("n1", "api", words: "rest"))),
            ("tell api, web and dobby to rest", .order(message("api", "web", "n1", words: "rest"))),
            ("tell dobby and dobby to rest", .order(message("n1", words: "rest"))),
            ("tell all to rest", .order(.message(.all, words: "rest"))),
            ("Tell everyone to rest", .order(.message(.all, words: "rest"))),
            ("tell all: rest", .order(.message(.all, words: "rest"))),
            ("stop dobby", .order(stop("n1"))), ("Stop dobby.", .order(stop("n1"))),
            ("stop dobby and api", .order(stop("n1", "api"))),
            ("tell dobby to stop", .order(stop("n1"))), ("tell dobby: stop", .order(stop("n1"))),
            ("stop all", .order(.stop(.all))), ("tell all to stop", .order(.stop(.all))),
            ("open dobby", .order(open("n1"))), ("Show dobby?", .order(open("n1"))),
        ])
    }

    func testStopIsAnOrderOnlyWhenItIsTheWholeOne() {
        check([
            ("tell dobby to stop the server", .order(message("n1", words: "stop the server"))),
            ("tell dobby to stop-start", .order(message("n1", words: "stop-start"))),
            ("tell dobby to please stop", .order(message("n1", words: "please stop"))),
            ("tell dobby to /stop", .order(message("n1", words: "/stop"))),
            ("tell dobby to interrupt", .order(message("n1", words: "interrupt"))),
            ("stop the server", none("the server")),
            ("interrupt dobby", .notUnderstood),
        ])
    }

    func testDictation() {
        check([
            ("Tell Dobby to stop.", .order(stop("n1"))),
            ("Tell dobby, to run the tests.", .order(message("n1", words: "run the tests."))),
            ("Tell \u{201C}Dobby\u{201D} to rest", .order(message("n1", words: "rest"))),
            ("Tell Dobby QA to rest", .order(message("n2", words: "rest"))),
            ("Tell api, and dobby, to rest", .order(message("api", "n1", words: "rest"))),
            ("  tell   dobby\u{A0}to\nrest  ", .order(message("n1", words: "rest"))),
        ])
    }

    func testNotUnderstood() {
        check([
            "tell", "stop", "open", "ask", "?", "approve", "yes", "allow it", "dobby", "tell dobby", "tell dobby run it",
            "tell dobby to", "Tell dobby to.", "tell dobby:", "tell to rest", "tell dobby and to rest", "tell dolby",
            "ask dobby: run it", "tell me to rest", "tell all and dobby to rest", "tell dobby and me to rest", "stop me",
            "open all", "open everyone", "show me", "tell-dobby to rest", "please tell dobby to rest", "what failed today",
        ].map { ($0, Phrase.Meaning.notUnderstood) })
    }

    // MARK: The words go out as they stand

    func testWordsAreTheFieldsOwnBytes() {
        // Two spellings of é, a curly quote, a double space, an emoji of several scalars, a line break, a CRLF.
        let words = "say \u{201C}it\u{2019}s  done\u{201D},\n\te\u{301} \u{E9} \u{1F469}\u{200D}\u{1F4BB}\r\n- TO  Stop\u{2026}"
        for (text, wanted) in [("tell dobby to \(words)", words), ("tell dobby:\n\(words) \n", words),
                               ("tell all to   - a-b", "- a-b"), ("tell dobby to \u{2018}x\u{2019}", "\u{2018}x\u{2019}")] {
            guard case .order(.message(_, let got)) = read(text) else { XCTFail("no message: \(text)"); continue }
            // == on strings takes both spellings of é for one: the bytes are what counts.
            XCTAssertEqual(Array(got.utf8), Array(wanted.utf8), text)
        }
    }

    // MARK: Names

    func testNamesMatchWithoutCaseOrSeparators() {
        check([
            ("open n1", .order(open("n1"))), ("open N1", .order(open("n1"))),
            ("open api qa", .order(open("api-qa"))), ("open API_QA", .order(open("api-qa"))), ("open api - qa", .order(open("api-qa"))),
            ("open api", .order(open("api"))), ("open the web site", .order(open("web"))),
            ("open dobbyqa", none("dobbyqa", "n2", "n1")),
        ])
        check([("open cafe\u{301}", .order(open("n1")))], [Self.one("n1", "Caf\u{E9}")])
        check([("open n1", .order(open("n1")))], [Self.one("n1", " ?! ")])
    }

    func testNamesWithToAndAll() {
        let names = [Self.one("a", "how to guide"), Self.one("b", "salt and pepper"), Self.one("c", "all hands"), Self.one("d", "to-do")]
        check([
            ("tell how to guide to rest", .order(message("a", words: "rest"))),
            ("tell salt and pepper to rest", .order(message("b", words: "rest"))),
            ("tell salt and pepper and how to guide to rest", .order(message("b", "a", words: "rest"))),
            ("tell all hands to rest", .order(message("c", words: "rest"))),
            ("tell to-do to rest", .order(message("d", words: "rest"))),
            ("stop salt and pepper", .order(stop("b"))), ("open salt and pepper", .order(open("b"))),
        ], names)
        // A "to" or "and" joined to a neighbour is part of a name, never the sentence's.
        check([("tell api-to rest", .notUnderstood), ("stop api-and-web", none("api-and-web", "api", "web"))],
              [Self.one("api"), Self.one("web")])
    }

    func testReservedWordsAreNoSession() {
        let names = [Self.one("n1", "all"), Self.one("n2", "Everyone"), Self.one("n3", "me")]
        check([
            ("tell all to rest", .order(.message(.all, words: "rest"))), ("stop everyone", .order(.stop(.all))),
            ("tell me to rest", .notUnderstood), ("open all", .notUnderstood),
            ("open n1", .order(open("n1"))), ("stop n3", .order(stop("n3"))),
        ], names)
    }

    func testRightToLeftName() {
        let names = [Self.one("n1", "\u{5E9}\u{5DC}\u{5D5}\u{5DD} qa"), Self.one("n2", "\u{645}\u{631}\u{62D}\u{628}\u{627}")]
        check([
            ("tell \u{5E9}\u{5DC}\u{5D5}\u{5DD} QA to rest", .order(message("n1", words: "rest"))),
            ("tell \u{2067}\u{645}\u{631}\u{62D}\u{628}\u{627}\u{2069} to rest", .order(message("n2", words: "rest"))),
            ("open \u{200F}\u{645}\u{631}\u{62D}\u{628}\u{627}\u{200F}", .order(open("n2"))),
        ], names)
    }

    func testATurkishSystemChangesNothing() {
        // What the row is about: with Turkish rules "INBOX" is no "inbox".
        XCTAssertNotEqual("INBOX".lowercased(with: Locale(identifier: "tr_TR")), "inbox")
        check([
            ("TELL INBOX TO WAIT IN LINE", .order(message("n1", words: "WAIT IN LINE"))),
            ("WHAT IS WAITING", .answer(.waiting)), ("open \u{131}nbox", none("\u{131}nbox", "n1")),
        ], [Self.one("n1", "inbox")])
    }

    // MARK: Two ways to read it

    func testTwoSessionsOfOneTitleAreAPick() {
        let names = [Self.one("n1", "dobby"), Self.one("n2", "Dobby"), Self.one("api")]
        check([
            ("tell dobby to rest", .pick([message("n1", words: "rest"), message("n2", words: "rest")])),
            ("stop dobby", .pick([stop("n1"), stop("n2")])),
            ("open dobby", .pick([open("n1"), open("n2")])),
            ("tell api and dobby to rest", .pick([message("api", "n1", words: "rest"), message("api", "n2", words: "rest")])),
            ("tell n2 to rest", .order(message("n2", words: "rest"))),
        ], names)
        // The dch name of one is the title of another.
        check([("stop api", .pick([stop("api"), stop("n9")]))], [Self.one("api", "web"), Self.one("n9", "api")])
    }

    func testASentenceCutTwoWaysIsAPick() {
        check([("tell dobby to qa to deploy", .pick([message("a", words: "qa to deploy"), message("b", words: "deploy")]))],
              [Self.one("a", "dobby"), Self.one("b", "dobby to qa")])
        check([("stop salt and pepper", .pick([stop("a", "b"), stop("c")]))],
              [Self.one("a", "salt"), Self.one("b", "pepper"), Self.one("c", "salt and pepper")])
        check([("tell all to web to rest", .pick([.message(.all, words: "web to rest"), message("a", words: "rest")]))],
              [Self.one("a", "all to web")])
        // Stop for one reading, a message for the other.
        check([("tell api to web to stop", .pick([message("a", words: "web to stop"), stop("b")]))],
              [Self.one("a", "api"), Self.one("b", "api to web")])
        // One session, but two texts.
        check([("tell dobby: to rest", .pick([message("n1", words: "to rest"), message("n1", words: "rest")]))])
        check([("tell api: v2: rest", .pick([message("a", words: "v2: rest"), message("b", words: "rest")]))],
              [Self.one("a", "api"), Self.one("b", "api: v2")])
    }

    // MARK: Nobody has the name

    func testAnUnknownNameIsNeverTaken() {
        check([
            ("tell Dolby to rest", none("Dolby", "n1")), ("stop dolby.", none("dolby", "n1")), ("open dolby", none("dolby", "n1")),
            ("tell dolby: rest", none("dolby", "n1")),
            ("tell dobby and dolby to rest", none("dolby", "n1")), ("stop api, dolby, web", none("dolby", "n1")),
            ("tell dobby fix it to rest", none("dobby fix it", "n1")),
            ("open qa", none("qa", "n2", "api-qa")),
            ("open dobby and api", none("dobby and api", "n1", "api")),
            ("open zebra", none("zebra")),
        ])
        check([("open dobby", none("dobby"))], [])
    }

    func testAtMostThreeNearNamesTheNearestFirst() {
        let names = [Self.one("n1", "worker 11"), Self.one("n2", "worker 2"), Self.one("n3", "worker 3"), Self.one("n4", "worker 4")]
        check([("open worker 1", none("worker 1", "n1", "n2", "n3"))], names)
        check([("open abcdefgh", none("abcdefgh", "n2", "n1"))], [Self.one("n1", "abcdefxy"), Self.one("n2", "abcdefgx")])
        check([("open kitten", none("kitten"))], [Self.one("n1", "sitting")])          // three edits, two allowed
        check([("open abcdefgh", none("abcdefgh", "n1"))], [Self.one("n1", "abdefgxh")])   // one letter out, one in
    }

    // MARK: Limits

    func testASentenceWithThousandsOfReadingsEnds() {
        let names = [Self.one("n1", "a"), Self.one("n2", "a"), Self.one("n3", "a and a"), Self.one("n4", "a and a and a")]
        XCTAssertEqual(read("stop " + Array(repeating: "a", count: 600).joined(separator: " and "), names), .notUnderstood)
    }

    func testOddTextIsNoCrash() {
        let odd = ["\0", ":", "::", "- _ -", ",", "tell", " to ", " and ", "dobby", ":", "-", "\u{301}", "\u{200D}", "\u{2019}", "\r\n",
                   "\u{1F469}\u{200D}\u{1F4BB}", "stop", "\u{FEFF}", "\u{10FFFF}", "all", ", "]
        for verb in ["tell ", "stop ", "open "] {
            for a in odd { for b in odd { for c in odd { _ = read(verb + a + b + c) } } }
        }
        _ = read("open x", odd.map { Self.one("n", $0) })
    }

    func testFourThousandCharactersAndTwoHundredSessionsAreFast() {
        func long(_ head: String, _ piece: String) -> String {
            String((head + String(repeating: piece, count: 4_000 / piece.count + 1)).prefix(4_000))
        }
        let names = (0..<200).map { Self.one("claude-\($0)", "Fix the \($0) login and session page") }
        let same = (0..<200).map { Self.one("n\($0)", "claude") }
        let rows: [(String, String, [Phrase.Name])] = [
            ("a message", long("tell claude 7 to ", "say it to them and wait "), names),
            ("not latin", long("tell claude 7 to ", "\u{5E9}\u{5DC}\u{5D5}\u{5DD} "), names),
            ("a long unknown name", long("stop ", "word "), names),
            ("a near name", "open fix the 7 login and session pages", names),
            ("one title for all", long("tell claude to ", "do it "), same),
            ("many readings", long("stop claude", " and claude"), same),
        ]
        let clock = ContinuousClock()
        for (what, text, names) in rows {
            // The best of some runs: another program's load is not this code's time. It takes 1 to 3 ms here (Debug);
            // the limit leaves room for a slow CI runner and still catches a reading that grows with the square.
            let best = (0..<8).map { _ in clock.measure { _ = read(text, names) } }.min() ?? .zero
            print("SessionTalkPhrase \(what): \(best)")
            XCTAssertLessThan(best, .milliseconds(25), what)
        }
    }
}
