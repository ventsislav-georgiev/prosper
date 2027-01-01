import WebKit

/// Where a script of this target runs: the page shares only the DOM with it. From macOS 27 on it also sees the closed
/// shadow roots of a page, which stay closed for the page itself.
@MainActor struct WebWorld {
    let world: WKContentWorld, seesClosedRoots: Bool

    /// `closedRoots: false`: as on macOS 15 to 26.
    init(_ name: String, closedRoots: Bool = true) {
        if closedRoots, #available(macOS 27, *) {
            let configuration = WKContentWorld.Configuration()
            configuration.allowAccessingClosedShadowRoots = true
            (world, seesClosedRoots) = (WKContentWorld(configuration: configuration), true)
        } else {
            (world, seesClosedRoots) = (.world(name: name), false)
        }
    }
}

/// Asks the page, in a world of its own, whether a key on what has the focus can open a system menu or panel.
///
/// On macOS 15 to 26 nothing shows a closed shadow root. There the answer is yes when the active element cannot have the
/// focus itself (WebReaderScript.unseenFocus); the key of the two hosts that look as if they had it passes.
@MainActor enum WebFocus {
    /// A row sets the one of macOS 15 to 26.
    static var world = WebWorld("prosper-web-focus")
    /// The getters come from the prototypes: an element's name can stand in for a property. They work on a frame's nodes too.
    private static let source = """
    const get = (type, name, on) => Object.getOwnPropertyDescriptor(type.prototype, name).get.call(on);
    const attribute = (el, name) => Element.prototype.getAttribute.call(el, name);
    const HOSTS = \(WebReaderScript.hosts);
    \(WebReaderScript.unseenFocus)
    \(WebAgentHosts.script)
    const PANELS = ['date', 'time', 'datetime-local', 'month', 'week', 'color', 'file'], BUTTONS = ['button', 'submit', 'reset', 'image'];
    const type = el => get(HTMLInputElement, 'type', el), local = el => get(Element, 'localName', el), parent = el => get(Node, 'parentNode', el);
    // WebKit names no slot of a closed root, so that one is looked up from the slot's side.
    const slotOf = el => {
      const own = get(Element, 'assignedSlot', el), around = own ? null : parent(el);
      const root = around && get(Node, 'nodeType', around) === 1 && HOSTS.test(local(around)) ? get(Element, 'shadowRoot', around) : null;
      if (!root) return own;
      return [...DocumentFragment.prototype.querySelectorAll.call(root, 'slot')].find(s => HTMLSlotElement.prototype.assignedNodes.call(s).includes(el)) ?? null;
    };
    // A page's button in a slot: WebKit passes its click, a key's too, on to the control of a label in the component's root.
    const passesOn = button => {
      const own = Node.prototype.getRootNode.call(button);
      for (let e = button; e;) {
        const p = slotOf(e) ?? parent(e), kind = p && get(Node, 'nodeType', p);
        if (kind === 11) { e = 'host' in p ? get(ShadowRoot, 'host', p) : null; continue; }
        if (kind !== 1) return false;
        e = p;
        if (local(e) !== 'label' || Node.prototype.getRootNode.call(e) === own) continue;
        const control = get(HTMLLabelElement, 'control', e), name = control && local(control);
        if (name === 'select' || (name === 'input' && PANELS.includes(type(control)))) return true;
      }
      return false;
    };
    try {
      let el = get(Document, 'activeElement', document);
      while (el) {
        const name = get(Element, 'localName', el), root = HOSTS.test(name) ? get(Element, 'shadowRoot', el) : null;
        if (onlyFrames && !root && !['iframe', 'frame', 'object', 'embed'].includes(name)) return false;
        if (name === 'select') return true;
        if (name === 'input') {
          return PANELS.includes(type(el)) || (BUTTONS.includes(type(el)) && passesOn(el));
        }
        if (name === 'button') return passesOn(el);
        if (['iframe', 'frame', 'object', 'embed'].includes(name)) {
          // An embed never gives its document away.
          const frame = name === 'iframe' ? HTMLIFrameElement : name === 'frame' ? HTMLFrameElement : name === 'object' ? HTMLObjectElement : null;
          const inner = frame && get(frame, 'contentDocument', el);
          if (!inner || isNever(inner)) return true;
          el = get(Document, 'activeElement', inner);
        } else if (root) {
          el = get(ShadowRoot, 'activeElement', root);
        } else {
          return isFocusUnseen(el, name, attribute, e => get(HTMLElement, 'isContentEditable', e));
        }
      }
      return false;
    } catch { return true; }
    """

    @MainActor private final class Once {
        var waiting: CheckedContinuation<Result<Bool, WebReadFailure>, Never>?
        init(_ waiting: CheckedContinuation<Result<Bool, WebReadFailure>, Never>) { self.waiting = waiting }
        func answer(_ result: Result<Bool, WebReadFailure>) {
            waiting?.resume(returning: result)
            waiting = nil
        }
    }

    static func opensPanel(in view: WKWebView) async -> Result<Bool, WebReadFailure> { await asks(view, onlyFrames: false) }

    /// #3621: whether the focus is in a frame that cannot be read or is never for agents.
    static func isInFrame(of view: WKWebView) async -> Result<Bool, WebReadFailure> { await asks(view, onlyFrames: true) }

    private static func asks(_ view: WKWebView, onlyFrames: Bool) async -> Result<Bool, WebReadFailure> {
        await withCheckedContinuation { waiting in
            let once = Once(waiting)
            let clock = Task {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { once.answer(.failure(.unresponsive)) }
            }
            view.callAsyncJavaScript(source, arguments: ["seesClosedRoots": world.seesClosedRoots, "onlyFrames": onlyFrames], in: nil, in: world.world) { result in
                clock.cancel()
                switch result {
                case .success(let value): once.answer((value as? Bool).map { .success($0) } ?? .failure(.failed))
                case .failure: once.answer(.failure(.stale))
                }
            }
        }
    }
}
