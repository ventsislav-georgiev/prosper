import Foundation
import WebKit

/// #3591: the hosts the page of one sign-in asked for and was refused, for the person at the Mac, who can then finish a target of their
/// own. Names only, never more of an address. WebSignInRequest holds it and nothing else does: it goes with the entry, at the latest an hour
/// after its end, and with Prosper. Never in a log, a file, an error, a reply, a push or a frame to the phone.
///
/// A name here was asked for by a page, which may be hostile, so it is a question and no advice: what somebody planted and a person
/// then adds is open at each later sign-in.
@MainActor package final class WebSignInMissing: PasskeyPrivate {
    package enum Use: String, Sendable, CaseIterable {
        // From the guard.
        case page, frame
        // From the page's elements.
        case script, style, picture, media
        /// Seen at the port only.
        case connection

        fileprivate var isPart: Bool { self != .page && self != .frame }
    }

    package struct Name: PasskeyPrivate, Identifiable {
        package let name: String
        /// In the order they came.
        package fileprivate(set) var uses: [Use]
        /// Of a part: the host of the frame that asked first, as WebKit gives it. nil: the page itself, or not known; "": a frame without a name.
        package let frame: String?
        package var id: String { "\(uses.first?.isPart == true)/\(name)" }
        /// It can never be a site.
        package var never: WebSignInNever.Reason? { WebSignInNever.reason(name) }
        package nonisolated var sizes: KeyValuePairs<String, Int> { ["names": 1] }
    }

    /// What was refused until the landing, or after it.
    package struct Group: PasskeyPrivate {
        package fileprivate(set) var pages: [Name] = [], parts: [Name] = []
        /// Addresses whose host is no name (an IP address) or a badly written one. Counts to `mostUnnamed`.
        package fileprivate(set) var unnamed = 0
        /// A name found no place any more.
        package fileprivate(set) var isMore = false
        package var names: [Name] { pages + parts }
        package var isEmpty: Bool { pages.isEmpty && parts.isEmpty && unnamed == 0 && !isMore }
        package nonisolated var sizes: KeyValuePairs<String, Int> { ["pages": pages.count, "parts": parts.count, "unnamed": unnamed] }
    }

    /// Of both groups together. Two kinds of places, so that no number of pictures takes the one of a page.
    package nonisolated static let mostPages = 8, mostParts = 16, mostUnnamed = 99
    /// The longest DNS name.
    nonisolated static let longest = 253

    package private(set) var before = Group(), after = Group()
    /// Every host of the three lists of the target. Not the names that are open now: after the landing the sign-in hosts are refused on purpose.
    private let listed: Set<String>
    /// The sign-in ended: nothing is added any more.
    private var isOver = false
    /// Something came. At most once for each place, use and number, so a page cannot keep Settings busy.
    var changed: @MainActor () -> Void = {}

    init(_ target: WebSignInTarget) { listed = target.sites.union(target.signIn).union(target.parts) }

    package nonisolated var sizes: KeyValuePairs<String, Int> { ["targets": 1] }
    package var count: Int { before.names.count + after.names.count }
    package var isEmpty: Bool { before.isEmpty && after.isEmpty }

    func ends() { isOver = true }

    /// The one place a name comes in. `name` is the page's word.
    func notes(_ name: String, _ use: Use, in frame: String? = nil, hasLanded: Bool) {
        guard !isOver, name.utf8.count <= Self.longest, !listed.contains(name) else { return }
        if hasLanded { notes(name, use, frame, in: \.after) } else { notes(name, use, frame, in: \.before) }
    }

    private func notes(_ name: String, _ use: Use, _ frame: String?, in group: ReferenceWritableKeyPath<WebSignInMissing, Group>) {
        guard PasskeyAsk.name(name) == name else {
            guard self[keyPath: group].unnamed < Self.mostUnnamed else { return }
            self[keyPath: group].unnamed += 1
            return changed()
        }
        let kind: WritableKeyPath<Group, [Name]> = use.isPart ? \.parts : \.pages
        // Known from before the landing: what an agent's page asks for adds nothing to it.
        if group == \.after, before[keyPath: kind].contains(where: { $0.name == name }) { return }
        let place = group.appending(path: kind)
        if let known = self[keyPath: place].firstIndex(where: { $0.name == name }) {
            guard !self[keyPath: place][known].uses.contains(use) else { return }
            self[keyPath: place][known].uses.append(use)
            return changed()
        }
        // First come stays.
        guard before[keyPath: kind].count + after[keyPath: kind].count < (use.isPart ? Self.mostParts : Self.mostPages) else {
            guard !self[keyPath: group].isMore else { return }
            self[keyPath: group].isMore = true
            return changed()
        }
        let frame = frame.map { PasskeyAsk.name($0) == $0 ? $0 : "" }
        self[keyPath: place].append(Name(name: name, uses: [use], frame: frame))
        changed()
    }
}

/// #3591: hears in every frame of a sign-in's page which script, style sheet, picture, sound or video did not come. In the world of
/// WebPageNews, which the page cannot reach, and only in the block of a sign-in. It hands over the host and nothing else of the address, at most
/// 16 different ones for each document; whether one counts is decided in Swift. What makes no such event is not heard: fetch, and
/// the fonts and pictures of a style sheet.
final class WebMissingNews: NSObject, WKScriptMessageHandler {
    /// The name of the handler tells what it was for, so the message is the host alone.
    nonisolated static let handlers: [(name: String, use: WebSignInMissing.Use)] = [
        ("missingScript", .script), ("missingStyle", .style), ("missingPicture", .picture), ("missingMedia", .media),
    ]

    /// After WebPageNews.script, whose `hear` and `listen` it uses: so it is there again after document.open() too.
    @MainActor static var script: WKUserScript {
        WKUserScript(source: """
        (() => {
          const kinds = { script: 'missingScript', link: 'missingStyle', img: 'missingPicture', audio: 'missingMedia', video: 'missingMedia' };
          const hosts = new Set(), told = new Set();
          hear('error', e => {
            if (!e.isTrusted || !(e.target instanceof HTMLElement)) return;
            const kind = Object.hasOwn(kinds, e.target.localName) ? kinds[e.target.localName] : null;
            if (!kind) return;
            let url;
            try { url = new URL(e.target.currentSrc || e.target.src || e.target.href); } catch { return; }
            if (url.protocol !== 'https:' || url.port) return;
            const host = url.hostname;
            if (!hosts.has(host) && hosts.size >= 16 || told.has(kind + host)) return;
            hosts.add(host);
            told.add(kind + host);
            webkit.messageHandlers[kind].postMessage(host);
          });
          listen();
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: WebPageNews.world)
    }

    private weak var hosts: WebHostLists?
    init(_ hosts: WebHostLists) { self.hosts = hosts }

    @MainActor static func hears(_ controller: WKUserContentController, for hosts: WebHostLists) {
        let news = WebMissingNews(hosts)
        controller.addUserScript(script)
        for one in handlers { controller.add(news, contentWorld: WebPageNews.world, name: one.name) }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let use = Self.handlers.first(where: { $0.name == message.name })?.use, let host = message.body as? String else { return }
        let frame = message.frameInfo
        hosts?.misses(host, use, in: frame.isMainFrame ? nil : frame.securityOrigin.host.lowercased())
    }
}
