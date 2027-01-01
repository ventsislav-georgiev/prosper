import AppKit
import WebKit

/// #3520: one thing the person does on a page from their iPhone. It can carry a password, so it prints as sizes.
package struct WebDeviceAct: Equatable, Sendable, PasskeyPrivate {
    /// In points of the page's view, from the top left. `mark`: of the field the last tap or key answered with.
    package enum What: Equatable, Sendable, PasskeyPrivate {
        case tap(CGPoint)
        /// How far the page goes to the right and down.
        case scroll(CGPoint, right: Double, down: Double)
        case text(String, mark: Int)
        case key(WebKey, mark: Int)
        case give

        package var sizes: KeyValuePairs<String, Int> {
            if case .text(let text, _) = self { ["text": text.utf8.count] } else { [:] }
        }
    }
    package static let textLimit = 16 * 1024, scrollLimit = 10_000.0

    /// Of the picture the person saw.
    package let number: UInt32
    package let what: What

    package init(number: UInt32, what: What) { (self.number, self.what) = (number, what) }
    package var sizes: KeyValuePairs<String, Int> { what.sizes }
}

/// The field that has the focus: only its kind, never what stands in it. `mark` is 0 for `none`.
package struct WebDeviceField: Equatable, Sendable {
    package enum Kind: String, Sendable { case text, password, email, number, none }
    package var kind: Kind, mark: Int
    package static let none = WebDeviceField(kind: .none, mark: 0)
    package init(kind: Kind, mark: Int) { (self.kind, self.mark) = (kind, mark) }
}

/// How it ended. But for `done` and `noAnswer` nothing of it went to the page.
package enum WebDeviceActed: Equatable, Sendable {
    /// `field`: after a tap or a key. `taken`: the person has the page now, and can give it back.
    case done(field: WebDeviceField?, taken: Bool)
    /// Another page came, another field has the focus, or the page was used at the Mac since. Of a tap also: the page has another size or
    /// zoom now, is scrolled elsewhere (#3672), or was scrolled since, also in a box of it (#3681).
    case stale
    /// #3672: an agent acted on the page since that picture, or while it was made, so the tap was not pressed. The person has the page now.
    case older(taken: Bool)
    /// The person uses the page at the Mac, or did within the last 3 s. A tap that had begun is let go beside the page.
    case inUse
    /// A click there would open a menu of the Mac, or nobody can tell.
    case later
    case busy
    /// The caller's check does not hold any more, or the caller left.
    case ended
    case noPage
    /// Not a place on the page.
    case outside
    /// The page hangs. Of a text nothing is typed any more; a click or key can still reach the page.
    case noAnswer
}

/// What the iPhone's acts ask a page, in a world of its own: the page shares the DOM with it and nothing else, so it can neither read nor
/// make a mark. The world keeps the element itself, and a mark is good only for that one, and only while it has the focus and is of the same
/// kind: one that looks the same is another element, and another document has none.
@MainActor enum WebDeviceScript {
    /// A row sets the one of macOS 15 to 26.
    static var world = WebWorld("prosper-web-device")
    /// One count for all pages.
    private static var count = 0
    static let limit = Duration.seconds(2)

    enum Typed: String { case typed, stale }

    /// Whether a click at this place, in points of the view, would open a menu of the Mac: a list, a date, a colour or the menu of a player.
    /// Also true when nobody can tell: in a frame of another site, in one that is turned, and in a closed part that this macOS does not show.
    /// `scroll`: where the page is scrolled in that moment, in points of the view (#3672); nil only beside a menu.
    static func opensMenu(at point: CGPoint, in view: WebBlockView) async -> Result<(opensMenu: Bool, scroll: CGPoint?), WebReadFailure> {
        let zoom = view.pageZoom
        guard zoom > 0 else { return .failure(.failed) }
        return await ask(["op": "menu", "x": point.x / zoom, "y": point.y / zoom], view).flatMap {
            let words = $0.split(separator: " "), at = words.dropFirst().compactMap { Double($0) }
            let scroll = at.count == 2 ? CGPoint(x: (at.first ?? 0) * zoom, y: (at.last ?? 0) * zoom) : nil
            switch words.first {
            case "menu": return .success((true, scroll))
            case "free" where scroll != nil: return .success((false, scroll))
            default: return .failure(.failed)
            }
        }
    }

    /// The field with the focus, which gets a new mark; the one before is over.
    static func field(in view: WebBlockView) async -> WebDeviceField {
        count += 1
        let mark = count
        guard let kind = (try? await ask(["op": "field", "mark": mark], view).get()).flatMap({ WebDeviceField.Kind(rawValue: $0) }), kind != .none else { return .none }
        return WebDeviceField(kind: kind, mark: mark)
    }

    static func holds(_ mark: Int, in view: WebBlockView) async -> Result<Bool, WebReadFailure> {
        await ask(["op": "holds", "mark": mark], view).map { $0 == "yes" }
    }

    /// Asks for the focus and types in one go, so no code of the page runs in between, and the text goes into no other document. Not begun
    /// later than `limit`: what got no answer is not typed when the page wakes up.
    static func type(_ text: String, mark: Int, in view: WebBlockView) async -> Result<Typed, WebReadFailure> {
        let by = (Date().timeIntervalSince1970 + limit / .seconds(1)) * 1000
        return await ask(["op": "type", "mark": mark, "text": text, "by": by], view).flatMap { Typed(rawValue: $0).map { .success($0) } ?? .failure(.failed) }
    }

    /// #3692: comes back when what the page shows now was drawn, at once when it is hidden and draws nothing, and in any case after `time`.
    /// Two frames: the first one runs before its own drawing.
    static func drawn(in view: WebBlockView, within time: Duration) async { _ = await ask(["op": "drawn"], view, within: time) }

    private static func ask(_ arguments: [String: Any], _ view: WebBlockView, within time: Duration = limit + .milliseconds(500)) async -> Result<String, WebReadFailure> {
        await withCheckedContinuation { waiting in
            let once = Once(waiting)
            let clock = Task {
                try? await Task.sleep(for: time)
                if !Task.isCancelled { once.answer(.failure(.unresponsive)) }
            }
            view.callAsyncJavaScript(source, arguments: arguments.merging(["seesClosedRoots": world.seesClosedRoots]) { $1 }, in: nil, in: world.world) { result in
                clock.cancel()
                // Its words alone: an error of WebKit could quote an argument.
                switch result {
                case .success(let value): once.answer((value as? String).map { .success($0) } ?? .failure(.failed))
                case .failure: once.answer(.failure(.stale))
                }
            }
        }
    }

    @MainActor private final class Once {
        private var waiting: CheckedContinuation<Result<String, WebReadFailure>, Never>?
        init(_ waiting: CheckedContinuation<Result<String, WebReadFailure>, Never>) { self.waiting = waiting }
        func answer(_ result: Result<String, WebReadFailure>) {
            waiting?.resume(returning: result)
            waiting = nil
        }
    }

    /// The getters come from the prototypes, as in WebFocus: an element's name can stand in for a property.
    private static let source = """
    const get = (type, name, on) => Object.getOwnPropertyDescriptor(type.prototype, name).get.call(on);
    const HOSTS = \(WebReaderScript.hosts), FRAMES = ['iframe', 'frame', 'object', 'embed'];
    const MENUS = ['date', 'time', 'datetime-local', 'month', 'week', 'color'];
    const KINDS = {text: 'text', search: 'text', url: 'text', password: 'password', email: 'email', number: 'number', tel: 'number'};
    const local = el => get(Element, 'localName', el), type = el => get(HTMLInputElement, 'type', el);
    const rootOf = el => HOSTS.test(local(el)) ? get(Element, 'shadowRoot', el) : null;
    const inside = el => {
      const name = local(el), frame = name === 'iframe' ? HTMLIFrameElement : name === 'frame' ? HTMLFrameElement : name === 'object' ? HTMLObjectElement : null;
      try { return frame && get(frame, 'contentDocument', el); } catch { return null; }
    };
    // The element with the focus and its document; null also when it is in a frame that cannot be read.
    const focused = () => {
      let doc = document, el = get(Document, 'activeElement', doc);
      while (el) {
        if (FRAMES.includes(local(el))) {
          doc = inside(el);
          el = doc && get(Document, 'activeElement', doc);
          continue;
        }
        const root = rootOf(el), next = root && get(ShadowRoot, 'activeElement', root);
        if (!next) return {el, doc};
        el = next;
      }
      return null;
    };
    const style = (el, name) => getComputedStyle(el).getPropertyValue(name);
    const kindOf = el => {
      const name = local(el);
      let kind = 'none';
      if (name === 'input' || name === 'textarea') {
        const field = name === 'input' ? HTMLInputElement : HTMLTextAreaElement;
        if (!get(field, 'readOnly', el) && !get(field, 'disabled', el)) kind = name === 'textarea' ? 'text' : Object.hasOwn(KINDS, type(el)) ? KINDS[type(el)] : 'none';
      } else {
        try { if (get(HTMLElement, 'isContentEditable', el)) kind = 'text'; } catch {}
      }
      return kind !== 'none' && !['', 'none'].includes(style(el, '-webkit-text-security')) ? 'password' : kind;
    };
    const held = () => {
      const kept = globalThis.prosperField, now = kept?.mark === mark ? focused() : null;
      return now && now.el === kept.el && kindOf(now.el) === kept.kind ? now : null;
    };
    const opens = el => {
      const name = local(el);
      if (name === 'input') return MENUS.includes(type(el));
      if (name === 'select') return !get(HTMLSelectElement, 'multiple', el) && get(HTMLSelectElement, 'size', el) <= 1;
      if (name === 'video' || name === 'audio') return get(HTMLMediaElement, 'controls', el);
      return false;
    };
    const around = el => {
      const own = get(Element, 'assignedSlot', el), up = own ?? get(Node, 'parentNode', el);
      if (!own && up && get(Node, 'nodeType', up) === 1 && rootOf(up)) {   // WebKit names no slot of a closed root
        const slot = [...DocumentFragment.prototype.querySelectorAll.call(rootOf(up), 'slot')].find(s => HTMLSlotElement.prototype.assignedNodes.call(s).includes(el));
        if (slot) return slot;
      }
      const kind = up && get(Node, 'nodeType', up);
      return kind === 11 ? ('host' in up ? get(ShadowRoot, 'host', up) : null) : kind === 1 ? up : null;
    };
    const isPlain = el => {
      for (let e = el; e; e = around(e)) {
        const turn = style(e, 'transform');
        if (!(turn === 'none' || turn.startsWith('matrix(1, 0, 0, 1,')) || style(e, 'rotate') !== 'none' || style(e, 'scale') !== 'none' || Number(style(e, 'zoom') || 1) !== 1) return false;
      }
      return true;
    };
    const menuAt = (x, y) => {
      let el = Document.prototype.elementFromPoint.call(document, x, y);
      while (el) {
        for (let e = el; e; e = around(e)) {
          if (opens(e)) return true;
          const control = local(e) === 'label' ? get(HTMLLabelElement, 'control', e) : null;
          if (control && opens(control)) return true;
        }
        if (FRAMES.includes(local(el))) {
          const doc = inside(el);
          if (!doc || !isPlain(el)) return true;
          const place = Element.prototype.getBoundingClientRect.call(el), pad = name => parseFloat(style(el, name)) || 0;
          x -= place.left + get(Element, 'clientLeft', el) + pad('padding-left');
          y -= place.top + get(Element, 'clientTop', el) + pad('padding-top');
          el = Document.prototype.elementFromPoint.call(doc, x, y);
          continue;
        }
        const root = rootOf(el);
        if (!root) return !seesClosedRoots && local(el).includes('-');
        const next = ShadowRoot.prototype.elementFromPoint.call(root, x, y);
        if (!next || next === el || Node.prototype.getRootNode.call(next) !== root) return false;
        el = next;
      }
      return false;
    };
    if (op === 'drawn') {
      if (!document.hidden) await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
      return 'drawn';
    }
    try {
      if (op === 'menu') return `${menuAt(x, y) ? 'menu' : 'free'} ${scrollX} ${scrollY}`;
      if (op === 'field') {
        const now = focused(), kind = now ? kindOf(now.el) : 'none';
        globalThis.prosperField = kind === 'none' ? null : {mark, el: now.el, kind};
        return kind;
      }
      const now = held();
      if (op === 'holds') return now ? 'yes' : 'no';
      if (!now || Date.now() > by) return 'stale';
      return Document.prototype.execCommand.call(now.doc, 'insertText', false, text) ? 'typed' : 'stale';
    } catch { return op === 'menu' ? 'menu' : op === 'field' ? 'none' : 'stale'; }
    """
}

extension WebBlockCommands {
    /// #3520: the person acts on the page of block `id` from their iPhone. `document`: of the page whose picture they saw; nil: that is not
    /// known any more. `saw`: how the page stood in that picture, which a tap needs (#3672). `fits`: whether that iPhone may still act, asked before anything is sent and before each event.
    package func act(_ act: WebDeviceAct, on id: String, device: String, document: Int?, saw: WebDeviceStood?, fits: @escaping @MainActor () -> Bool) async -> WebDeviceActed {
        guard let owner = owners[id], let block = blocks.blocks[id], !block.crashed, !signIns.holds(id) else { return .noPage }
        let view = block.view, input = view.input
        if case .give = act.what {
            guard fits() else { return .ended }
            if input.isUsedHere { return .inUse }
            if input.phoneActs { return .busy }
            // Never what was used at the Mac since the iPhone was told.
            guard let told = owner.phoneTold, told.device == device, giveBack(id, as: told.count) else { return .stale }
            owner.phoneTold = nil
            return .done(field: nil, taken: false)
        }
        guard let document else { return .stale }
        let phone = WebInput.Phone(document: document, saw: saw, fits: fits), wasOn = owner.taking.isOn, before = owner.taking.count
        let answer: WebDeviceActed = switch act.what {
        case .tap(let point): await input.phoneTaps(at: point, phone)
        case .scroll(let point, let right, let down): await input.phoneScrolls(at: point, right: right, down: down, phone)
        case .text(let text, let mark): await input.phoneTypes(text, mark: mark, phone)
        case .key(let key, let mark): await input.phonePresses(key, mark: mark, phone)
        case .give: .stale
        }
        guard owners[id] === owner else { return answer }
        var field: WebDeviceField?, isOlder = false
        switch answer {
        case .done(let its, _): field = its
        case .older: isOlder = true
        default:
            // #3672: the page moved after it was taken for this tap, and nothing was pressed: it is as free as before.
            if case .tap = act.what, answer == .stale, !wasOn, let took = input.phoneTook, took > before { giveBack(id, as: took) }
            return answer
        }
        // A scroll takes nothing. Of the others only what they took: the Mac may have been used while they ran.
        var count = owner.taking.count
        if case .scroll = act.what {} else { count = input.phoneTook ?? count }
        owner.phoneTold = owner.taking.isOn ? (device, count) : nil
        return isOlder ? .older(taken: owner.taking.isOn) : .done(field: field, taken: owner.taking.isOn)
    }
}
