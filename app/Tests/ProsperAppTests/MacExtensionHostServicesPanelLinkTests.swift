import Foundation
import ProsperExtensions
import ProsperExtensionsMac
import XCTest
@testable import ProsperApp

/// #2761 (plan #2734 section 3): the host's public init gives a panel's link press an opener, and the package init
/// (Prosper's) leaves PanelLink alone. Recorders only: the workspace opener installDefaults() fills with is swapped for
/// a recorder, so no row opens a real URL. PanelLink.open, PanelLink.openSet and the workspace opener are put back in
/// tearDown.
final class MacExtensionHostServicesPanelLinkTests: XCTestCase {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var _items: [String] = []
        var items: [String] { lock.withLock { _items } }
        func add(_ s: String) { lock.withLock { _items.append(s) } }
    }

    private var savedOpen: ((URL) -> Void)?
    private var savedOpenSet = false
    private var savedWorkspace: ((URL) -> Void)?
    private let box = Box()
    private let page = URL(string: "https://example.com/a")!

    override func setUp() {
        super.setUp()
        savedOpen = PanelLink.open
        savedOpenSet = PanelLink.openSet
        savedWorkspace = MacExtensionHostServices.workspaceLinkOpener
        let box = box
        MacExtensionHostServices.workspaceLinkOpener = { box.add("workspace \($0.absoluteString)") }
    }

    override func tearDown() {
        if let savedOpen { PanelLink.open = savedOpen }
        PanelLink.openSet = savedOpenSet
        if let savedWorkspace { MacExtensionHostServices.workspaceLinkOpener = savedWorkspace }
        super.tearDown()
    }

    /// The Foundation base over a scratch suite, so no row reads the engine host's store.
    private func base() -> EngineExtensionHostServices {
        EngineExtensionHostServices(defaults: scratchDefaults("machost-link"))
    }

    /// A recorder as the opener, then `openSet` back to false: nothing has "set" the opener yet.
    private func unset(prior label: String) {
        let box = box
        PanelLink.open = { box.add("\(label) \($0.absoluteString)") }
        PanelLink.openSet = false
    }

    /// The public init with no `linkOpener` fills an opener nothing set: the press reaches the workspace opener.
    func testThePublicInitWithNoLinkOpenerFillsAnUnsetOpener() {
        unset(prior: "prior")
        _ = MacExtensionHostServices(base: base(), linkOpener: nil)
        XCTAssertTrue(PanelLink.openSet, "the public init filled the opener")
        PanelLinks.openLive(page)
        XCTAssertEqual(box.items, ["workspace https://example.com/a"])
    }

    /// The public init with no `linkOpener` leaves an opener the host (or the app) set: the press reaches that one.
    func testThePublicInitWithNoLinkOpenerLeavesASetOpener() {
        let box = box
        PanelLink.open = { box.add("app \($0.absoluteString)") }
        _ = MacExtensionHostServices(base: base(), linkOpener: nil)
        PanelLinks.openLive(page)
        XCTAssertEqual(box.items, ["app https://example.com/a"], "the set opener stays")
    }

    /// A `linkOpener` replaces whatever was set: the host's own browser hand-off wins.
    func testThePublicInitWithALinkOpenerReplacesTheOpener() {
        let box = box
        PanelLink.open = { box.add("app \($0.absoluteString)") }
        _ = MacExtensionHostServices(base: base(), linkOpener: { box.add("host \($0.absoluteString)") })
        PanelLinks.openLive(page)
        XCTAssertEqual(box.items, ["host https://example.com/a"])
        XCTAssertTrue(PanelLink.openSet)
    }

    /// Prosper is unchanged: the package init (which LiveExtensionHostServices uses) touches neither PanelLink.open
    /// nor PanelLink.openSet, so AppDelegate's opener is the only one Prosper sets.
    func testThePackageInitAndLiveTouchNeitherOpenNorOpenSet() {
        unset(prior: "prior")
        _ = MacExtensionHostServices(base: base(), pickers: MacPickers(chooseApp: { nil }))
        _ = LiveExtensionHostServices(defaults: scratchDefaults("live-link"))
        XCTAssertTrue(PanelLink.openSet == false, "openSet untouched")
        PanelLinks.openLive(page)
        XCTAssertEqual(box.items, ["prior https://example.com/a"], "the opener untouched")
    }
}
