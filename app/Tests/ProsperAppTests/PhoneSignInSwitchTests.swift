import os
import ProsperControl
import ProsperEngineKernel
import Security
import XCTest
@testable import ProsperApp
@testable import ProsperWebBlock

enum MadeUpPhone {
    static let key = String(repeating: "k", count: 43), newKey = String(repeating: "n", count: 43)
    static let node = TailscaleNode(userID: 1, nodeID: "n-phone", name: "iphone"), other = TailscaleNode(userID: 1, nodeID: "n-other", name: "ipad")
}

/// In place of the keychain, which no row reaches.
final class MadeUpPhoneStore: PhoneSignInStore {
    private struct State { var item: Data?, reads = 0, writes = 0, removes = 0, reading: PhoneSignInProblem?, writing: PhoneSignInProblem?, removing: PhoneSignInProblem? }
    private let state: OSAllocatedUnfairLock<State>
    init(_ item: Data? = nil) { state = .init(initialState: State(item: item)) }

    var item: Data? { state.withLock { $0.item } }
    var reads: Int { state.withLock { $0.reads } }
    var writes: Int { state.withLock { $0.writes } }
    var removes: Int { state.withLock { $0.removes } }
    func fails(reading: PhoneSignInProblem? = nil, writing: PhoneSignInProblem? = nil, removing: PhoneSignInProblem? = nil) {
        state.withLock { ($0.reading, $0.writing, $0.removing) = (reading, writing, removing) }
    }

    func read() throws(PhoneSignInProblem) -> Data? {
        let (item, problem) = state.withLock { $0.reads += 1; return ($0.item, $0.reading) }
        if let problem { throw problem }
        return item
    }
    func write(_ data: Data) throws(PhoneSignInProblem) {
        let problem = state.withLock { $0.writes += 1; if $0.writing == nil { $0.item = data }; return $0.writing }
        if let problem { throw problem }
    }
    func remove() throws(PhoneSignInProblem) {
        let problem = state.withLock { $0.removes += 1; if $0.removing == nil { $0.item = nil }; return $0.removing }
        if let problem { throw problem }
    }
}

/// #3486: the record of the confirmed iPhone is the switch. A made-up keychain, and a store of the row's own for the note.
@MainActor final class PhoneSignInSwitchTests: XCTestCase {
    private let rig = SignInRig()

    private func item(key: String = MadeUpPhone.key, node: String = "n-phone", version: Int = 1) throws -> Data {
        try JSONEncoder().encode(PhoneSignInRecord(version: version, key: key, node: node, name: "iphone", date: Date(timeIntervalSince1970: 1_800_000_000)))
    }
    /// A start of Prosper with what the keychain and the settings hold.
    private func start(_ store: MadeUpPhoneStore, _ defaults: UserDefaults, key: String? = MadeUpPhone.key) async -> PhoneSignInSwitch {
        let phone = PhoneSignInSwitch(store: store, defaults: defaults), before = store.reads + store.removes
        phone.macKey(is: key)
        var told = 0
        phone.changed = { told += 1 }
        phone.start()
        await rig.until { told > 0 && store.reads + store.removes > before }
        return phone
    }
    private func turnedOn(_ store: MadeUpPhoneStore, _ defaults: UserDefaults) async throws -> PhoneSignInSwitch {
        let phone = await start(store, defaults)
        XCTAssertEqual(phone.confirmed(MadeUpPhone.key, from: MadeUpPhone.node), .offered)
        phone.turnOn(try XCTUnwrap(phone.offers.last))
        await rig.until { phone.isOn }
        return phone
    }

    // MARK: what counts

    func testTheOldSettingTurnsNothingOnAndIsRemoved() async {
        let defaults = scratchDefaults("phone"), store = MadeUpPhoneStore()
        defaults.set(true, forKey: PhoneSignInSwitch.oldSetting)
        XCTAssertFalse(PhoneSignInSwitch(store: store, defaults: defaults).isOn, "nor before it is removed")
        let phone = await start(store, defaults)
        XCTAssertFalse(phone.isOn)
        XCTAssertFalse(phone.mayAnswer("n-phone"))
        XCTAssertNil(defaults.object(forKey: PhoneSignInSwitch.oldSetting))
        XCTAssertNil(store.item)
    }

    func testOnlyTheRecordedDeviceAndOnlyWithTheKeyOfNow() async throws {
        let store = MadeUpPhoneStore(try item()), phone = await start(store, scratchDefaults("phone"), key: nil)
        XCTAssertFalse(phone.isOn, "the key is not known yet")
        XCTAssertNotNil(phone.record)
        phone.macKey(is: MadeUpPhone.key)
        XCTAssertEqual(["n-phone", "n-other", ""].map(phone.mayAnswer), [true, false, false])
        XCTAssertEqual(store.reads, 1, "memory counts after the start")
        phone.unlocked()
        phone.woke()
        XCTAssertEqual(store.reads + store.removes, 1)
    }

    func testARecordOfAnotherKeyIsRemoved() async throws {
        for isKnownFirst in [true, false] {
            let store = MadeUpPhoneStore(try item(key: MadeUpPhone.newKey)), phone = await start(store, scratchDefaults("phone"), key: isKnownFirst ? MadeUpPhone.key : nil)
            phone.macKey(is: MadeUpPhone.key)
            XCTAssertFalse(phone.isOn)
            XCTAssertNil(phone.record)
            await rig.until { store.item == nil && !phone.isToGo }
        }
    }

    func testEachErrorOfTheKeychainIsANo() async throws {
        for problem in [PhoneSignInProblem.noGroup, .locked, .refused(errSecIO), .unreadable] {
            let store = MadeUpPhoneStore(try item())
            store.fails(reading: problem)
            let phone = await start(store, scratchDefaults("phone"))
            XCTAssertEqual(phone.problem, problem)
            XCTAssertFalse(phone.isOn)
            XCTAssertFalse(phone.mayAnswer("n-phone"))
            XCTAssertEqual(phone.confirmed("", from: MadeUpPhone.node), .off, "a later start may be able to read it: \(problem)")
        }
        for data in [Data("no".utf8), try item(version: 2), try item(node: ""), try item(key: "")] {
            let phone = await start(MadeUpPhoneStore(data), scratchDefaults("phone"))
            XCTAssertEqual(phone.problem, .unreadable)
            XCTAssertFalse(phone.isOn)
        }
        XCTAssertEqual([errSecSuccess, errSecMissingEntitlement, errSecInteractionNotAllowed, errSecIO].map { PhoneSignInProblem($0) }, [nil, .noGroup, .locked, .refused(errSecIO)])
    }

    func testALockedKeychainIsReadAgainOnceForEachUnlock() async throws {
        let store = MadeUpPhoneStore(try item())
        store.fails(reading: .locked)
        let phone = await start(store, scratchDefaults("phone"))
        phone.woke()
        XCTAssertEqual(store.reads, 1)
        phone.unlocked()
        await rig.until { store.reads == 2 }
        store.fails()
        phone.unlocked()
        await rig.until { phone.isOn }
        phone.unlocked()
        XCTAssertEqual(store.reads, 3)
    }

    /// A keychain that refused at the start is asked again too, and a word taken back meanwhile counts.
    func testARefusedReadingIsTriedAgainAtAnUnlock() async throws {
        for isTakenBack in [false, true] {
            let store = MadeUpPhoneStore(try item())
            store.fails(reading: .refused(errSecIO))
            let phone = await start(store, scratchDefaults("phone"))
            XCTAssertEqual(phone.problem, .refused(errSecIO))
            if isTakenBack { XCTAssertEqual(phone.confirmed("", from: MadeUpPhone.node), .off) }
            store.fails()
            phone.unlocked()
            await rig.until { isTakenBack ? phone.isRead && !phone.isToGo && store.reads == 2 : phone.isOn }
            XCTAssertEqual(phone.isOn, !isTakenBack)
        }
    }

    func testTheServersStateAsTheKeyOfNow() throws {
        let hash = try XCTUnwrap(MacKeyHash(point: Data([4]) + Data(repeating: 7, count: 64)))
        func key(_ state: DchTLSState, _ isMaking: Bool = false) -> String? { PhoneSignInSwitch.key(state, isMaking: isMaking, last: "last") }
        XCTAssertEqual(hash.text.utf8.count, WebSignInFrame.hashLength)
        XCTAssertEqual(key(.ready(hash, address: "100.64.0.1")), hash.text)
        XCTAssertNil(key(.ready(hash, address: "100.64.0.1"), true), "a new one is being made")
        XCTAssertEqual([DchTLSState.replaced, .unavailable].map { key($0) }, [nil, nil])
        XCTAssertEqual([DchTLSState.off, .starting, .noAddress, .portTaken, .notListening(nil), .failed(1)].map { key($0) }, Array(repeating: "last", count: 6))
    }

    // MARK: the phone's word

    func testAnOfferIsNoYesAndIsGoneAfterARestart() async {
        let defaults = scratchDefaults("phone"), store = MadeUpPhoneStore(), phone = await start(store, defaults)
        XCTAssertEqual(phone.confirmed(MadeUpPhone.key, from: MadeUpPhone.node), .offered)
        XCTAssertEqual(phone.offers.map(\.id), ["n-phone"])
        XCTAssertFalse(phone.isToGo, "no write began: its note would stand")
        XCTAssertFalse(phone.isOn)
        XCTAssertFalse(phone.mayAnswer("n-phone"))
        XCTAssertEqual(store.writes, 0)
        XCTAssertEqual(phone.confirmed(MadeUpPhone.key, from: TailscaleNode(userID: 1)), .off, "no id, no device")
        let next = await start(store, defaults)
        XCTAssertEqual(next.offers, [])
    }

    func testThreeOffersAtMostAndEachKeepsItsPlace() async {
        let phone = await start(MadeUpPhoneStore(), scratchDefaults("phone"))
        for n in [1, 2, 3, 1, 4] { _ = phone.confirmed(MadeUpPhone.key, from: TailscaleNode(userID: 1, nodeID: "n-\(n)", name: "\(n)")) }
        XCTAssertEqual(phone.offers.map(\.id), ["n-2", "n-3", "n-4"])
        var told = 0
        phone.changed = { told += 1 }
        _ = phone.confirmed(MadeUpPhone.key, from: TailscaleNode(userID: 1, nodeID: "n-2", name: "2"))
        XCTAssertEqual(told, 0, "said again: nothing moves")
        _ = phone.confirmed(MadeUpPhone.key, from: TailscaleNode(userID: 1, nodeID: "n-3", name: "new"))
        XCTAssertEqual(phone.offers.map(\.name), ["2", "new", "4"], "another name, in its place")
        XCTAssertEqual(told, 1)
        XCTAssertEqual(phone.confirmed(MadeUpPhone.newKey, from: TailscaleNode(userID: 1, nodeID: "n-3")), .otherKey)
        XCTAssertEqual(phone.offers.map(\.id), ["n-2", "n-4"], "it holds another key now")
        phone.macKey(is: nil)
        XCTAssertEqual(phone.offers, [])
        XCTAssertEqual(phone.confirmed(MadeUpPhone.key, from: MadeUpPhone.node), .off)
    }

    func testTheNameIsCleaned() async {
        let phone = await start(MadeUpPhoneStore(), scratchDefaults("phone"))
        let name = "i\u{0}Ph\u{202E}o\n" + "n" + String(repeating: "\u{0301}", count: 40) + "e" + String(repeating: "x", count: 200)
        _ = phone.confirmed(MadeUpPhone.key, from: TailscaleNode(userID: 1, nodeID: "n-1", name: name))
        let shown = phone.offers.last?.name ?? ""
        XCTAssertTrue(shown.hasPrefix("iPho"), shown)
        XCTAssertFalse(shown.unicodeScalars.contains(where: OutsideText.isUnseen))
        XCTAssertEqual(shown.unicodeScalars.filter { $0 == "\u{0301}" }.count, 3)
        XCTAssertLessThanOrEqual(shown.count, 64)
    }

    /// An empty key and another one, from the recorded device: both remove the record. The answer is that of any other device.
    func testTheRecordedDeviceTakesItsWordBack() async throws {
        for (key, answer) in [("", WebSignInConfirmed.none), (MadeUpPhone.newKey, .otherKey)] {
            let store = MadeUpPhoneStore(), phone = try await turnedOn(store, scratchDefaults("phone"))
            XCTAssertEqual(phone.confirmed(MadeUpPhone.key, from: MadeUpPhone.node), .on)
            XCTAssertEqual(phone.confirmed(key, from: MadeUpPhone.other), answer)
            XCTAssertTrue(phone.isOn, "another device's word is its own")
            XCTAssertNotNil(store.item)
            XCTAssertEqual(phone.confirmed(key, from: MadeUpPhone.node), answer)
            XCTAssertFalse(phone.isOn)
            XCTAssertNil(phone.record)
            await rig.until { store.item == nil && !phone.isToGo }
        }
    }

    func testAWordTakenBackWhileTheKeychainIsLockedCounts() async throws {
        let store = MadeUpPhoneStore(try item())
        store.fails(reading: .locked)
        let phone = await start(store, scratchDefaults("phone"))
        XCTAssertEqual(phone.confirmed("", from: MadeUpPhone.node), .off, "the iPhone tells its person to look at the Mac")
        XCTAssertEqual(phone.confirmed("", from: MadeUpPhone.other), .off, "nor is another device told more")
        store.fails()
        phone.unlocked()
        await rig.until { store.item == nil }
        XCTAssertFalse(phone.isOn)
        XCTAssertEqual(phone.confirmed("", from: MadeUpPhone.node), .none)
    }

    // MARK: the press

    func testThePressWritesTheRecordAndItHoldsAfterARestart() async throws {
        let defaults = scratchDefaults("phone"), store = MadeUpPhoneStore(), phone = try await turnedOn(store, defaults)
        XCTAssertEqual(phone.offers, [])
        XCTAssertFalse(phone.isToGo)
        let record = try PhoneSignInRecord.read(try XCTUnwrap(store.item))
        XCTAssertEqual([record.key, record.node, record.name], [MadeUpPhone.key, "n-phone", "iphone"])
        let next = await start(store, defaults)
        XCTAssertTrue(next.mayAnswer("n-phone"))
    }

    func testPressedTwiceItIsOnOnce() async throws {
        let store = MadeUpPhoneStore(), phone = await start(store, scratchDefaults("phone"))
        _ = phone.confirmed(MadeUpPhone.key, from: MadeUpPhone.node)
        let offer = try XCTUnwrap(phone.offers.last)
        phone.turnOn(offer)
        phone.turnOn(offer)
        await rig.until { phone.isOn }
        phone.turnOn(offer)
        XCTAssertTrue(phone.isOn, "the offer became the record")
        XCTAssertFalse(phone.isToGo)
        XCTAssertEqual(store.writes, 2)
    }

    /// What the person read has to be there still: the device, its name and the hash.
    func testThePressForAnOfferThatIsGoneDoesNothing() async throws {
        for step in 0..<3 {
            let store = MadeUpPhoneStore(), phone = await start(store, scratchDefaults("phone"))
            _ = phone.confirmed(MadeUpPhone.key, from: MadeUpPhone.node)
            let shown = try XCTUnwrap(phone.offers.last)
            switch step {
            case 0: _ = phone.confirmed("", from: MadeUpPhone.node)
            case 1: _ = phone.confirmed(MadeUpPhone.key, from: TailscaleNode(userID: 1, nodeID: "n-phone", name: "renamed"))
            default: phone.macKey(is: MadeUpPhone.newKey)
            }
            phone.turnOn(shown)
            XCTAssertFalse(phone.isToGo, "\(step): nothing began")
            XCTAssertEqual(store.writes, 0, "\(step)")
            XCTAssertFalse(phone.isOn, "\(step)")
        }
    }

    /// The same between the press and the keychain's answer.
    func testAnOfferOrAKeyThatGoesDuringTheWriteLeavesItOff() async throws {
        for step in 0..<2 {
            let store = MadeUpPhoneStore(), phone = await start(store, scratchDefaults("phone"))
            _ = phone.confirmed(MadeUpPhone.key, from: MadeUpPhone.node)
            phone.turnOn(try XCTUnwrap(phone.offers.last))
            if step == 0 { _ = phone.confirmed("", from: MadeUpPhone.node) } else { phone.macKey(is: MadeUpPhone.newKey) }
            await rig.until { store.writes == 1 && store.item == nil && !phone.isToGo }
            XCTAssertFalse(phone.isOn, "\(step)")
        }
    }

    func testAWriteThatFailsLeavesItOffAlsoForTheOneBefore() async throws {
        let defaults = scratchDefaults("phone"), store = MadeUpPhoneStore(), phone = try await turnedOn(store, defaults)
        _ = phone.confirmed(MadeUpPhone.key, from: MadeUpPhone.other)
        store.fails(writing: .refused(errSecIO), removing: .refused(errSecIO))
        phone.turnOn(try XCTUnwrap(phone.offers.last))
        XCTAssertFalse(phone.isOn, "the first one ends with the press")
        await rig.until { phone.problem != nil && store.removes == 1 }
        XCTAssertNotNil(store.item, "the first one's record is still there")
        let next = await start(store, defaults)
        XCTAssertFalse(next.isOn)
    }

    // MARK: off

    /// Off while the keychain is locked: off at once and after a restart, and tried again at the start, the unlock and the wake.
    func testARefusedRemovalStaysOffAfterARestart() async throws {
        let defaults = scratchDefaults("phone"), store = MadeUpPhoneStore(), phone = try await turnedOn(store, defaults)
        store.fails(removing: .locked)
        phone.off()
        XCTAssertFalse(phone.isOn)
        await rig.until { phone.problem == .locked }
        XCTAssertTrue(phone.isToGo)
        XCTAssertNotNil(store.item)
        XCTAssertEqual(phone.confirmed("", from: MadeUpPhone.node), .none, "it counts for nothing, whatever still lies there")
        let next = await start(store, defaults)
        XCTAssertFalse(next.isOn)
        XCTAssertNil(next.record, "no record counts while the note stands")
        XCTAssertEqual(store.reads, 1, "it is not even read")
        XCTAssertEqual(store.removes, 2)
        next.woke()
        await rig.until { store.removes == 3 && next.problem == .locked }
        store.fails()
        next.unlocked()
        await rig.until { !next.isToGo }
        XCTAssertNil(store.item)
        next.unlocked()
        next.woke()
        XCTAssertEqual(store.removes, 4)
    }

    func testANewRecordTakesTheNoteOff() async throws {
        let defaults = scratchDefaults("phone"), store = MadeUpPhoneStore(), phone = try await turnedOn(store, defaults)
        store.fails(removing: .locked)
        phone.off()
        await rig.until { phone.problem == .locked }
        _ = phone.confirmed(MadeUpPhone.key, from: MadeUpPhone.other)
        phone.turnOn(try XCTUnwrap(phone.offers.last))
        phone.unlocked()   // must not take the new one away
        await rig.until { phone.isOn }
        XCTAssertFalse(phone.isToGo)
        XCTAssertTrue(phone.mayAnswer("n-other"))
        XCTAssertNotNil(store.item)
    }

    // MARK: the real keychain, without a call to it

    func testTheItemIsOfThisMacOnlyAndNeverAsks() {
        let real = PhoneSignInKeychain(), new = real.addition(Data())
        XCTAssertEqual(new[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(new[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual(new[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual((real.query()[kSecUseAuthenticationContext as String] as? NSObject)?.value(forKey: "interactionNotAllowed") as? Bool, true)
    }

    func testTheRealOneRefusesUnderTest() {
        let real = PhoneSignInKeychain()
        XCTAssertThrowsError(try real.read()) { XCTAssertEqual($0 as? PhoneSignInProblem, .underTest) }
        XCTAssertThrowsError(try real.write(Data())) { XCTAssertEqual($0 as? PhoneSignInProblem, .underTest) }
        XCTAssertThrowsError(try real.remove()) { XCTAssertEqual($0 as? PhoneSignInProblem, .underTest) }
    }

    func testNothingOfARecordOrAnOfferIsPrinted() async throws {
        let phone = await start(MadeUpPhoneStore(), scratchDefaults("phone"))
        _ = phone.confirmed(MadeUpPhone.key, from: MadeUpPhone.node)
        let offer = try XCTUnwrap(phone.offers.last), record = try PhoneSignInRecord.read(try item())
        var printed = "\(offer) \(record) \(String(reflecting: offer)) \(String(reflecting: record))"
        dump(offer, to: &printed)
        dump(record, to: &printed)
        for secret in [MadeUpPhone.key, "n-phone", "iphone"] { XCTAssertFalse(printed.contains(secret), secret) }
    }
}
