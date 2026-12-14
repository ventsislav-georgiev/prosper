import XCTest
@testable import ProsperCore

/// #2576 (Windows C4): the keyword merge, pure: the store's snippets (collection affixes, auto-expand), then the
/// phones' sets (newest first), then the Text Replacements. No store, no file, no pasteboard: every source is a value.
final class SnippetKeywordsTests: XCTestCase {
    private static let affixes: [String: (prefix: String, suffix: String)] = ["C": (prefix: ";;", suffix: "")]

    private func phone(_ entries: [(id: String, keyword: String?)]) -> PhoneKeywordSet {
        PhoneKeywordSet(entries: entries.map { PhoneKeywordSet.Entry(id: $0.id, keyword: $0.keyword) })
    }

    private func pairs(_ keywords: [(trigger: String, id: String)]) -> [String] {
        keywords.map { "\($0.trigger)=\($0.id)" }
    }

    // MARK: - Precedence

    func testStoreThenPhoneThenReplacements() {
        let hits = [SnippetHit(name: "Addr", keyword: "addr", text: "mac addr"),
                    SnippetHit(name: "Pref", keyword: "pp", text: "mac pp", collection: "C")]
        let phones = [phone([(id: "p-addr", keyword: "addr"), (id: "p-bb", keyword: "bb"), (id: "p-pp", keyword: ";;pp")])]
        let reps = ["addr": "rep addr", "bb": "rep bb", ";;pp": "rep pp", "omw": "On my way"]
        let keywords = SnippetKeywords.effectiveKeywords(hits, collections: Self.affixes, phone: phones,
                                                         replacements: reps)
        XCTAssertEqual(pairs(keywords), ["addr=Addr", ";;pp=Pref", "bb=p-bb", "omw=" + TextReplacements.id("omw")],
                       "the store's (affixes applied), then a phone keyword nothing holds, then a free shortcut")
    }

    func testNewestPhoneSetWinsAClashAndTheFirstEntryWithinASet() {
        let newer = phone([(id: "new-b", keyword: "bb"), (id: "new-b2", keyword: "bb")])
        let older = phone([(id: "old-b", keyword: "bb"), (id: "old-c", keyword: "cc")])
        let keywords = SnippetKeywords.effectiveKeywords([], collections: [:], phone: [newer, older])
        XCTAssertEqual(pairs(keywords), ["bb=new-b", "cc=old-c"], "the given order is the precedence")
    }

    func testCollectionAffixesComposeTheStoreTriggerOnly() {
        let hits = [SnippetHit(name: "Tag", keyword: "br", text: "<br/>", collection: "T"),
                    SnippetHit(name: "Plain", keyword: "sig", text: "Best", collection: "Unknown")]
        let keywords = SnippetKeywords.effectiveKeywords(hits, collections: ["T": (prefix: "<", suffix: ">")],
                                                         phone: [phone([(id: "p-br", keyword: "br")])])
        XCTAssertEqual(pairs(keywords), ["<br>=Tag", "sig=Plain", "br=p-br"],
                       "an unknown collection is the bare keyword; a phone keyword gets no affixes")
    }

    // MARK: - Disabled and empty entries

    func testDisabledStoreSnippetFiresNotButBlocksPhoneAndReplacement() {
        let hits = [SnippetHit(name: "Off", keyword: "off", text: "mac off", autoExpand: false),
                    SnippetHit(name: "On", keyword: "on", text: "mac on")]
        let keywords = SnippetKeywords.effectiveKeywords(hits, collections: [:],
                                                         phone: [phone([(id: "p-off", keyword: "off")])],
                                                         replacements: ["off": "rep off"])
        XCTAssertEqual(pairs(keywords), ["on=On"], "no trigger for it, and nothing else takes its keyword")
    }

    func testStoreSnippetWithoutAKeywordIsNoTriggerEvenInAnAffixedCollection() {
        let hits = [SnippetHit(name: "Bare", keyword: "", text: "no keyword", collection: "C")]
        let keywords = SnippetKeywords.effectiveKeywords(hits, collections: Self.affixes, phone: [],
                                                         replacements: [";;": "rep"])
        XCTAssertEqual(pairs(keywords), [";;=" + TextReplacements.id(";;")],
                       "no ';;' trigger of its own, so the affix alone does not block a shortcut")
    }

    func testPhoneKeywordIsSanitizedAndAnEmptyOrMissingOneIsNoTrigger() {
        let set = phone([(id: "p-nil", keyword: nil), (id: "p-empty", keyword: ""), (id: "p-blank", keyword: "  "),
                         (id: "p-sp", keyword: " a b'c ")])
        let keywords = SnippetKeywords.effectiveKeywords([], collections: [:], phone: [set])
        XCTAssertEqual(pairs(keywords), ["abc=p-sp"])
    }

    func testReplacementShortcutsSortedAndUntypeableOnesSkipped() {
        let reps = ["zz": "Z", "aa": "A", "o m w": "spaced", "it's": "quoted", "": "empty"]
        let keywords = SnippetKeywords.effectiveKeywords([], collections: [:], phone: [], replacements: reps)
        XCTAssertEqual(pairs(keywords), ["aa=" + TextReplacements.id("aa"), "zz=" + TextReplacements.id("zz")],
                       "sorted by shortcut; a space, a quote or an empty shortcut is never a trigger")
    }

    // MARK: - Duplicates

    func testDuplicateStoreTriggersAreKeptInOrderAndBlockTheRest() {
        let hits = [SnippetHit(name: "One", keyword: "dup", text: "1"),
                    SnippetHit(name: "Two", keyword: "dup", text: "2")]
        let keywords = SnippetKeywords.effectiveKeywords(hits, collections: [:],
                                                         phone: [phone([(id: "p-dup", keyword: "dup")])],
                                                         replacements: ["dup": "rep"])
        XCTAssertEqual(pairs(keywords), ["dup=One", "dup=Two"], "the store's own list as given (the matcher picks)")
    }

    func testTriggersTakeTheMacListAsGivenAndItsKeywordSetAsTaken() {
        let keywords = SnippetKeywords.triggers(mac: [(trigger: "m", id: "M")], macKeywords: ["m", "hidden"],
                                                phone: [phone([(id: "p-h", keyword: "hidden"), (id: "p-m", keyword: "m")])],
                                                replacements: ["hidden": "r", "m": "r", "free": "r"])
        XCTAssertEqual(pairs(keywords), ["m=M", "free=" + TextReplacements.id("free")])
    }

    // MARK: - No phones (Windows)

    func testNoPhoneSetsIsTheStoreAndReplacementsOnly() {
        let hits = [SnippetHit(name: "Sig", keyword: "sig", text: "Best")]
        let none = SnippetKeywords.effectiveKeywords(hits, collections: [:], phone: [], replacements: ["omw": "On my way"])
        XCTAssertEqual(pairs(none), ["sig=Sig", "omw=" + TextReplacements.id("omw")])
        let emptySet = SnippetKeywords.effectiveKeywords(hits, collections: [:], phone: [PhoneKeywordSet(entries: [])])
        XCTAssertEqual(pairs(emptySet), ["sig=Sig"], "an empty set adds nothing; no replacements by default")
        XCTAssertTrue(SnippetKeywords.effectiveKeywords([], collections: [:], phone: []).isEmpty)
    }
}
