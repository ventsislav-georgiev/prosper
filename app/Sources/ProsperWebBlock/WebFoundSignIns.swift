import Foundation
import ProsperControl
import WebKit

/// #3622: one question to the person about what an agent wants to do on the page of a block. The app says it in its own window.
package struct WebQuestion: Equatable, Sendable {
    /// Another one for each time it is put.
    package let number: Int
    /// As WebKit has it: in small ASCII letters, a name of other letters as xn--….
    package let host: String

    /// #3704: a sign-in led there, and it is about reading too. Else about pressing and typing where the person signed in.
    package let isHeld: Bool

    package init(number: Int, host: String, isHeld: Bool = false) { (self.number, self.host, self.isHeld) = (number, host, isHeld) }
}

/// #3622: the sign-in hosts of one block that are on no list, found by what happened: the person typed a secret on a page, and the main
/// frame went on to another host. Nothing there is refused to an agent, but before its first press or text on such a host the
/// person is asked, once. Hosts are compared, never sites: login.example.com leads to app.example.com. In memory; it goes with the block.
@MainActor final class WebFoundSignIns {
    enum Answer: Equatable, Sendable { case none, yes, no }
    nonisolated static let most = 32

    /// Where the person typed a secret, until an agent acts in the page or the person gives a new address.
    private(set) var typedOn: String?
    /// The oldest first.
    private(set) var hosts: [(host: String, answer: Answer)] = []
    /// #3704: what the person answered about a host of a held site. Apart from `hosts`, which lets the oldest go: an agent can have asked about many.
    private var held: [String: Bool] = [:]
    private(set) var question: WebQuestion? { didSet { if question != oldValue { changed() } } }
    /// A question came or went.
    var changed: @MainActor () -> Void = {}
    private static var asked = 0

    /// nil: it is no sign-in host of this block.
    func answer(for host: String?) -> Answer? { hosts.first { $0.host == host }?.answer }

    /// #3704: of a held site. An Allow to press and type there counts too.
    func isAllowed(_ host: String?) -> Bool { host.flatMap { held[$0] } ?? (answer(for: host) == .yes) }
    func isRefused(_ host: String) -> Bool { held[host] == false }

    /// An agent may not act there now.
    func isClosed(_ url: URL) -> Bool { answer(for: WebAgentHosts.host(of: url)).map { $0 != .yes } ?? false }

    /// The person typed a secret on a page of `host`; the one on screen now is of `here`.
    func typed(on host: String, now here: String?) {
        if WebAgentHosts.isListed(host) { return }   // these keep their own rule
        typedOn = host
        moved(to: here)   // the word of it can come after the next page
    }

    /// A page of `host` is on screen; nil: none, or not known yet.
    func moved(to host: String?) {
        if let host, let was = typedOn, was != host {
            adds(was)
            typedOn = nil
        }
        if let question, question.host != host { self.question = nil }
    }

    /// An agent acts in the page, or the person gave a new address.
    func goesOn() { typedOn = nil }

    func adds(_ host: String) {
        if answer(for: host) != nil { return }
        hosts.append((host, .none))
        if hosts.count > Self.most { hosts.removeFirst() }
    }

    /// The number of the question, which may be there already.
    @discardableResult func asks(_ host: String, isHeld: Bool = false) -> Int {
        if let question, question.host == host, question.isHeld == isHeld { return question.number }
        Self.asked += 1
        question = WebQuestion(number: Self.asked, host: host, isHeld: isHeld)
        return Self.asked
    }

    /// False: it is not the question any more.
    func takes(_ isYes: Bool, for number: Int) -> Bool {
        guard let question, question.number == number else { return false }
        if question.isHeld { held[question.host] = isYes }
        answers(isYes, on: question.host)
        self.question = nil
        return true
    }

    func answers(_ isYes: Bool, on host: String) {
        if held[host] != nil { held[host] = isYes }
        if let i = hosts.firstIndex(where: { $0.host == host }) { hosts[i].answer = isYes ? .yes : .no }
    }

    /// The person took the page or does not share it any more.
    func drops() { question = nil }
}

extension WebAgentHosts {
    /// The host is on one of the lists, if only with some of its paths.
    static func isListed(_ host: String) -> Bool {
        signInPaths.contains { $0.host == host } || kind(of: URL(string: "https://\(host)/")) != nil
    }
}

extension WebBlock {
    /// The host of the page on screen.
    var shownHost: String? { crashed ? nil : shown.flatMap(WebAgentHosts.host(of:)) }

    /// #3691: a page and its window have one list, and one question about it.
    var foundHere: WebFoundSignIns { opener?.found ?? found }

    /// A sign-in of the person that was kept (#2914) starts as one that was just made.
    func startsSignedIn(on hosts: [String]) {
        for host in hosts {
            personSignsIn()
            if !WebAgentHosts.isListed(host) { found.adds(host) }
        }
    }
}

extension WebBlockCommands {
    /// So long a command waits for the answer. The command line gives up after 70 s (ControlCLI.replyTimeout): a long text, which still
    /// has to be typed then, waits less.
    static let answerTime: Duration = .seconds(60), callTime: Duration = .seconds(65)

    static func refuses(_ host: String) -> ControlError {
        ControlError("the person does not let you press or type on \(host): ask them to do it", code: "refused")
    }
    static func unanswered(_ host: String) -> ControlError {
        ControlError("the person was asked whether you may press and type on \(host) and has not answered yet; nothing was sent, try again later", code: "deadline")
    }

    static func refusesHeld(_ host: String) -> ControlError {
        ControlError("the person does not let you read or use \(host), where a sign-in led: ask them to do it", code: "refused")
    }
    static func unansweredHeld(_ host: String) -> ControlError {
        ControlError("a sign-in led to \(host), so the person was asked whether you may read and use it, and has not answered yet: try again later", code: "deadline")
    }

    /// Before an agent's press or text. Returns when it may go; on a host the person signed in to that is after their Allow, and then
    /// all that was asked before is asked anew. `end`: when the call is over, for web.steps.
    func asksPerson(_ page: WebPage, for action: WebAction, until end: ContinuousClock.Instant?) async throws {
        guard let block = blocks.block(page.owner.id), let host = block.shownHost, let answer = block.foundHere.answer(for: host) else { return }
        let found = block.foundHere, document = page.input.documents
        if answer == .none {
            var limit = clock() + min(Self.answerTime, Self.callTime - action.time)
            if let end { limit = min(limit, end - .milliseconds(500)) }   // before web.steps ends the step itself
            found.changed = { [weak self] in self?.questioned() }
            let number = found.asks(host)
            while found.question?.number == number {
                let left = limit - clock()
                if left <= .zero { throw Self.unanswered(host) }
                await pause(min(.milliseconds(100), left))
                try check(page)
            }
            try checkTaken(page)
            guard block.shownHost == host, page.input.documents == document else { throw ControlError.gone("another page came, so nothing was sent") }
            try checkFree(page)
            try checkActs(page)
        }
        switch found.answer(for: host) {
        case .yes, nil: return
        case .no: throw Self.refuses(host)
        case .some(.none): throw Self.unanswered(host)
        }
    }

    // MARK: for the app's window only, no command leads here

    /// What the person is asked now about block `id`.
    package func question(of id: String) -> WebQuestion? { owners[id]?.isHidden == false ? blocks.blocks[id]?.found.question : nil }

    /// False: that question is over.
    @discardableResult package func answer(_ number: Int, _ isYes: Bool, of id: String) -> Bool {
        let isHeld = question(of: id)?.isHeld == true
        defer { if isHeld { consolesTurn(id) } }
        return blocks.blocks[id]?.found.takes(isYes, for: number) ?? false
    }

    /// The host of the page on screen, when the person said no there.
    package func refusedHost(of id: String) -> String? {
        guard let block = blocks.blocks[id], let host = block.shownHost, block.found.answer(for: host) == .no || block.isHeld(block.shown) && block.found.isRefused(host) else { return nil }
        return host
    }

    /// The person takes their no back.
    package func allow(_ host: String, in id: String) {
        blocks.blocks[id]?.found.answers(true, on: host)
        consolesTurn(id)
    }

    /// #3704: the lines of a page that is allowed now are for the agent, from here on.
    private func consolesTurn(_ id: String) {
        owners[id]?.console.turns()
        blocks.blocks[id]?.window?.console()?.turns()
    }
}

/// #3622: hears in every frame that something was typed into a field for a password or a one-time code, or that a form with such a
/// field was used. In the world of WebPageNews, which the page cannot reach. It says that it happened and nothing else, never what is in the
/// field, and counts only beside an act of the person in the view (`WebInput.personIsIn`).
///
/// Not known: a code field that does not say it is one (`autocomplete`), and what is in a closed shadow root.
final class WebSecretNews: NSObject, WKScriptMessageHandler {
    nonisolated static let name = "secret"

    /// After WebPageNews.script, whose `hear` and `listen` it uses.
    @MainActor static var script: WKUserScript {
        WKUserScript(source: """
        (() => {
          const met = new WeakSet(), all = Element.prototype.querySelectorAll, closest = Element.prototype.closest;
          const WORDS = ['one-time-code', 'current-password', 'new-password'], BUTTONS = ['submit', 'button', 'image', 'checkbox', 'radio', 'reset'];
          const isInput = el => el instanceof HTMLInputElement;
          // One that the page shows in clear later is still one.
          const isSecret = el => {
            if (!isInput(el) && !(el instanceof HTMLTextAreaElement)) return false;
            if (isInput(el) && el.type === 'password') met.add(el);
            return met.has(el) || (el.getAttribute('autocomplete') ?? '').toLowerCase().split(/\\s+/).some(w => WORDS.includes(w))
              || !['none', ''].includes(getComputedStyle(el).webkitTextSecurity ?? '');
          };
          const target = e => { const el = e.composedPath()[0]; return el instanceof Element ? el : null; };
          // Filled in by macOS a form may bring no edit of its own, so the use of one that holds a password counts as well.
          const isInForm = el => {
            const own = closest.call(el, 'button,input,textarea,select'), form = own ? own.form : closest.call(el, 'form');
            return form instanceof HTMLFormElement && [...all.call(form, 'input')].some(isSecret);
          };
          const tell = () => webkit.messageHandlers.secret.postMessage(0);
          hear('focusin', e => { const el = target(e); if (el) isSecret(el); });
          hear('input', e => { const el = e.isTrusted && target(e); if (el && isSecret(el)) tell(); });
          hear('keydown', e => { const el = e.isTrusted && !e.metaKey && target(e); if (el && (isSecret(el) || isInForm(el))) tell(); });
          hear('mousedown', e => {
            const el = e.isTrusted && target(e);
            if (!el || el instanceof HTMLTextAreaElement || isInput(el) && !BUTTONS.includes(el.type)) return;
            if (closest.call(el, 'button,input,a') && isInForm(el)) tell();
          });
          listen();
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: WebPageNews.world)
    }

    private weak var block: WebBlock?
    init(_ block: WebBlock) { self.block = block }

    @MainActor static func hears(_ controller: WKUserContentController, for block: WebBlock) {
        controller.addUserScript(script)
        controller.add(WebSecretNews(block), contentWorld: WebPageNews.world, name: name)
        WebTypedNews.hears(controller)   // #3691
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let block = [block, block?.window].compactMap(\.self).first(where: { $0.view === message.webView }), block.view.input.personIsIn else { return }   // #3691: its window too
        // A secret in a frame is one of the page around it: that is where an agent presses.
        let frame = message.frameInfo, own = frame.isMainFrame ? WebAgentHosts.plain(frame.securityOrigin.host) : nil
        guard let host = own ?? block.shownHost else { return }
        block.personSignsIn()   // on any host: a page there that gives rights to another program is theirs from now on
        block.foundHere.typed(on: host, now: block.shownHost)
    }
}
