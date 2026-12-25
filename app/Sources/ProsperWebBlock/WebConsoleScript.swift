import WebKit

/// #2968: hears what a page writes to its console, and its errors that nobody caught. No public call of WebKit tells of these.
///
/// Two scripts in every frame, both before any page code. `page` runs in the page's own world, puts a proxy around the
/// console's functions, makes a short text of each call and holds the newest 500 lines; the console's own function is always
/// called, with the same `this` and arguments. `hub` runs in our world. The two share one text node that is in no document, so
/// the page finds no name, handler or number of ours: it only sees that the functions are proxies. What a page writes is its own word, also
/// here: it can write what it likes.
///
/// While `hub` is off, `page` only passes the call on. It is off from the start, and in a frame that a snapshot does not read
/// for good. `WebConsole` turns it on, with a number (a turn) that comes back with every bundle.
///
/// Measured on macOS 27.2.1, 100,000 calls: console.log('x') 23 ms without and 40 ms with it, a new text each time 26 and
/// 52 ms, a new object each time 26 and 87 ms.
///
/// Known limits: a Proxy among the arguments runs its own traps while it is read, since no script can tell that a value is one; `document.open()`
/// takes the listeners for errors away.
enum WebConsoleScript {
    @MainActor static var scripts: [WKUserScript] {
        [WKUserScript(source: page, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page),
         WKUserScript(source: hub, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: WebPageNews.world)]
    }

    /// For the documents that start from now on; the last one added counts. True: a new page holds its lines until it is told whose they are.
    @MainActor static func starts(_ isHeld: Bool) -> WKUserScript {
        WKUserScript(source: "consoleLines.starts(\(isHeld))", injectionTime: .atDocumentStart, forMainFrameOnly: true, in: WebPageNews.world)
    }

    /// Everything it uses later is taken before the page can change it.
    static let page = #"""
    (() => {
      const W = window, C = console, O = Object, P = Proxy, E = Event, U = URL, clock = performance, call = Reflect.apply, keys = Reflect.ownKeys;
      const own = O.getOwnPropertyDescriptor, up = O.getPrototypeOf, isUp = O.prototype.isPrototypeOf, has = O.prototype.hasOwnProperty;
      const get = (type, name) => own(type.prototype, name).get;
      const now = Performance.prototype.now, send = EventTarget.prototype.dispatchEvent, listen = EventTarget.prototype.addEventListener, unlisten = EventTarget.prototype.removeEventListener;
      const slice = String.prototype.slice, find = String.prototype.indexOf, big = BigInt.asIntN, named = Symbol.prototype.toString;
      const isArray = Array.isArray, isView = ArrayBuffer.isView, viewLength = own(up(Uint8Array.prototype), 'length').get;
      const time = Date.prototype.getTime, iso = Date.prototype.toISOString, pattern = RegExp.prototype.toString, unboxed = String.prototype.valueOf;
      const maps = Map.prototype.entries, mapSize = get(Map, 'size'), mapNext = up(new Map().entries()).next;
      const sets = Set.prototype.values, setSize = get(Set, 'size'), setNext = up(new Set().values()).next;
      const type = get(Node, 'nodeType'), nodeName = get(Node, 'nodeName'), base = get(Node, 'baseURI'), local = get(Element, 'localName'), attribute = Element.prototype.getAttribute;
      const origin = get(U, 'origin'), path = get(U, 'pathname'), target = get(E, 'target');
      const thrown = get(ErrorEvent, 'error'), message = get(ErrorEvent, 'message'), file = get(ErrorEvent, 'filename'), line = get(ErrorEvent, 'lineno'), column = get(ErrorEvent, 'colno');
      const reason = get(PromiseRejectionEvent, 'reason'), domName = get(DOMException, 'name'), domMessage = get(DOMException, 'message');
      const plainProto = O.prototype, errorProto = Error.prototype;
      const MOST = 500, LONG = 2049, MEMBERS = 20, FAILED = '[could not be read]';

      // MARK: the text of a value. Only own members are looked at and no getter is called.
      const cut = (s, to = LONG) => s.length > to ? call(slice, s, [0, to]) : s;
      const nameOf = v => { const d = own(v, 'name'); return d && call(has, d, ['value']) && typeof d.value === 'string' ? cut(d.value, 100) : ''; };
      const isError = v => { if (call(isUp, errorProto, [v])) return true; const d = own(v, 'stack'); return !!d && call(has, d, ['value']) && typeof d.value === 'string'; };
      // What the page's own error class computes is left out. The browser's own DOMException has getters too, but those are not the page's code.
      const word = (v, name) => {
        for (let o = v, i = 0; o !== null && i < 10; i++, o = up(o)) {
          const d = own(o, name);
          if (d) return call(has, d, ['value']) && typeof d.value === 'string' ? cut(d.value) : '';
        }
        return '';
      };
      const native = (v, f) => { try { return cut(call(f, v, [])); } catch { return ''; } };
      const error = (v, isInner) => {
        const name = native(v, domName) || word(v, 'name') || 'Error', text = native(v, domMessage) || word(v, 'message'), stack = isInner ? '' : word(v, 'stack');
        return name + (text && ': ') + text + (stack && '\n') + stack;
      };
      const node = v => {
        if (call(type, v, []) !== 1) return call(nodeName, v, []);
        const id = call(attribute, v, ['id']);
        return '<' + call(local, v, []) + (id ? ' id="' + cut(id, 100) + '"' : '') + '>';
      };
      const list = (open, close, size, each) => {
        let out = open, n = 0;
        for (; n < size && n < MEMBERS && out.length < LONG; n++) out += (n ? ', ' : '') + each(n);
        return out + (n < size ? (n ? ', ' : '') + '… ' + (size - n) + ' more' : '') + close;
      };
      const member = (v, key, around) => {
        const d = own(v, key);
        return !d ? 'empty' : call(has, d, ['value']) ? words(d.value, around) : '[getter]';
      };
      const object = (v, around) => {
        let depth = 0;
        for (let a = around; a; a = a.up, depth++) if (a.v === v) return '[cycle]';
        const inner = {__proto__: null, v, up: around}, isDeep = depth >= 2;
        if (isArray(v)) return isDeep ? '[…]' : list('[', ']', own(v, 'length').value, i => member(v, i, inner));
        const proto = up(v);
        let kind = '';
        if (proto !== null && proto !== plainProto) {
          let isNode = true;
          try { call(type, v, []); } catch { isNode = false; }
          if (isNode) return node(v);
          if (isError(v)) return error(v, depth > 0);
          const maker = own(proto, 'constructor');
          kind = maker && call(has, maker, ['value']) && typeof maker.value === 'function' ? nameOf(maker.value) : '';
          if (isView(v)) return kind === 'DataView' ? kind : kind + '(' + call(viewLength, v, []) + ')';
          switch (kind) {
            case 'Date': return call(time, v, []) === call(time, v, []) ? call(iso, v, []) : 'Invalid Date';
            case 'RegExp': return call(pattern, v, []);
            case 'String': return cut(call(unboxed, v, []));
            case 'Map': case 'Set': {
              const isMap = kind === 'Map', size = call(isMap ? mapSize : setSize, v, []), all = call(isMap ? maps : sets, v, []);
              return kind + '(' + size + ')' + (isDeep ? '' : list(' {', '}', size, () => {
                const item = call(isMap ? mapNext : setNext, all, []).value;
                return isMap ? words(item[0], inner) + ' => ' + words(item[1], inner) : words(item, inner);
              }));
            }
            case 'Object': kind = '';
          }
        }
        if (isDeep) return (kind && kind + ' ') + '{…}';
        const names = keys(v);
        let out = (kind && kind + ' ') + '{', n = 0;
        for (let i = 0; i < names.length; i++) {
          const key = names[i], d = own(v, key);
          if (!d || !d.enumerable) continue;
          if (n === MEMBERS || out.length >= LONG) { out += ', …'; break; }
          out += (n++ ? ', ' : '') + (typeof key === 'symbol' ? '[' + cut(call(named, key, []), 100) + ']' : cut(key, 100)) + ': ' + member(v, key, inner);
        }
        return out + '}';
      };
      const words = (v, around = null) => {
        switch (typeof v) {
          case 'string': return around ? '"' + cut(v) + '"' : cut(v);
          case 'undefined': return 'undefined';
          case 'bigint': return big(4096, v) === v ? `${v}` : '[large bigint]';
          case 'symbol': return cut(call(named, v, []));
          case 'function': return '[function ' + nameOf(v) + ']';
          case 'object': return v === null ? 'null' : object(v, around);
          default: return `${v}`;
        }
      };
      const safe = v => { try { return words(v); } catch { return FAILED; } };
      const all = (args, i = 0) => {
        let out = '', isFirst = true;
        if (args.length > i + 1 && typeof args[i] === 'string' && call(find, args[i], ['%']) >= 0) {
          const form = cut(args[i++]);
          let from = 0, at;
          while ((at = call(find, form, ['%', from])) >= 0 && out.length < LONG) {
            const kind = call(slice, form, [at + 1, at + 2]);
            out += call(slice, form, [from, at]);
            from = at + 2;
            if (kind === '%') out += '%';
            else if (kind && call(find, 'sdifoOc', [kind]) >= 0 && i < args.length) { const v = args[i++]; if (kind !== 'c') out += safe(v); }
            else out += '%' + kind;
          }
          out += call(slice, form, [from]);
          isFirst = false;
        }
        for (; i < args.length && out.length < LONG; i++) { out += (isFirst ? '' : ' ') + safe(args[i]); isFirst = false; }
        return cut(out);
      };

      // MARK: what is held until it is handed over: the newest MOST lines
      const hand = new Text('');
      const setData = own(CharacterData.prototype, 'data').set;
      let ring = {__proto__: null}, total = 0, isOn = false, isAnnounced = false, isBusy = false;
      const clear = () => { ring = {__proto__: null}; total = 0; isAnnounced = false; };
      const note = (level, make) => {
        if (!isOn || isBusy) return;
        isBusy = true;
        try {
          const text = make();
          if (text === null) return;
          const last = total ? ring[(total - 1) % MOST] : null;
          if (last && last.level === level && last.text === text) last.count++;
          else ring[total++ % MOST] = {__proto__: null, level, text, at: call(now, clock, []) / 1000, count: 1};
          if (!isAnnounced) { isAnnounced = true; call(send, hand, [new E('some')]); }
        } catch {} finally { isBusy = false; }
      };
      const on = (what, name, f) => call(listen, what, [name, f, true]);
      on(hand, 'on', () => { isOn = true; clear(); });
      on(hand, 'off', () => { isOn = false; clear(); });
      on(hand, 'give', () => {
        let out = '';
        if (total) {
          const from = total > MOST ? total - MOST : 0;
          out = from + ':';
          for (let i = from; i < total; i++) {
            const l = ring[i % MOST];
            out += l.level + ' ' + l.count + ' ' + l.at + ' ' + l.text.length + ':' + l.text;
          }
        }
        clear();
        call(setData, hand, [out]);
      });

      const wrap = (name, level, make) => {
        const f = C[name];
        if (typeof f !== 'function') return;
        C[name] = new P(f, {__proto__: null, apply: (f, self, args) => {
          try { note(level, () => make(args)); } catch {}
          return call(f, self, args);
        }});
      };
      const plain = args => args.length ? all(args) : null;
      for (const name of ['error', 'warn', 'info', 'log', 'debug']) wrap(name, name, plain);
      for (const name of ['dir', 'table', 'group', 'groupCollapsed']) wrap(name, 'log', plain);
      wrap('trace', 'log', args => 'Trace' + (args.length ? ': ' + all(args) : ''));
      wrap('assert', 'error', args => args[0] ? null : 'Assertion failed' + (args.length > 1 ? ': ' + all(args, 1) : ''));

      on(W, 'error', e => {
        if (!isOn || !e.isTrusted) return;
        const from = call(target, e, []);
        if (from !== W) return note('error', () => {
          const text = call(attribute, from, ['src']) || call(attribute, from, ['href']) || call(attribute, from, ['data']) || '';
          let address = '';
          try { const u = new U(text, call(base, from, [])); address = call(origin, u, []) === 'null' ? '' : call(origin, u, []) + call(path, u, []); } catch {}
          return 'could not load <' + call(local, from, []) + '>' + (address && ' ') + address;
        });
        note('uncaught', () => {
          const v = call(thrown, e, []), place = call(file, e, []) + ':' + call(line, e, []) + ':' + call(column, e, []);
          const text = typeof v === 'object' && v !== null ? safe(v) : call(message, e, []);
          return cut(text) + '\n' + place;
        });
      });
      // WebKit's own event of this kind says isTrusted: false (measured on macOS 27.2.1).
      on(W, 'unhandledrejection', e => note('uncaught', () => safe(call(reason, e, []))));

      // The app's script, which the page cannot reach, gets the node; which of the two runs first is WebKit's. No page code has run yet.
      const meet = () => call(send, W, [new MouseEvent('consolehand', {__proto__: null, relatedTarget: hand})]);
      on(W, 'consoleask', meet);
      on(hand, 'met', () => call(unlisten, W, ['consoleask', meet, true]));
      meet();
    })();
    """#

    /// Hands over at most 10 times a second, and once a second when lines were lost. The first line goes out at once.
    static let hub = #"""
    (() => {
      let hand = null, state = 'off', turn = 0, timer = 0, last = -Infinity, gap = 100, after = 0;
      const say = name => hand?.dispatchEvent(new Event(name));
      const give = () => {
        if (state !== 'on' || !hand) return;
        say('give');
        const text = hand.data;
        if (!text) return;
        hand.data = '';
        last = performance.now();
        gap = text.startsWith('0:') ? 100 : 1000;
        webkit.messageHandlers.console.postMessage([turn, after, text]);
      };
      const some = () => {
        if (state !== 'on' || timer) return;
        const wait = last + gap - performance.now();
        if (wait <= 0) return give();
        timer = setTimeout(() => { timer = 0; give(); }, wait);
      };
      const meet = e => {
        if (!(e.relatedTarget instanceof Text)) return;
        e.stopImmediatePropagation();
        removeEventListener('consolehand', meet, true);
        hand = e.relatedTarget;
        hand.addEventListener('some', some);
        say('met');
        if (state !== 'off') say('on');
      };
      addEventListener('consolehand', meet, true);
      const each = (w, f) => {
        if (w.consoleLines) f(w.consoleLines);
        for (let i = 0; i < w.length; i++) {
          let inner = null;
          try { if (w[i].document) inner = w[i]; } catch {}
          if (inner) each(inner, f);
        }
      };
      globalThis.consoleLines = {
        // A page that starts now holds its lines until the app says whose they are.
        starts: isHeld => { state = isHeld ? 'held' : 'off'; say(isHeld ? 'on' : 'off'); },
        now: () => ({ state, turn }),
        turns: (to, keeps) => {
          const isKept = keeps && state === 'held';
          (turn = to, state = to ? 'on' : 'off');
          if (!isKept) say(state);
          give();
        },
        give,
        set: (to, keeps) => each(window, l => l.turns(to, keeps)),
        all: () => each(window, l => l.give()),
      };
      if (window !== top) try {
        let w = window;
        while (w !== top) { w = w.parent; if (!w.document) throw 0; }
        after = performance.timeOrigin - top.performance.timeOrigin;
        ({ state, turn } = top.consoleLines.now());
      } catch { state = 'off'; }
      dispatchEvent(new Event('consoleask'));
    })();
    """#
}
