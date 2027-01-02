/// #2823: the script of WebReader. Its arguments are `op` (snapshot, changes, selection, point, pick, step, pick present, locate, focused, choices, choose, places, shows, listed, known), `snapshot`,
/// `max`, `element`, `scroll`, `keep`, `seesClosedRoots`, `x`, `y`, `hasPlace`, `to` (next, previous, out), `by`, `refs`, `since`,
/// `sinceCount`, `before`, `hold` (0: none), `choice` ({options: [{label, nth}]} or {value}), `mark`, `most` and `wanted`; it answers JSON, or "stale" / "failed".
///
/// The page shares only the DOM with this world, but there an element's name can stand in for a property: a form's
/// `<input name=firstChild>` replaces form.firstChild, `<img name=body>` replaces document.body. So every property and
/// method is taken from its prototype and never read off a page's node.
///
/// Names: a plain subset of the accessible name rules, first one that is not empty: aria-labelledby (visible text only),
/// aria-label, <label>, a button input's value, alt, the content (button, link, heading, tab, option and the like),
/// title, placeholder. Not done: names from CSS content, from a legend, caption or figcaption, and the values of
/// controls inside a name.
///
/// Secret, so only `filled` is given: passwords, one-time codes, card fields, what is drawn as dots, and every input that was
/// a password field when a call met it. A limit: one the page switched to text before the first call that met it reads as text.
///
/// #2826: a checkbox or radio that is not shown itself is listed when one of its labels is: that is how most drawn
/// switches are made, and a click on the label switches it, also when it is display:none.
///
/// #2962: an upload field that nobody can see is one node at the place of its first shown label with a word or a drawing in
/// it (uploadBy). Not known: a button that opens the field by script, because nothing in the page says so.
///
/// #2956: with no label, a checkbox, a radio, a file, date or colour field or a list with opacity 0 is listed when it lies
/// over a drawing of its own (drawingOf): something close to it in the page is visible, at least half of that is under the
/// control, and the page gives a click there to the control. Where the view does not show it the page cannot be asked, so
/// there the drawing alone decides. Not found: a drawing further away in the page than that, a text field (many of those are
/// traps for robots), and what only something outside its frame covers. A drawn part with role=switch that stands for a real
/// box is not listed beside it (realBox).
///
/// Closed shadow roots are read like open ones from macOS 27 on. A limit on macOS 15 to 26: a closed root cannot be seen, so
/// a list in it is not either, and the element around it is found as any other.
///
/// The page can notice a call: WebKit runs a script given to it as if the person had acted, so afterwards the page reads
/// navigator.userActivation.hasBeenActive as true. Measured: isActive was never true for the page's own code after a call,
/// and sound still did not start.
///
/// Text is cleaned: bidi controls, zero-width characters (the joiners stay, scripts and emoji need them), soft hyphens,
/// variation selectors, blank Hangul letters and tag characters go; control characters and runs of white space become one
/// space; a lone surrogate becomes U+FFFD.
package enum WebReaderScript {
    /// The names of what can have a shadow root of the page's own. A world that sees closed roots also sees WebKit's inside
    /// every <input>, and that is none of the page's.
    static let hosts = "/-|^(article|aside|blockquote|body|div|footer|h[1-6]|header|main|nav|p|section|span)$/"
    /// macOS 15 to 26 show no closed root. There, something in a root of the active element has the focus when that element
    /// cannot have it itself. Two hosts look like one that has it: one with a tabindex (or contenteditable) of its own, and
    /// body. For the first, a selection is also held against the text that is seen (isUnseenIn). body as the host stays open:
    /// it is the active element of every page where nothing has the focus, so a card selected in a closed root of body is read.
    /// Open too: a selection inside a closed root while the focus is elsewhere, with a code editor (contenteditable) in it;
    /// a refusal at every host would take the plain words of such roots along.
    /// Needs HOSTS and `seesClosedRoots` around it; WebFocus asks the same.
    static let unseenFocus = #"""
    const isFocusUnseen = (el, name, attribute, editable) => !seesClosedRoots && HOSTS.test(name) && name !== 'body'
      && !(/^\s*[+-]?\d/.test(attribute(el, 'tabindex') ?? '') || (attribute(el, 'contenteditable') !== null && editable(el)));
    """#
    package static let source = #"""
    try {
      const START = performance.now();
      const get = (C, k) => { const f = Object.getOwnPropertyDescriptor(C.prototype, k).get; return o => Reflect.apply(f, o, []); };
      const fn = (C, k) => { const f = C.prototype[k]; return (o, ...a) => Reflect.apply(f, o, a); };
      const type = get(Node, 'nodeType'), parent = get(Node, 'parentNode'), first = get(Node, 'firstChild'), next = get(Node, 'nextSibling');
      const last = get(Node, 'lastChild'), previous = get(Node, 'previousSibling'), scrollH = get(Element, 'scrollHeight');
      const scrolledX = get(Element, 'scrollLeft'), scrolledY = get(Element, 'scrollTop'), scrollBack = fn(Element, 'scrollTo');
      const owner = get(Node, 'ownerDocument'), base = get(Node, 'baseURI'), rootOf = fn(Node, 'getRootNode'), textOf = get(Node, 'textContent');
      const local = get(Element, 'localName'), space = get(Element, 'namespaceURI'), attribute = fn(Element, 'getAttribute');
      const anyShadow = get(Element, 'shadowRoot'), slotOf = get(Element, 'assignedSlot'), matches = fn(Element, 'matches');
      const rect = fn(Element, 'getBoundingClientRect'), rects = fn(Element, 'getClientRects');
      const nearest = fn(Element, 'closest'), queryAll = fn(Element, 'querySelectorAll'), contains = fn(Node, 'contains');
      const query = fn(Element, 'querySelector'), scrollTo = fn(Element, 'scrollIntoView');
      const borderX = get(Element, 'clientLeft'), borderY = get(Element, 'clientTop');
      const offsetW = get(HTMLElement, 'offsetWidth'), offsetH = get(HTMLElement, 'offsetHeight'), editable = get(HTMLElement, 'isContentEditable');
      const data = get(CharacterData, 'data'), assigned = fn(HTMLSlotElement, 'assignedNodes'), host = get(ShadowRoot, 'host');
      const top = get(Document, 'documentElement'), windowOf = get(Document, 'defaultView');
      const inputType = get(HTMLInputElement, 'type'), chosen = get(HTMLSelectElement, 'selectedOptions');
      const values = {__proto__: null, input: get(HTMLInputElement, 'value'), textarea: get(HTMLTextAreaElement, 'value'), select: get(HTMLSelectElement, 'value')};
      const labels = {__proto__: null, input: get(HTMLInputElement, 'labels'), textarea: get(HTMLTextAreaElement, 'labels'), select: get(HTMLSelectElement, 'labels')};
      const controlOf = get(HTMLLabelElement, 'control');
      // No prototype on a table that is looked up by a name the page wrote: <constructor> would be found in it.
      const documents = {__proto__: null, iframe: get(HTMLIFrameElement, 'contentDocument'), frame: get(HTMLFrameElement, 'contentDocument')};
      const of = (root, inDocument, inShadow) => type(root) === 9 ? inDocument(root) : inShadow(root);
      const activeIn = root => of(root, get(Document, 'activeElement'), get(ShadowRoot, 'activeElement'));
      const at = (root, x, y) => of(root, r => fn(Document, 'elementFromPoint')(r, x, y), r => fn(ShadowRoot, 'elementFromPoint')(r, x, y));
      const byID = (root, id) => type(root) === 9 ? fn(Document, 'getElementById')(root, id)
        : type(root) === 11 ? fn(DocumentFragment, 'getElementById')(root, id) : null;
      const labelsUnder = root => of(root, r => fn(Document, 'querySelectorAll')(r, 'label'), r => fn(ShadowRoot, 'querySelectorAll')(r, 'label'));

      const HOSTS = \#(hosts), shadow = el => HOSTS.test(local(el)) ? anyShadow(el) : null;
      \#(unseenFocus)

      // The HTML name, 'svg-a' for a link in a drawing, '' for the rest: an <input> made as SVG is not an input.
      const tag = el => {
        const s = space(el), n = local(el);
        return s === 'http://www.w3.org/1999/xhtml' ? n : s === 'http://www.w3.org/2000/svg' && n === 'a' ? 'svg-a' : '';
      };
      const attr = (el, k) => (attribute(el, k) ?? '').slice(0, 4000);
      const has = (el, k) => attribute(el, k) !== null;
      \#(WebAgentHosts.script)
      // #3621: a frame that is never for agents is as one that cannot be read, also when the page could.
      const frameDocument = el => { const d = documents[tag(el)]?.(el) ?? null; return d && isNever(d) ? null : d; };

      const clean = s => s.replace(/[\u00AD\u061C\u200B\u200E\u200F\u202A-\u202E\u2060-\u2069\uFEFF\uFE00-\uFE0F\u115F\u1160\u3164\uFFA0\u{E0000}-\u{E007F}\u{E0100}-\u{E01EF}]/gu, '')
        .replace(/\p{Cs}/gu, '\uFFFD').replace(/[\p{Cc}\s]+/gu, ' ');
      const cut = (s, n) => s.length <= n ? s : s.slice(0, n - 1).replace(/[\uD800-\uDBFF]$/, '') + '…';
      const field = (s, n = 500) => cut(clean(String(s).trimStart().slice(0, 4 * n)).trim(), n);
      const address = (url, from) => {
        try {
          const u = new URL(url, from);
          return /^https?:$/.test(u.protocol) ? cut(u.origin + u.pathname, 2000) : cut(u.protocol, 40);
        } catch { return ''; }
      };

      // The work of one call is bounded in elements and in time; what is over it is left out and reported as truncated.
      let left = 50000, stopped = false;
      const spend = (n = 1) => {
        const old = left;
        left -= n;
        if (left < 0 || (Math.floor(old / 64) !== Math.floor(left / 64) && performance.now() - START > 400)) stopped = true;
        return !stopped;
      };

      // Every password field a call met, so that one the page switches to text later stays secret.
      const PASSWORDS = Symbol.for('passwords'), passwords = globalThis[PASSWORDS] ??= new WeakSet();
      const meet = el => { if (tag(el) === 'input' && inputType(el) === 'password') passwords.add(el); };
      // Drawn as dots.
      const isMasked = el => getComputedStyle(el).webkitTextSecurity !== 'none';

      // MARK: the tree as it is drawn: shadow roots, slots and same-origin frames in place.

      const summaryOf = details => query(details, ':scope > summary');
      const closed = el => tag(el) === 'details' && !has(el, 'open');
      const children = el => {   // [first child to follow by nextSibling, or null; a list, or null]
        const frame = frameDocument(el), root = shadow(el);
        if (frame) return [null, [top(frame)].filter(Boolean)];
        if (closed(el)) return [null, [summaryOf(el)].filter(Boolean)];
        if (root) return [first(root), null];
        const given = tag(el) === 'slot' ? assigned(el) : [];
        return given.length ? [null, given] : [first(el), null];
      };
      // WebKit does not name the slot of a closed root, so that one is looked up from the slot's side.
      const slotsIn = new Map();
      const slotFor = el => {
        const own = slotOf(el), around = own ? null : parent(el), root = around && type(around) === 1 ? shadow(around) : null;
        if (!root) return own;
        if (!slotsIn.has(root)) {
          const known = new Map();
          for (const slot of fn(ShadowRoot, 'querySelectorAll')(root, 'slot')) if (tag(slot) === 'slot') for (const node of assigned(slot)) known.set(node, slot);
          slotsIn.set(root, known);
        }
        return slotsIn.get(root).get(el) ?? null;
      };
      const up = el => {
        const p = slotFor(el) ?? parent(el);
        if (!p || type(p) === 1) return p;
        if (type(p) === 11) return 'host' in p ? host(p) : null;
        return windowOf(p)?.frameElement ?? null;
      };
      const chain = el => { const out = []; for (let e = el; e; e = up(e)) out.push(e); return out; };

      // Cut to nothing by its own clip or clip-path, as the usual "for screen readers only" styles do.
      const isCut = s => {
        const [t, r, b, l] = /^rect\((.*)\)$/.exec(s.clip)?.[1].split(/[, ]+/).map(parseFloat) ?? [];
        const [c, d = c, e = c, f = d] = /^inset\(([\d.% a-z]+)/.exec(s.clipPath)?.[1].split('round')[0].trim().split(' ')
          .map(k => k.endsWith('%') ? parseFloat(k) : 0) ?? [];
        return (['absolute', 'fixed'].includes(s.position) && (r <= l || b <= t)) || c + e >= 100 || d + f >= 100;
      };

      // null: neither it nor anything inside it is visible. isDrawn: something else shows it, so opacity 0 does not count.
      const look = (el, isDrawn = false) => {
        const name = tag(el);
        if (['script', 'style', 'noscript', 'template'].includes(name) || attr(el, 'aria-hidden') === 'true') return null;
        const s = getComputedStyle(el);
        if (s.display === 'none' || (parseFloat(s.opacity) === 0 && !isDrawn)) return null;
        const r = rect(el), empty = !(r.width > 0 && r.height > 0);
        const clips = s.display !== 'contents' && s.overflow !== 'visible' && name !== 'html' && name !== 'body';
        return {
          visible: s.visibility === 'visible', shown: s.visibility === 'visible' && !empty,
          inline: s.display === 'inline' || s.display === 'contents', masked: s.webkitTextSecurity !== 'none',
          open: !(empty && (clips || name in documents)) && s.contentVisibility !== 'hidden' && !(name in documents && s.visibility !== 'visible'),
          tiny: r.width <= 1 || r.height <= 1, away: () => (clips && (r.width <= 1 || r.height <= 1)) || isCut(s),
        };
      };

      // MARK: a checkbox or radio that only its label shows

      const isBox = el => tag(el) === 'input' && ['checkbox', 'radio'].includes(inputType(el));
      // Whether nothing around an element hides it. Kept for all it passes, so many boxes in one place cost one way up.
      const reached = new Map();
      const isReached = el => {
        const met = [];
        let ok = true;
        for (let e = el; e && ok; e = up(e)) {
          if (reached.has(e)) { ok = reached.get(e); break; }
          met.push(e);
          const p = up(e), seen = p && look(p);
          if (p) ok = !!seen?.open && !seen.away() && !(closed(p) && summaryOf(p) !== e);
        }
        for (const e of met) reached.set(e, ok);
        return ok;
      };
      const isSeen = (el, seen = look(el)) => !!seen?.shown && !seen.tiny && !seen.away() && isReached(el);
      // Read once for a whole root: input.labels looks through all of it for each input.
      const labelsOf = new Map();
      const shownLabels = (el, hidden) => {
        const root = rootOf(el);
        let known = labelsOf.get(root);
        if (!known) {
          labelsOf.set(root, known = new Map());
          let n = 0;
          for (const label of labelsUnder(root)) {
            if (++n % 64 === 0 && performance.now() - START > 400) { stopped = true; break; }
            const c = tag(label) === 'label' ? controlOf(label) : null;
            if (c) known.has(c) ? known.get(c).push(label) : known.set(c, [label]);
          }
        }
        return (known.get(el) ?? []).slice(0, 10).filter(l => !(hidden && contains(hidden, l)) && (isSeen(l) || piecesOf(l).length > 0));
      };

      // MARK: what is drawn where a control is (#2956)

      const isClear = c => /^transparent$|^rgba\(.*, 0\)$|\/ 0\)$/.test(c);
      const paints = s => !isClear(s.backgroundColor) || s.backgroundImage !== 'none' || s.boxShadow !== 'none'
        || ['Top', 'Right', 'Bottom', 'Left'].some(k => parseFloat(s[`border${k}Width`]) > 0 && !isClear(s[`border${k}Color`]));
      // Whether an element puts anything on the page itself, besides its text.
      const isDrawing = e => isPicture(e) || tag(e) in values || tag(e) === 'button' || paints(getComputedStyle(e))
        || ['::before', '::after'].some(k => {
          const s = getComputedStyle(e, k);
          return !['none', 'normal'].includes(s.content) && (s.content !== '""' || paints(s));
        });
      const textRect = node => { fn(Range, 'selectNodeContents')(range, node); return fn(Range, 'getBoundingClientRect')(range); };
      // Some places of what is drawn in a label that has no box of its own: display: contents, or an inline one around blocks.
      const piecesOf = label => {
        const seen = look(label);
        return !seen?.inline || seen.away() || !isReached(label) ? [] : drawnIn(label);
      };
      const drawnIn = label => {
        const out = [];
        walk(label, {
          done: () => out.length >= 6,
          text: (piece, frame, node) => { if (node) out.push(textRect(node)); },
          enter: (e, seen) => {
            if (e === label) return null;
            if (tag(e) in values) return false;
            if (!seen.shown || seen.tiny || seen.away() || !isDrawing(e)) return null;
            out.push(rect(e));
            return false;
          },
          leave: () => {},
        });
        return out;
      };
      const shared = (a, b) => {
        const x = Math.max(a.x, b.x), y = Math.max(a.y, b.y);
        return {x, y, width: Math.min(a.x + a.width, b.x + b.width) - x, height: Math.min(a.y + a.height, b.y + b.height) - y};
      };
      const isField = el => tag(el) === 'select' || (tag(el) === 'input' && (inputType(el) === 'file' || PICKERS.includes(inputType(el))));
      const isFaint = e => { const s = getComputedStyle(e); return parseFloat(s.opacity) === 0 && s.display !== 'none'; };
      // The box or field that is all there is in this part. A menu or dialog that faded away has more in it.
      const loneIn = part => {
        for (let e = part, n = 0; n < 5 && !(tag(e) in documents); n++) {
          if (tag(e) in values) return isBox(e) || isField(e) ? e : null;
          const [node, list] = children(e);
          let only = null;
          for (let c = list ? list[0] : node, i = 0; c; c = list ? list[++i] : next(c)) {
            if (!spend()) return null;
            if (type(c) !== 1 && !(type(c) === 3 && data(c).trim())) continue;
            if (only || type(c) === 3) return null;
            only = c;
          }
          if (!only) return null;
          e = only;
        }
        return null;
      };
      // Whether something around an element that scrolls or clips has moved this place out of what it shows.
      const isScrolledOut = (el, x, y) => {
        for (let e = up(el); e && !['html', 'body'].includes(tag(e)) && !(tag(e) in documents); e = up(e)) {
          if (getComputedStyle(e).overflow === 'visible') continue;
          const r = rect(e);
          if (x < r.x || y < r.y || x > r.x + r.width || y > r.y + r.height) return true;
        }
        return false;
      };
      // Where a control with opacity 0 lies over its drawing, or null. isAsked: also ask the page who gets a click there.
      const drawingOf = (el, isAsked = true) => {
        if (!isBox(el) && !isField(el)) return null;
        const unseen = [];
        let part = null;
        for (let e = el, n = 0; e && n < 5 && loneIn(e) === el; e = up(e), n++) { unseen.push(e); if (isFaint(e)) part = e; }
        if (!part || !isReached(part) || getComputedStyle(el).pointerEvents === 'none') return null;
        unseen.length = unseen.indexOf(part) + 1;
        const isThere = unseen.every((e, i) => { const s = look(e, true); return s?.open && !s.away() && (i > 0 || (s.shown && !s.tiny)); });
        if (!isThere) return null;
        let box = rect(el), found = null, few = 40, holder = null;
        const take = r => {
          const both = shared(r, box);
          if (both.width > 3 && both.height > 3 && 2 * both.width * both.height >= r.width * r.height) found ??= both;
        };
        const search = {
          done: () => !!found || few < 0,
          text: (piece, frame, node) => { if (node) take(textRect(node)); },
          enter: (e, seen) => {
            few--;
            const r = rect(e), both = shared(r, box);
            if (seen.shown && !(both.width > 0 && both.height > 0)) return false;
            if (seen.shown && !seen.away() && isDrawing(e)) take(r);
            return found ? false : null;
          },
          leave: () => {},
        };
        for (let inner = part, p = up(part), n = 0; p && n < 3 && !found && !(tag(p) in documents); inner = p, p = up(p), n++) {
          const seen = look(p);
          if (/hidden|clip/.test(getComputedStyle(p).overflow) && !['html', 'body'].includes(tag(p))) box = shared(rect(p), box);
          for (const side of [next, previous]) {
            for (let c = side(inner), i = 0; c && i < 8 && !search.done(); c = side(c), i++) {
              if (type(c) !== 3) walk(c, search);
              else if (seen.visible && !seen.masked && data(c).trim() && drawn(c)) take(textRect(c));
            }
          }
          if (!found && seen.shown && isDrawing(p)) take(rect(p));
          holder = p;
        }
        if (!found) return null;
        if (isAsked) {
          if (!spend(8)) return null;
          const x = found.x + found.width / 2, y = found.y + found.height / 2, there = hit(x, y, owner(el));
          const first = there && chain(there).find(e => e === el || isControl(e));
          if (there && first !== el && !(first && labelled(first) === el) && !isScrolledOut(el, x, y)) return null;
        }
        // What to scroll to. Not the control: it can be larger than what cuts it off, and that would scroll the drawing away.
        for (let p = up(holder), n = 0; p && n < 3 && !['html', 'body'].includes(tag(p)) && !(tag(p) in documents); p = up(p), n++) {
          const r = rect(p);
          if (/hidden|clip/.test(getComputedStyle(p).overflow) && r.width <= 4 * box.width && r.height <= 4 * box.height) holder = p;
        }
        return {box, parts: [found], unseen: new Set(unseen), holder};
      };
      // MARK: an upload field that only its label shows (#2962)

      const isUpload = el => tag(el) === 'input' && inputType(el) === 'file';
      // Moved to where nobody gets: before the start of the page, or out of something around it that cuts it off and has no scroll bar.
      const isOut = el => {
        const doc = owner(el), w = windowOf(doc), r = rect(el);
        let position = getComputedStyle(el).position;
        const isFixed = position === 'fixed', x = r.x + (isFixed ? 0 : w.scrollX), y = r.y + (isFixed ? 0 : w.scrollY);
        if (y + r.height <= 0 || (getComputedStyle(top(doc)).direction === 'rtl' ? x >= w.innerWidth : x + r.width <= 0)) return true;
        for (let e = up(el); e && position !== 'fixed' && !['html', 'body'].includes(tag(e)) && !(tag(e) in documents); e = up(e)) {
          const s = getComputedStyle(e);
          if (s.display === 'contents' || (position === 'absolute' && s.position === 'static')) continue;   // not what it is placed in
          position = s.position;
          if (!/^(hidden|clip)( (hidden|clip))?$/.test(s.overflow)) continue;
          const both = shared(rect(e), r);
          if (!(both.width > 0 && both.height > 0)) return true;
        }
        return false;
      };
      // The shown labels that stand for an upload field nobody can see; the first is its place. [] for one that can be seen, one
      // over its drawing, and everything else.
      const uploads = new Map();
      const uploadBy = el => {
        if (!isUpload(el)) return [];
        if (!uploads.has(el)) {
          const seen = isSeen(el), out = seen && isOut(el);
          uploads.set(el, (seen && !out) || nearest(el, '[aria-hidden=true]') || drawingOf(el) ? []
            : shownLabels(el).filter(l => (isDrawing(l) || drawnIn(l).length > 0) && !(out && isOut(l))));
        }
        return uploads.get(el);
      };

      // The real box that a part with role=checkbox, radio or switch stands for: the one of the label it is or is in, else the
      // hidden one inside it. Not a button or link: a click on those does not go on to the label.
      const isTwin = e => !['input', 'button', 'a', 'summary'].includes(tag(e)) && ['checkbox', 'radio', 'switch'].includes(role(e));
      const realBox = e => {
        if (!isTwin(e)) return null;
        const label = nearest(e, 'label'), control = label && tag(label) === 'label' ? controlOf(label) : null;
        if (control) return isBox(control) && (label === e || [...queryAll(label, '[role]')].filter(isTwin).length === 1) ? control : null;
        const inside = [...queryAll(e, 'input')].filter(isBox);
        return inside.length === 1 && !isSeen(inside[0]) ? inside[0] : null;
      };
      const isListed = box => !nearest(box, '[aria-hidden=true]') && (isSeen(box) || shownLabels(box).length > 0 || !!drawingOf(box));
      // What the page calls the part that stands for a box without a name.
      const twinName = box => {
        const near = [...shownLabels(box).flatMap(l => [l, ...queryAll(l, '[role]')]), ...chain(box).slice(1, 4)].find(e => realBox(e) === box);
        return near ? named(near, role(near), '') : '';
      };

      const range = new Range();
      const drawn = node => { fn(Range, 'selectNodeContents')(range, node); const r = fn(Range, 'getBoundingClientRect')(range); return r.width > 0 && r.height > 0; };

      // Not recursive, so depth costs no stack. enter answers false to stay out, else what leave gets back.
      const walk = (root, on) => {
        const stack = [];
        const visit = node => {
          const t = type(node);
          if ((t !== 1 && t !== 3) || !spend()) return;
          if (t === 3) {
            const raw = data(node), text = raw.trimStart();
            if (text === '') on.blank ? on.blank(node, stack.at(-1)) : on.text(' ', null);
            else if (stack.at(-1)?.seen.visible && drawn(node)) {
              if (stack.at(-1).seen.masked) on.masked?.(node);
              else on.text((text.length < raw.length ? ' ' : '') + text.slice(0, 2000), stack.at(-1), node);
            }
            return;
          }
          if (on.skips?.(node)) return;
          meet(node);
          const seen = look(node);
          if (!seen) { on.unseen?.(node); return; }
          const token = on.enter(node, seen);
          if (token === false) return;
          if (!seen.open) on.unseen?.(node);
          const [node1, list] = seen.open ? children(node) : [null, null];
          stack.push({node, seen, token, next: node1, list, i: 0});
        };
        visit(root);
        while (stack.length && !stopped && !on.done?.()) {
          const f = stack.at(-1);
          const child = f.list ? f.list[f.i++] : f.next;
          if (!child) { stack.pop(); on.leave(f.node, f.seen, f.token); continue; }
          if (!f.list) f.next = next(child);
          visit(child);
        }
      };

      // The visible text of an element. whole: nothing was cut and no control in it was skipped over. masked: text drawn as dots was left out.
      const content = el => {
        let text = '', masked = false;
        const gap = seen => { if (!seen.inline) text += ' '; };
        walk(el, {
          done: () => text.length > 3000,
          text: piece => { text += piece; },
          masked: () => { masked = true; },
          enter: (e, seen) => {
            gap(seen);
            const name = tag(e), own = e === el ? '' : field(name === 'img' ? attr(e, 'alt') : attr(e, 'aria-label'));
            if (name === 'br') text += ' ';
            if (own && seen.shown) text += own;
            return own || name in values || name in documents || (e !== el && isKeptEditor(e)) ? false : null;
          },
          leave: (e, seen) => gap(seen),
        });
        const out = clean(text).trim();
        return {text: cut(out, 500), whole: out.length <= 500 && text.length <= 3000, masked};
      };
      // The same as a name for something: nothing out of an editor with a code, whether it is that editor or in one.
      const told = el => chain(el).some(isKeptEditor) ? '' : content(el).text;

      // MARK: what an element is

      const BY_CONTENT = new Set(['button', 'link', 'heading', 'option', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'tab', 'treeitem',
        'checkbox', 'radio', 'switch', 'clickable']);
      const ROLES = new Set([...BY_CONTENT, 'textbox', 'searchbox', 'combobox', 'listbox', 'slider', 'spinbutton']);
      ROLES.delete('clickable');
      const BUTTONS = ['button', 'submit', 'reset', 'image'], PICKERS = ['date', 'time', 'datetime-local', 'month', 'week', 'color'];
      const INPUTS = {__proto__: null, checkbox: 'checkbox', radio: 'radio', range: 'slider', number: 'spinbutton', search: 'searchbox', file: 'file', password: 'password',
        ...Object.fromEntries(BUTTONS.map(k => [k, 'button'])), ...Object.fromEntries(PICKERS.map(k => [k, k === 'color' ? 'color' : 'date']))};
      const isEditor = el => space(el) === 'http://www.w3.org/1999/xhtml' && has(el, 'contenteditable') && editable(el);

      const role = el => {
        const name = tag(el), kind = name === 'input' ? inputType(el) : '';
        if (kind === 'hidden') return '';
        if (kind === 'password') return 'password';
        const given = attr(el, 'role').toLowerCase().split(/\s+/).find(r => ROLES.has(r));
        if (given) return given;
        if (name === 'input') return INPUTS[kind] ?? 'textbox';
        if (name === 'textarea' || isEditor(el)) return 'textbox';
        if (name === 'select') return has(el, 'multiple') ? 'listbox' : 'combobox';
        if (name === 'button') return 'button';
        if (name === 'summary') { const d = parent(el); return d && type(d) === 1 && tag(d) === 'details' && summaryOf(d) === el ? 'button' : ''; }
        if ((name === 'a' || name === 'svg-a' || name === 'area') && (has(el, 'href') || has(el, 'xlink:href'))) return 'link';
        if (/^h[1-6]$/.test(name)) return 'heading';
        if (name === 'img') return attr(el, 'alt').trim() ? 'image' : '';
        if (name in documents) return frameDocument(el) ? '' : 'frame';
        if (name === 'html' || name === 'body') return '';
        return has(el, 'onclick') || /^\s*\d/.test(attr(el, 'tabindex')) ? 'clickable' : '';
      };

      const kind = el => {
        const name = tag(el), r = role(el), t = name === 'input' ? inputType(el) : '';
        if (name === 'input') return t === 'password' || t === 'file' ? t : PICKERS.includes(t) ? 'picker' : BUTTONS.includes(t) ? 'button'
          : t === 'checkbox' || t === 'radio' ? 'toggle' : t === 'range' ? 'other' : 'text';
        if (name === 'textarea' || isEditor(el)) return 'text';
        if (name === 'select') return 'select';
        if (name === 'button') return 'button';
        if (name === 'a' && r) return 'link';
        return r === 'button' || r === 'link' ? r : ['checkbox', 'radio', 'switch'].includes(r) ? 'toggle' : 'other';
      };

      const named = (el, r, inside) => {
        const name = tag(el), t = name === 'input' ? inputType(el) : '';
        const root = rootOf(el), ids = attr(el, 'aria-labelledby').split(/\s+/).filter(Boolean).slice(0, 10);
        const join = els => field(els.map(e => field(attr(e, 'aria-label')) || told(e)).join(' '));
        return join(ids.map(id => byID(root, id)).filter(Boolean)) || field(attr(el, 'aria-label'))
          || (labels[name] ? join([...(labels[name](el) ?? [])].slice(0, 10)) : '')
          || (BUTTONS.includes(t) && t !== 'image' ? field(isMasked(el) ? '' : values.input(el)) || {__proto__: null, submit: 'Submit', reset: 'Reset'}[t] || '' : '')
          || (name === 'img' || name === 'area' || t === 'image' ? field(attr(el, 'alt')) : '')
          || inside || field(attr(el, 'title')) || field(attr(el, 'placeholder'));
      };

      // #3691: in a window the person used: a field they typed in, a copy of one, and every field of a document nobody listened in (WebTypedNews).
      const book = keepsTyped ? globalThis[Symbol.for('typed')] : null;
      const isTyped = el => {
        const name = tag(el), isText = name === 'input' || name === 'textarea';
        if (!keepsTyped || !(name in values || isEditor(el))) return false;
        return !book?.documents.has(owner(el)) || book.has(el) || (name !== 'select' && book.holds(isText ? values[name](el) : textOf(el)));
      };
      // A field whose value is never read out: only whether it has one.
      const isSecret = (el, t) => t === 'password' || passwords.has(el) || isMasked(el) || isTyped(el)
        || attr(el, 'autocomplete').toLowerCase().split(/\s+/).some(k => k === 'one-time-code' || k.startsWith('cc-') || k.endsWith('-password'));

      const active = () => {
        let el = activeIn(document);
        for (;;) {
          const root = el && (shadow(el) ?? frameDocument(el)), inner = root && activeIn(root);
          if (!inner) break;
          el = inner;
        }
        return el && !(['html', 'body'].includes(tag(el)) && !editable(el)) ? el : null;
      };

      const describe = (el, r, focused) => {
        const name = tag(el), t = name === 'input' ? inputType(el) : '', editor = isEditor(el);
        const inside = BY_CONTENT.has(r) && !(name in values) && !editor ? content(el) : null;
        // A container that only reacts to clicks says what is in it by its own nodes.
        const big = r === 'clickable' && (!inside.whole || inside.text.length > 100);
        const label = named(el, r, big ? '' : inside?.text ?? '') || (isBox(el) ? twinName(el) : '');
        const o = {role: r, label: label || undefined};
        if (inside && !big && inside.text !== label) o.text = inside.text || undefined;
        if (r === 'frame') o.text = 'frame not read';
        if (name in values && !BUTTONS.includes(t) && !['checkbox', 'radio'].includes(t)) {
          if (isSecret(el, t)) o.filled = values[name](el) !== '';
          else o.value = field(name === 'select' ? [...chosen(el)].slice(0, 50).map(e => clean(attr(e, 'label') || textOf(e))).join(', ') : values[name](el));
        } else if (editor) {
          const written = content(el);
          if (isSecret(el, t) || written.masked) { o.filled = written.masked || written.text !== ''; o.quiet = true; }
          else { o.value = written.text; o.quiet = written.whole; }
        } else if (!(name in values) && !isSecret(el, t)) {
          o.value = field(attr(el, 'aria-valuetext') || attr(el, 'aria-valuenow')) || undefined;
        }
        if ((t === 'checkbox' || t === 'radio') && isTyped(el)) o.filled = true;
        else if (t === 'checkbox' || t === 'radio') o.checked = get(HTMLInputElement, 'checked')(el) && !get(HTMLInputElement, 'indeterminate')(el);
        else if (has(el, 'aria-checked')) o.checked = attr(el, 'aria-checked') === 'true';
        if (matches(el, ':disabled') || attr(el, 'aria-disabled') === 'true') o.disabled = true;
        if (has(el, 'aria-expanded')) o.expanded = attr(el, 'aria-expanded') === 'true';
        else if (name === 'summary' && r) o.expanded = !closed(parent(el));
        if (el === focused) o.focused = true;
        if (name === 'a' || name === 'svg-a') o.link = address(attribute(el, 'href') ?? attribute(el, 'xlink:href') ?? '', base(el)) || undefined;
        o.quiet ??= !!inside && !big && inside.whole;
        return o;
      };

      // MARK: snapshot

      const STORE = Symbol.for('snapshots');   // a symbol: an element's id is a property of the window here too
      const store = globalThis[STORE] ??= new Map();

      const readPage = max => {
        const nodes = [], els = [], said = [], runs = [], focused = active();
        let size = 0, depth = 0, quiet = 0, calm = 0, run = null, truncated = false;   // calm: in the label of an upload field
        const add = (el, node, depth, isRun = false) => {   // isRun: a text in it, not the element itself
          const text = JSON.stringify(node);
          size += text.length;
          if (nodes.length >= max || size > 256 * 1024) { truncated = stopped = true; return false; }
          els.push(el); said.push(text); runs.push(isRun);
          nodes.push({...node, depth});
          return true;
        };
        const flush = () => {
          const text = run ? field(run.text) : '';
          if (text) add(run.el, {role: 'text', text}, run.depth, true);
          run = null;
        };
        const blocks = [];   // the nearest element around that is not inline: a text's ref is that one
        walk(top(document), {
          // The boxes in a hidden part whose label is outside it, and the one control over a drawing. No style or layout is
          // asked for the rest of that part.
          unseen: part => {
            const lone = isFaint(part) ? loneIn(part) : null;
            for (const el of lone ? [lone] : isBox(part) ? [part] : queryAll(part, 'input[type=checkbox],input[type=radio]')) {
              if (!spend()) break;
              if (!(isBox(el) || el === lone) || nearest(el, '[aria-hidden=true]')) continue;
              if (!(isBox(el) && shownLabels(el, part).length) && !(el === lone && drawingOf(el))) continue;
              flush();
              const {quiet: _, ...node} = describe(el, role(el), focused);
              if (stopped && nodes.length < max) truncated = true;
              if (stopped || !add(el, node, depth)) break;
            }
          },
          text: (piece, frame) => {
            if (quiet) return;
            if (frame) run ??= {el: blocks.at(-1) ?? frame.node, text: '', depth};
            if (run && run.text.length < 3000) run.text += piece;
          },
          enter: (el, seen) => {
            const name = tag(el), shown = isBox(el) && !isSeen(el, seen) ? shownLabels(el).length > 0 : seen.shown && !(name === 'input' && uploadBy(el).length);
            // The upload field that this label stands for: listed here when it is the first that does.
            const control = name === 'label' ? controlOf(el) : null, places = control ? uploadBy(control) : [];
            const upload = places.includes(el) ? control : null, isPlace = !!upload && places[0] === el, words = upload ? content(el) : null;
            const real = shown ? realBox(el) : null, own = shown && !(real && isListed(real)) ? role(el) : '';
            const r = isPlace ? role(upload) : upload || (quiet && own === 'image') || (calm && own === 'heading') ? '' : own;
            if (!seen.inline || r) flush();
            if (name === 'br' && run) run.text += ' ';
            const token = {block: !seen.inline, listed: false, quiet: false, calm: false};
            if (r) {
              const {quiet: whole, ...node} = describe(isPlace ? upload : el, r, focused);
              if (isPlace && !node.label?.includes(words.text)) node.text = words.text || undefined;
              if (stopped && nodes.length < max) { truncated = true; return false; }
              if (!add(isPlace ? upload : el, node, depth) || name in values || r === 'frame' || r === 'image') return false;
              token.listed = true;
              token.quiet = whole;
            } else if (name in values) return false;
            // Its words are told by the field, unless they were cut or the field has a name without them.
            if (upload) token.calm = token.quiet = words.whole && (isPlace || named(upload, 'file', '').includes(words.text));
            // With or without a box of its own: what is in it is the code, also a heading or a plain editor.
            if (isKeptEditor(el)) return false;
            if (token.block) blocks.push(el);
            if (token.listed) depth++;
            if (token.quiet) quiet++;
            if (token.calm) calm++;
            return token;
          },
          leave: (el, seen, token) => {
            if (token.block || token.listed) flush();
            if (token.block) blocks.pop();
            if (token.listed) depth--;
            if (token.quiet) quiet--;
            if (token.calm) calm--;
          },
        });
        if (!truncated) flush();
        return {nodes, els, said, runs, truncated: truncated || stopped};
      };

      // #2839: what was on the page at a read, also what the agent was not told (#2953): each node as text, without its ref and
      // depth, with its element and the ref the agent has, null for one it never got. Never sent anywhere but as `changes`,
      // which holds only what the page shows now.
      const STATES = Symbol.for('told'), states = globalThis[STATES] ??= new Map();
      const keepRefs = els => {
        store.set(snapshot, els);
        // The reader decides which are valid (`refs`). A few more stay, for calls that run at once or end late.
        for (const n of [...store.keys()].sort((a, b) => b - a).slice(4)) if (!refs.includes(n)) store.delete(n);
        for (const n of [...states.keys()]) if (n < snapshot && n !== since && n !== before) states.delete(n);
      };
      // The state `since`. Of a snapshot the agent got only the first `sinceCount` nodes.
      const oldItems = () => (states.get(since)?.items ?? []).map((o, i) =>
        sinceCount !== null && i >= sinceCount && o.ref?.startsWith(`s${since}:`) ? {...o, ref: null} : o);
      // For each node of the read `now` the one of `old` that it was, or null.
      const paired = (now, old) => {
        const known = new Map(), used = new Set(), match = now.els.map(() => null);
        for (const o of old) known.has(o.el) ? known.get(o.el).push(o) : known.set(o.el, [o]);
        // An element can stand for several runs of text: those that say the same belong together, the rest by their order.
        const pair = isSame => now.els.forEach((el, i) => {
          if (match[i]) return;
          const o = known.get(el)?.find(o => !used.has(o) && o.isRun === now.runs[i] && (!isSame || o.said === now.said[i]));
          if (o) { match[i] = o; used.add(o); }
        });
        pair(true);
        pair(false);
        return {match, used};
      };
      // The answer ends at `max` and the state does not, so that the next changes know what is new on the page (#2953).
      const takeSnapshot = () => {
        const now = readPage(2000), isCut = now.els.length > max, nodes = now.nodes.slice(0, max).map((n, i) => ({ref: `s${snapshot}:e${i + 1}`, ...n}));
        // `changes` may have told of a node after the cut. The agent still has that ref, and the text it was told.
        const {match} = isCut ? paired(now, oldItems()) : {};
        const items = now.els.map((el, i) => i >= max && match[i]?.ref ? match[i] : {el, said: now.said[i], isRun: now.runs[i], ref: nodes[i]?.ref ?? null});
        states.set(snapshot, {els: now.els, said: now.said, isPartial: now.truncated, items});
        keepRefs(now.els.slice(0, max));
        return {snapshot, address: address(location.href), title: field(get(Document, 'title')(document)), nodes, truncated: now.truncated || isCut};
      };

      // What is other than in the state `since`. What does not fit is not told, so the new state keeps the old node of it and it
      // comes with the next changes. What the agent never got stays untold, also when it changes or goes.
      const takeChanges = () => {
        const from = states.get(since), last = states.get(before);
        if (!from) return {isNew: true};   // another document
        const now = readPage(2000), old = oldItems(), isPartial = from.isPartial, {match, used} = paired(now, old);
        let room = 60, bytes = 16 * 1024 - 256, truncated = now.truncated;   // the rest: the fields around the lists
        const fits = value => {
          const text = JSON.stringify(value), size = new TextEncoder().encode(text).length + text.split('/').length;   // Swift writes / as \/
          if (room < 1 || size > bytes) { truncated = true; return false; }
          room--;
          bytes -= size;
          return true;
        };
        const added = [], changed = [], gone = [], items = [], listed = [], end = match.findLastIndex(o => o);
        now.nodes.forEach((n, i) => {
          const o = match[i], el = now.els[i], said = now.said[i];
          if (o?.said === said) { items.push(o); return; }
          if (o && !o.ref) { items.push({...o, said}); return; }
          // After the last node of a read that was cut nobody knows what is new.
          if (!o && isPartial && i > end) { truncated = true; return; }
          const node = {ref: `s${snapshot}:e${listed.length + 1}`, ...n};
          if (!fits(node)) { if (o) items.push(o); return; }
          listed.push(el);
          (o ? changed : added).push(node);
          items.push({el, said, isRun: now.runs[i], ref: node.ref});
        });
        for (const o of old) {
          if (used.has(o)) continue;
          // A read that was cut did not come to all that is there.
          const isUnread = now.truncated && chain(o.el).at(-1) === top(document);
          if (isUnread) items.push(o);
          else if (o.ref) fits(o.ref) ? gone.push(o.ref) : items.push(o);
        }
        states.set(snapshot, {els: now.els, said: now.said, isPartial, items});
        keepRefs(listed);
        const isSame = !!last && last.els.length === now.els.length && now.els.every((el, i) => el === last.els[i] && now.said[i] === last.said[i]);
        return {isNew: false, isSame, snapshot, base: since, added, changed, gone, truncated};
      };

      // MARK: where an element is

      // Whether e turns, mirrors or skews what is in it, or may: only a move and a positive scale are known to do neither.
      const turns = e => {
        if (space(e) === 'http://www.w3.org/2000/svg') return true;
        const s = getComputedStyle(e), m = /^matrix\((.*)\)$/.exec(s.transform)?.[1].split(',').map(Number), little = 1e-4;
        const straight = s.transform === 'none' || (m && Math.abs(m[1]) < little && Math.abs(m[2]) < little && m[0] > little && m[3] > little);
        const unturned = s.rotate === 'none' || Math.abs(Math.sin(parseFloat(s.rotate.split(' ').at(-1)) * Math.PI / 360)) < little;
        const unmirrored = s.scale === 'none' || s.scale.split(' ').every(k => parseFloat(k) > little);
        return !(straight && unturned && unmirrored && s.perspective === 'none' && s.offsetPath === 'none');
      };
      // From a frame's own coordinates to those around it. Right only when nothing from the frame up turns.
      const mapping = frame => {
        const r = rect(frame), s = getComputedStyle(frame), sx = r.width / (offsetW(frame) || 1), sy = r.height / (offsetH(frame) || 1);
        return {x: r.x + (borderX(frame) + parseFloat(s.paddingLeft)) * sx, y: r.y + (borderY(frame) + parseFloat(s.paddingTop)) * sy, sx, sy};
      };
      const toTop = (el, r) => {
        let box = {x: r.x, y: r.y, width: r.width, height: r.height};
        for (let f = windowOf(owner(el))?.frameElement; f; f = windowOf(owner(f))?.frameElement) {
          const m = mapping(f);
          box = {x: m.x + box.x * m.sx, y: m.y + box.y * m.sy, width: box.width * m.sx, height: box.height * m.sy};
        }
        return box;
      };
      const hit = (x, y, from = document) => {
        let el = at(from, x, y);
        for (;;) {
          const root = el && shadow(el), frame = el && frameDocument(el);
          let inner = null;
          if (root) inner = at(root, x, y);
          else if (frame) { const m = mapping(el); x = (x - m.x) / m.sx; y = (y - m.y) / m.sy; inner = at(frame, x, y); }
          if (!inner || inner === el || !chain(inner).includes(el)) return el;
          el = inner;
        }
      };

      // The control a click on this label goes on to.
      const labelled = e => tag(e) === 'label' ? controlOf(e) : null;
      // Parts that keep a click for themselves without a role: another document, and the buttons of a player.
      const keeps = e => ['object', 'embed'].includes(tag(e)) || (['video', 'audio'].includes(tag(e)) && has(e, 'controls'));
      // A control of its own inside another element: a click on it is not a click on that element. An <option> is not named
      // here, its <select> is; a disabled button counts like any other, a click on it reaches nothing.
      const isControl = e => tag(e) in documents || !!labelled(e) || keeps(e) || !['', 'heading', 'image', 'clickable'].includes(role(e));
      const isClickable = e => role(e) === 'clickable';
      // Some boxes of the text that is the element's own: not in a control or a block inside it.
      const words = el => {
        const out = [];
        walk(el, {
          done: () => out.length >= 6,
          text: (piece, frame, node) => {
            if (!node) return;
            fn(Range, 'selectNodeContents')(range, node);
            out.push(...[...fn(Range, 'getClientRects')(range)].slice(0, 2));
          },
          enter: (e, seen) => e === el || (seen.inline && !isControl(e)) ? null : false,
          leave: () => {},
        });
        return out;
      };

      // The list, picker or file field a click here ends on; null for none. WebKit passes a click on to the control of a
      // label around it, but not from a control between the two. One in a shadow root inside the label does not count.
      const panel = el => {
        if (['object', 'embed'].includes(tag(el)) || (tag(el) in documents && !frameDocument(el))) return 'select';
        const kept = new Set();
        for (let e = el; e && !(tag(e) in documents); e = up(e)) {
          const name = tag(e), control = name === 'label' ? controlOf(e) : e, k = control && kind(control);
          if (['select', 'picker', 'file'].includes(k) && !(name === 'label' && kept.has(rootOf(e)))) return k;
          if (['label', 'button', 'input', 'textarea'].includes(name) || (name === 'a' && has(e, 'href'))) kept.add(rootOf(e));
        }
        return null;
      };

      // What keeps a click from the label around it, besides controls: WebKit passes none on from these.
      const stops = e => isClickable(e) || ['label', 'details'].includes(tag(e)) || has(e, 'usemap');

      // asked: the box that was asked for, when el is its label. Then only a click that switches it and does nothing else will do.
      const probe = (el, around, asked = el) => {
        const pieces = tag(el) === 'label' && !look(el)?.shown ? piecesOf(el) : [];
        const x1 = Math.min(...pieces.map(r => r.x)), y1 = Math.min(...pieces.map(r => r.y));
        const area = pieces.length ? {parts: pieces, box: {x: x1, y: y1, width: Math.max(...pieces.map(r => r.x + r.width)) - x1,
          height: Math.max(...pieces.map(r => r.y + r.height)) - y1}} : drawingOf(el, false);
        const visible = around.every((e, i) => {
          const seen = look(e, area?.unseen?.has(e)), inner = around[i - 1];
          return seen && (i === 0 ? seen.shown || !!area : seen.open && !(closed(e) && summaryOf(e) !== inner));
        });
        if (!visible) return {state: 'hidden'};
        const box = toTop(el, area?.box ?? rect(el)), parts = (area?.parts ?? [...rects(el)].slice(0, 4)).map(r => toTop(el, r));
        const clip = r => {
          const x = Math.max(r.x, 0), y = Math.max(r.y, 0);
          return {x, y, width: Math.min(r.x + r.width, innerWidth) - x, height: Math.min(r.y + r.height, innerHeight) - y};
        };
        const spots = [[.5, .5], [.25, .5], [.75, .5], [.5, .25], [.5, .75], [.1, .1], [.9, .1], [.1, .9], [.9, .9]];
        const inBox = clip(box), middles = (area ? [...parts, box] : [box, ...parts]).map(r => [clip(r), .5, .5]), text = words(el).map(r => [clip(toTop(el, r)), .5, .5]);
        // What is not a control is there for its text, and its block may be much wider.
        const points = [...(role(el) ? [...middles, ...text] : [...text, ...middles]), ...spots.map(s => [inBox, ...s])];
        const found = (x, y) => {
          const v = visualViewport, k = v.scale;
          return {state: 'found', kind: isUpload(asked) ? 'file' : panel(hit(x, y)) ?? kind(asked), x: (box.x - v.offsetLeft) * k, y: (box.y - v.offsetTop) * k, width: box.width * k, height: box.height * k,
            pointX: (x - v.offsetLeft) * k, pointY: (y - v.offsetTop) * k};
        };
        // A label and its control: a click on one is a click on the other. Not for a list or a slider: a label only focuses those.
        const same = e => [[e, el], [el, e]].some(([label, c]) => labelled(label) === c && !['select', 'other'].includes(kind(c)));
        let over = null, control = null, second = null;
        for (const [r, fx, fy] of points) {
          if (!(r.width > 0 && r.height > 0)) continue;
          const x = r.x + r.width * fx, y = r.y + r.height * fy, there = hit(x, y);
          if (there && chain(there).includes(el)) {
            const way = chain(there), between = way.slice(0, way.indexOf(el));
            const inner = between.find(e => isControl(e) && !same(e) && !(asked !== el && realBox(e) === asked)) ?? (asked === el ? null : between.find(stops)), clickable = between.find(isClickable);
            if (!inner && !clickable) return found(x, y);
            // The label of an upload field is only shown to the person, never clicked: a part of it will do.
            if (asked !== el && isUpload(asked)) { second ??= [x, y]; continue; }
            // A click on something clickable inside a link or button still does what the link or button does, and wrappers
            // like that are common. A mere clickable has no action of its own to count on: the inner one may be another.
            if (!inner && isControl(el)) second ??= [x, y];
            else if (!over) { over = inner ?? clickable; control = labelled(over) ?? over; }
            continue;
          }
          // Its label drawn over it, or the other way round.
          const way = there ? chain(there) : [], twin = way.findIndex(same);
          if (twin >= 0 && !way.slice(0, twin).some(e => isControl(e) || isClickable(e))) { second ??= [x, y]; continue; }
          if (there && !around.includes(there)) over ??= there;
        }
        if (second) return found(...second);
        if (!over) return {state: 'hidden'};
        // Named by the nearest thing around the hit that has a role and is not also around the element.
        const own = chain(over).filter(e => !around.includes(e));
        const dialog = e => tag(e) === 'dialog' || ['dialog', 'alertdialog'].includes(attr(e, 'role'));
        // The control of a label that is in the way; not when that is the one asked for.
        const other = e => { const c = labelled(e); return c === el || c === asked ? null : c; };
        const near = own.find(e => role(e) || other(e) || dialog(e));
        const thing = control ?? (near && other(near)) ?? near ?? own.at(-1) ?? over, r = role(thing) || (dialog(thing) ? 'dialog' : tag(thing) in documents ? 'frame' : 'other');
        return {state: 'covered', role: r, label: named(thing, r, told(thing))};
      };

      // MARK: what the person has selected

      const PICKS = Symbol.for('picks'), picks = globalThis[PICKS] ??= new Map();   // apart, so that no pick pushes a snapshot out
      const starts = {__proto__: null, input: get(HTMLInputElement, 'selectionStart'), textarea: get(HTMLTextAreaElement, 'selectionStart')};
      const ends = {__proto__: null, input: get(HTMLInputElement, 'selectionEnd'), textarea: get(HTMLTextAreaElement, 'selectionEnd')};
      const kids = get(Node, 'childNodes');
      const elementAt = node => {
        const e = node && type(node) === 3 ? parent(node) : node;
        return !e ? null : type(e) === 1 ? e : type(e) === 11 && 'host' in e ? host(e) : type(e) === 9 ? top(e) : null;
      };
      // WebKit names the host of a root it was not given, so the roots are found from the outside in. macOS 15 took them as a list.
      // Answers the element around it and the range; no range when it is inside one field.
      const placeOf = selection => {
        const roots = [], composed = fn(Selection, 'getComposedRanges'), side = k => get(AbstractRange, k);
        const ask = () => { try { return composed(selection, {shadowRoots: roots})[0]; } catch { return composed(selection, ...roots)[0]; } };
        for (let n = 0; n < 50; n++) {
          const r = ask();
          if (!r) return [];
          const from = side('startContainer')(r), to = side('endContainer')(r);
          const one = kids(from)[side('startOffset')(r)] ?? null, other = kids(to)[side('endOffset')(r) - 1] ?? null;
          const more = [one, other].map(e => e && type(e) === 1 ? shadow(e) : null).filter(s => s && !roots.includes(s));
          if (more.length) { roots.push(...more); continue; }
          // One field and nothing else: the selection is inside it.
          if (one && one === other && type(one) === 1 && tag(one) in values) return [one];
          const around = new Set(chain(elementAt(to)));
          return [chain(elementAt(from)).find(e => around.has(e)), r];
        }
        return [];
      };
      const isKept = el => { meet(el); return isSecret(el, tag(el) === 'input' ? inputType(el) : ''); };
      // An editor with a code or a password. Its text is in the page's own nodes, so whatever reads those has to ask.
      const isKeptEditor = e => isEditor(e) && isKept(e);
      // Whether one lies in the range or crosses an end of it, also in a root, or has its text in what was selected: with ends in a
      // root the text can reach further than the range tells. No limit on the work: a part not looked at could hold one.
      const holdsKeptEditor = (doc, r, text) => {
        const lift = (n, root) => {
          while (n && rootOf(n) !== root) { const at = rootOf(n); n = type(at) === 11 && 'host' in at ? host(at) : null; }
          return n;
        };
        let span = null;
        if (r) {
          const side = k => get(AbstractRange, k)(r), from = side('startContainer'), to = side('endContainer');
          // Ends in two roots are taken out to the hosts in the document, which is never less than what is selected.
          const root = rootOf(from) === rootOf(to) ? rootOf(from) : doc, a = lift(from, root), b = lift(to, root);
          span = new Range();
          a === from ? fn(Range, 'setStart')(span, a, side('startOffset')) : fn(Range, 'setStartBefore')(span, a);
          b === to ? fn(Range, 'setEnd')(span, b, side('endOffset')) : fn(Range, 'setEndAfter')(span, b);
        }
        const bare = s => s.replace(/\s+/g, ''), said = bare(text);
        const isIn = e => {
          const code = bare(textOf(e)), out = span && lift(e, rootOf(get(AbstractRange, 'startContainer')(span)));
          return (code.length > 2 && said.includes(code)) || (!!out && fn(Range, 'intersectsNode')(span, out));
        };
        const holds = root => [...of(root, d => fn(Document, 'querySelectorAll')(d, '*'), s => fn(ShadowRoot, 'querySelectorAll')(s, '*'))]
          .some(e => (isKeptEditor(e) && isIn(e)) || (!!shadow(e) && holds(shadow(e))));
        return holds(doc);
      };
      // Whether text comes out of a root of el that this world cannot see. WebKit names such an end by the host: the range starts
      // right before el or ends right after it. A range can also do that by itself, so then the text is looked for in the nodes
      // of the range, one after the other. Those that are not drawn or not said are passed over; what is left over is not seen.
      const isUnseenIn = (el, r, text) => {
        const side = k => get(AbstractRange, k)(r), from = side('startContainer'), to = side('endContainer'), i = side('startOffset'), j = side('endOffset');
        if (kids(from)[i] !== el && kids(to)[j - 1] !== el) return false;
        // Said as it is drawn (text-transform, dots, soft hyphens), and the nodes have it as it was written.
        const bare = s => s.normalize('NFKD').toUpperCase().replace(/[\s\p{M}\p{C}\u2022\u25E6\u25AA]/gu, '');
        const said = bare(text.slice(0, max)), span = new Range();
        fn(Range, 'setStart')(span, from, i); fn(Range, 'setEnd')(span, to, j);
        const nodes = fn(Document, 'createTreeWalker')(owner(el), get(Range, 'commonAncestorContainer')(span), 4), more = fn(TreeWalker, 'nextNode');
        let at = 0;
        for (let n = more(nodes); n && at < said.length; n = more(nodes)) {
          const piece = bare(data(n).slice(n === from ? i : 0, n === to ? j : undefined));
          if (piece && piece.startsWith(said.slice(at, at + piece.length)) && fn(Range, 'intersectsNode')(span, n) && drawn(n)) at += piece.length;
        }
        return at < said.length;
      };

      const page = () => ({address: address(location.href), title: field(get(Document, 'title')(document))});
      const isDots = text => /^[\s\u2022\u25E6\u25AA]+$/.test(text);
      const given = text => text.slice(0, max).replace(/[\uD800-\uDBFF]$/, '').replace(/\p{Cs}/gu, '\uFFFD');
      const linkOf = around => {
        const link = around.find(e => ['a', 'svg-a', 'area'].includes(tag(e)) && (has(e, 'href') || has(e, 'xlink:href')));
        return link && (address(attribute(link, 'href') ?? attribute(link, 'xlink:href'), base(link)) || undefined);
      };
      const isBlock = e => !['inline', 'contents'].includes(getComputedStyle(e).display);
      const keepPick = (el, number = snapshot) => {
        if (el) picks.set(number, [el]);
        for (const n of [...picks.keys()]) if (n < number && !keep.includes(n)) picks.delete(n);
      };

      // From what has the focus, never the first selection that is not empty: a frame keeps an old one.
      const takeSelection = () => {
        const none = {state: 'none'}, secret = {state: 'secret'};
        let doc = document, el = activeIn(doc);
        for (;;) {
          const name = el ? tag(el) : '';
          if (name === 'object' || name === 'embed') return none;
          if (name in documents) {
            doc = frameDocument(el);
            if (!doc) return none;
            el = activeIn(doc);
            continue;
          }
          const inner = el && shadow(el) ? activeIn(shadow(el)) : null;
          if (!inner) break;
          el = inner;
        }
        if (el && isFocusUnseen(el, local(el), attribute, editable)) return secret;   // it may be a card, a code or a password
        const name = el ? tag(el) : '';
        let text = null, near = null, isHidden = false;
        if (name === 'textarea' || (name === 'input' && ['text', 'password'].includes(kind(el)))) {
          near = el;
          if (isKept(el)) return secret;
          const from = starts[name](el);   // null for a number or an e-mail address
          if (from !== null) text = values[name](el).slice(from, ends[name](el));
        }
        if (text === null) {
          const selection = fn(Document, 'getSelection')(doc);
          // A code in an editor, and a field that kept its selection without the focus: WebKit 27 leaves none in it.
          let range = null;
          if (!near && selection) [near, range] = placeOf(selection);
          text = selection ? fn(Selection, 'toString')(selection) : '';
          isHidden = !!near && (isKept(near) || chain(near).some(isKeptEditor));
          if (text.trim() !== '' && holdsKeptEditor(doc, range, text)) isHidden = true;
          const isHost = !seesClosedRoots && !!el && HOSTS.test(local(el)) && local(el) !== 'body' && !shadow(el);
          if (isHost && (range ? isUnseenIn(el, range, text) : !near)) isHidden = true;
        }
        if (text.trim() === '') return none;
        // Only dots: a password in a root this world cannot see.
        if (isHidden || isDots(text)) return secret;
        const around = near ? chain(near) : [];
        const block = near && tag(near) in values ? near : around.find(isBlock);
        keepPick(block);
        return {state: 'text', ...page(), isCut: text.length > max, text: given(text), isPlaced: !!block, link: linkOf(around)};
      };

      // MARK: the element at a point

      // Of these nothing can be read, so each is one whole.
      const isWhole = e => ['object', 'embed'].includes(tag(e)) || (tag(e) in documents && !frameDocument(e));
      const isPicture = e => ['img', 'canvas', 'video'].includes(tag(e)) || (space(e) === 'http://www.w3.org/2000/svg' && local(e) === 'svg');
      // What the person means there, out of the way up from the hit: the nearest control, link, heading or named image in the
      // same document. Else the nearest block, picture, or thing that only reacts to clicks: a whole page can be one of those,
      // so it does not win over a block inside it.
      const meant = way => {
        const edge = way.findIndex((e, i) => i > 0 && tag(e) in documents), here = edge < 0 ? way : way.slice(0, edge);
        return here.find(e => role(e) && !isClickable(e)) ?? here.find(e => isClickable(e) || isPicture(e) || tag(e) in documents || isBlock(e)) ?? way[0];
      };

      // The text of an element as it is drawn, with its lines. Fields, frames and kept editors inside it are left out.
      // isHeld: a secret in it has a text.
      let isHeld = false;
      const textIn = el => {
        const name = tag(el);
        if (name === 'select') return [...chosen(el)].slice(0, 50).map(e => clean(attr(e, 'label') || textOf(e)).trim()).join(', ');
        if (name in values) return ['toggle', 'file'].includes(kind(el)) ? '' : values[name](el);
        let text = '', gap = '';
        const wide = g => { if (g === '\n' || gap === '' || (g === '\t' && gap === ' ')) gap = g; };
        const add = s => { text += (text && gap) + s.slice(0, max + 1); gap = ''; };
        const put = (node, around) => {
          if (/^(pre|break)/.test(getComputedStyle(around.node).whiteSpace)) { add(data(node)); return; }
          const s = data(node).replace(/\s+/g, ' '), words = s.trim();
          if (s.startsWith(' ')) wide(' ');
          if (words) { add(words); if (s.endsWith(' ')) wide(' '); }
        };
        const edge = (e, seen) => {
          if (!seen.inline) wide(['td', 'th'].includes(tag(e)) ? '\t' : getComputedStyle(e).display.startsWith('inline') ? ' ' : '\n');
        };
        walk(el, {
          done: () => text.length > max,
          text: (piece, around, node) => put(node, around),
          blank: (node, around) => { if (around?.seen.visible && !around.seen.masked) put(node, around); },
          masked: () => { isHeld = true; },
          enter: (e, seen) => {
            const name = tag(e);
            edge(e, seen);
            if (name === 'br') wide('\n');
            if (e === el) return null;
            const alt = name === 'img' && seen.shown ? field(attr(e, 'alt')) : '';
            if (alt) add(alt);
            if (isKeptEditor(e) && textOf(e).trim()) isHeld = true;
            return name in values || name in documents || isKeptEditor(e) ? false : null;
          },
          leave: edge,
        });
        return text;
      };

      // x and y are of the view, without the page zoom; the rectangle goes back the same way. takes: the element is read and
      // stored too, all in this one call, so what is stored is what was hit.
      const lookAt = takes => { const there = pointed(); return there ? tell(which(there), takes) : {state: 'none'}; };
      const pointed = () => { const v = visualViewport, k = v.scale; return hit(x / k + v.offsetLeft, y / k + v.offsetTop); };
      // Which element stands for this one, and whether it can be read.
      const which = there => {
        const way = chain(there);
        // The outermost frame that is turned, or is in something that is: only up to there the hit is right.
        const turned = way.filter(e => tag(e) in documents && !isWhole(e)).reverse().find(f => way.slice(way.indexOf(f)).some(turns));
        if (turned) return {state: 'turned', el: turned};
        return isWhole(there) ? {state: 'other site', el: there} : {state: 'element', el: meant(way)};
      };
      // What is said of it: the only place, for the mouse and for the steps.
      const tell = ({state, el}, takes) => {
        const v = visualViewport, k = v.scale, box = toTop(el, rect(el));
        const placed = {state, x: (box.x - v.offsetLeft) * k, y: (box.y - v.offsetTop) * k, width: box.width * k, height: box.height * k};
        if (state !== 'element') return placed;
        const around = chain(el), r = role(el) || (isPicture(el) ? 'image' : 'text');
        const isHidden = isKept(el) || around.some(isKeptEditor);
        const inside = BY_CONTENT.has(r) && r !== 'clickable' && !(tag(el) in values) && !isEditor(el) && !isHidden ? content(el).text : '';
        const spot = {...placed, role: r, label: named(el, r, inside)};
        if (!takes) return spot;
        const text = isHidden ? '' : textIn(el);
        keepPick(el);
        const out = isDots(text) ? '' : given(text), kept = !isHidden ? text.trim() : tag(el) in values ? textIn(el) : textOf(el).trim();
        return {...spot, ...page(), text: out, isLeftOut: !out && (isHeld || !!kept), isCut: text.length > max || stopped, link: linkOf(around)};
      };

      // MARK: from one part of the page to the next

      // The part the person is on, apart from the snapshots and the picks: no ref names it. Gone with the document.
      const PRESENT = Symbol.for('present'), present = globalThis[PRESENT] ??= {el: null};
      const isHere = e => !!e && chain(e).at(-1) === top(document);

      const viewport = () => { const v = visualViewport; return {x: v.offsetLeft, y: v.offsetTop, right: v.offsetLeft + v.width, bottom: v.offsetTop + v.height}; };
      const overlaps = (b, c) => Math.min(b.x + b.width, c.right) > Math.max(b.x, c.x) && Math.min(b.y + b.height, c.bottom) > Math.max(b.y, c.y);
      // What of the view is left for an element between the edges of all that scrolls or cuts around it.
      const clipOf = el => {
        const v = viewport();
        for (const e of chain(el)) {
          const name = tag(e);
          if (name === 'html' || name === 'body' || !(name in documents || getComputedStyle(e).overflow !== 'visible')) continue;
          const b = toTop(e, rect(e));
          v.x = Math.max(v.x, b.x); v.y = Math.max(v.y, b.y); v.right = Math.min(v.right, b.x + b.width); v.bottom = Math.min(v.bottom, b.y + b.height);
        }
        return v;
      };

      // Nothing inside these is a part of its own.
      const isShut = e => isWhole(e) || !['', 'heading', 'image', 'clickable'].includes(role(e)) || (tag(e) in documents && which(e).state === 'turned');
      // Whether a text drawn in a block is the block's own: not in a block, control or picture inside it. inView: one that is in view.
      const owns = (el, inView) => {
        const clip = inView && clipOf(el);
        let found = false;
        const meets = node => {
          fn(Range, 'selectNodeContents')(range, node);
          if (!clip || overlaps(toTop(el, fn(Range, 'getBoundingClientRect')(range)), clip)) found = true;
        };
        walk(el, {
          done: () => found,
          skips: e => e !== el && (isBlock(e) || isWhole(e) || tag(e) in documents || isPicture(e) || !!role(e)),
          text: (piece, around, node) => { if (node) meets(node); },
          masked: meets,
          enter: () => null,
          leave: () => {},
        });
        return found;
      };
      // Whether the keyboard stops here: at what pointing gives, but for blocks and pictures that say nothing.
      const isPart = (e, seen, inView) => {
        if (!isSeen(e, seen)) return false;
        const r = role(e);
        if (isShut(e) || r === 'heading' || r === 'image') { if (inView && !overlaps(toTop(e, rect(e)), clipOf(e))) return false; }
        else if (tag(e) in documents || (seen.inline && !r) || !owns(e, inView)) return false;
        return which(e).el === e;
      };

      // Where the children of an element are: under a node, or in a list. Kept for the call, a list with the place of each.
      const insides = new Map();
      const insideOf = p => {
        if (!insides.has(p)) {
          const [node, list] = children(p);
          insides.set(p, list ? {list, order: new Map(list.map((e, i) => [e, i]))} : {under: node && parent(node)});
        }
        return insides.get(p);
      };
      const elementFrom = (n, back) => { while (n && type(n) !== 1) n = (back ? previous : next)(n); return n; };
      const inList = (list, i, back) => { while (list[i] && type(list[i]) !== 1) i += back ? -1 : 1; return list[i] ?? null; };
      const child = (p, back) => {   // the first, or the last
        const {list, under} = insideOf(p);
        return list ? inList(list, back ? list.length - 1 : 0, back) : under ? elementFrom((back ? last : first)(under), back) : null;
      };
      const beside = (e, back) => {
        const p = up(e);
        if (!p) return null;
        const {list, order, under} = insideOf(p);
        if (list) return order.has(e) ? inList(list, order.get(e) + (back ? -1 : 1), back) : null;
        return parent(e) === under ? elementFrom((back ? previous : next)(e), back) : null;
      };

      // Through the page as it is read, an element before what is in it, from right after `from` or right before it. Without
      // `from` the first or last part in view is looked for, and what is wholly above or below the view is passed over.
      const seek = (from, back, inView) => {
        const isNear = e => {
          if (!inView) return true;
          const r = toTop(e, rect(e)), v = viewport();
          return !(r.width > 0 && r.height > 0) || (r.y < v.bottom && (r.y + r.height > v.y || r.y + scrollH(e) > v.y));
        };
        const lookNear = e => isNear(e) ? look(e) : null;
        const isOpen = (e, seen) => !!seen?.open && !isShut(e);
        const lowest = e => {
          for (;;) {
            const c = spend() && isOpen(e, lookNear(e)) ? child(e, true) : null;
            if (!c) return e;
            e = c;
          }
        };
        const move = (e, deep) => {
          if (back) { const b = beside(e, true); return b ? lowest(b) : up(e); }
          let n = deep ? child(e, false) : null;
          for (; !n && e; e = up(e)) n = beside(e, false);
          return n;
        };
        const shut = from && chain(from).findLast(isShut);
        let e = from ? move(shut ?? from, !shut) : back ? lowest(top(document)) : top(document);
        while (e && spend()) {
          meet(e);
          const seen = lookNear(e);
          if (seen && isPart(e, seen, inView) && !stopped) return e;
          e = move(e, isOpen(e, seen));
        }
        return null;
      };

      const hitMiddle = b => {   // of what is in the view
        const v = viewport(), middle = (a, size, start, end) => (Math.max(a, start) + Math.min(a + size, end)) / 2;
        return hit(middle(b.x, b.width, v.x, v.right), middle(b.y, b.height, v.y, v.bottom));
      };
      // Scrolls only for what is not in view as a whole or lies under something. One larger than the view has to hold its middle.
      const show = el => {
        const b = toTop(el, rect(el)), c = clipOf(el), v = viewport();
        const rests = (a, size, from, to, start, end) => size <= end - start ? a >= from - 1 && a + size <= to + 1 : a <= (start + end) / 2 && a + size >= (start + end) / 2;
        const high = rests(b.y, b.height, c.y, c.bottom, v.y, v.bottom), wide = rests(b.x, b.width, c.x, c.right, v.x, v.right);
        const there = high && wide ? hitMiddle(b) : null;
        const isUnder = !!there && !chain(there).includes(el) && !chain(el).includes(there);
        if (high && wide && !isUnder) return;
        scrollTo(el, {block: (high && !isUnder) || b.height > v.bottom - v.y ? 'nearest' : 'center', inline: wide || b.width > v.right - v.x ? 'nearest' : 'center', behavior: 'instant'});
      };

      // Whether anything of it is in the view. Something fixed is not cut by what is around it: then what lies there tells.
      const isInView = el => {
        const b = toTop(el, rect(el));
        if (overlaps(b, clipOf(el))) return true;
        const there = overlaps(b, viewport()) ? hitMiddle(b) : null;
        return !!there && chain(there).includes(el);
      };
      // WebKit keeps a call for a page that hangs. The person was told that there is no answer, so then nothing may move.
      const isLate = () => Date.now() > by;
      // The next part that can be brought into view, scrolled there. One that cannot, as a link far left of the page or in a menu that is
      // slid out, is passed over, and what scrolled for it goes back.
      const along = (from, back) => {
        let el = from ? seek(from, back, false) : seek(null, back, true) ?? seek(null, back, false);
        for (; el; el = seek(el, back, false)) {
          if (isLate()) return null;
          const was = chain(el).map(e => [e, scrolledX(e), scrolledY(e)]);
          show(el);
          if (isInView(el)) return el;
          for (const [e, left, top] of was) scrollBack(e, {left, top, behavior: 'instant'});
        }
        return null;
      };

      const isAround = e => {
        if (tag(e) === 'html' || !isSeen(e)) return false;
        const {state, el} = which(e);
        return el === e && (state !== 'element' || !(tag(e) in documents));
      };
      // Never one that lies as the one before: the outline would not move.
      const wayOut = from => {
        const r = toTop(from, rect(from)), isSame = b => ['x', 'y', 'width', 'height'].every(k => Math.abs(b[k] - r[k]) <= 0.5);
        return chain(from).slice(1).find(e => isAround(e) && !isSame(toTop(e, rect(e))));
      };
      // The present part, while it is on the page and has a box.
      const tellPresent = takes => {
        const el = present.el, r = isHere(el) ? rect(el) : null;
        if (!r || !(r.width > 0 && r.height > 0)) return {state: 'none'};
        const {state, el: other} = which(el);
        return tell({state, el: state === 'element' ? el : other}, takes);
      };
      const step = () => {
        if (isLate()) return {state: 'none'};
        if (to === 'here') return tellPresent(false);
        // One that was scrolled away, by the person or by the page, is no place to begin: that would scroll back there.
        let from = isHere(present.el) && isInView(present.el) ? present.el : null;
        const there = hasPlace ? pointed() : null;
        if (there) {
          const {el} = which(there), isBlank = ['html', 'body'].includes(tag(el)) || !(chain(el).some(isShut) || isPart(el, look(el), false));
          // Beside all parts the mouse says nothing about where to begin, and the block there can start far above.
          if (to === 'out' || !isBlank) from = el;
          else from = null;
        }
        const el = to === 'out' ? from && wayOut(from) : along(from, to === 'previous');
        if (!el) { if (stopped) throw 0; return {state: 'none'}; }   // over the limit is not the end of the page
        if (to === 'out') {
          if (isLate()) return {state: 'none'};
          show(el);
        }
        present.el = el;
        return tell(which(el), false);
      };

      // MARK: a list, a date, a colour or a slider (#2955)

      const setter = (C, k) => { const f = Object.getOwnPropertyDescriptor(C.prototype, k).set; return (o, v) => Reflect.apply(f, o, [v]); };
      const optionsOf = get(HTMLSelectElement, 'options'), isChosen = get(HTMLOptionElement, 'selected'), send = fn(EventTarget, 'dispatchEvent');
      const isOff = e => matches(e, ':disabled');   // also by a fieldset or a group around it
      // The options a call told, so that the nth of those with one label is still the one the agent saw.
      const CHOICES = Symbol.for('choices'), choices = globalThis[CHOICES] ??= new WeakMap();
      const labelOf = o => field(attr(o, 'label') || textOf(o));
      const optionsNow = el => [...optionsOf(el)].map(o => {
        if (!spend()) throw 0;
        return {o, label: labelOf(o), off: isOff(o)};
      });
      // The chosen ones by label and place among those with that label: a page can build its list again on a choice.
      const names = list => {
        const met = new Map();
        return list.map(([label, on]) => { met.set(label, (met.get(label) ?? 0) + 1); return on ? label + '\n' + met.get(label) : ''; }).filter(Boolean).sort().join('\n\n');
      };
      const enabled = (list, label) => list.filter(x => x.label === label && !x.off).map(x => x.o);

      // Why an element is not for this, or null.
      const unfit = el => {
        const name = tag(el), t = name === 'input' ? inputType(el) : '';
        if (name === 'select' || PICKERS.includes(t) || t === 'range') return null;
        if (t === 'file') return 'file';
        if (isWhole(el)) return 'frame';
        if (['text', 'password'].includes(kind(el))) return 'text';
        return ['combobox', 'listbox'].includes(role(el)) ? 'drawn' : 'other';
      };

      const tellChoices = el => {
        const name = tag(el), t = name === 'input' ? inputType(el) : '';
        if (isSecret(el, t)) return {filled: values[name](el) !== ''};
        const limit = k => has(el, k) ? field(attr(el, k)) : undefined;
        if (name !== 'select') return {value: field(values.input(el)), min: limit('min'), max: limit('max'), step: limit('step')};
        const now = optionsNow(el), options = [], utf8 = new TextEncoder();
        let size = 0, truncated = false;
        for (const {o, label, off} of now) {
          const group = nearest(o, 'optgroup'), one = {label, chosen: isChosen(o), disabled: off, group: group ? field(attr(group, 'label')) : undefined};
          size += utf8.encode(JSON.stringify(one)).length + JSON.stringify(one).split('/').length;   // Swift writes / as \/
          if (options.length === 200 || size > 16 * 1024 - 64) { truncated = true; break; }   // the rest: the fields around the list
          options.push(one);
        }
        choices.set(el, now.slice(0, options.length));
        return {options, truncated};
      };

      // Looks, changes and looks again in one go, so nothing of the page comes in between but its code for the two events. All that can
      // refuse comes before `change`.
      const choose = el => {
        const name = tag(el), t = name === 'input' ? inputType(el) : '', isList = name === 'select';
        if (isList !== !!choice.options) return {state: isList ? 'list' : 'no list'};
        if (isOff(el)) return {state: 'disabled'};
        if (PICKERS.includes(t) && t !== 'color' && has(el, 'readonly')) return {state: 'read-only'};   // HTML knows none for the others
        const change = (make, isKept) => {
          if (Date.now() > by) return {state: 'late'};   // the agent was told that nothing was changed
          globalThis.webkit?.messageHandlers?.choice?.postMessage(mark);   // before the page's code, which may hang or go away
          make();
          send(el, new Event('input', {bubbles: true, composed: true}));
          send(el, new Event('change', {bubbles: true}));
          slotsIn.clear();   // the page may have moved it
          return {state: chain(el).at(-1) !== top(document) || isKept() ? 'done' : 'not kept'};   // of one that is gone nobody can tell
        };
        if (!isList) {
          // Tried on a field that is not on the page, so the real one is as before when it does not take the value.
          const trial = fn(Document, 'createElement')(owner(el), 'input'), set = setter(HTMLInputElement, 'value');
          for (const k of ['type', 'min', 'max', 'step', 'value', 'alpha', 'colorspace']) if (has(el, k)) fn(Element, 'setAttribute')(trial, k, attribute(el, k));
          set(trial, choice.value);
          if (values.input(trial) !== choice.value) return {state: 'not taken'};
          return values.input(el) === choice.value ? {state: 'same'} : change(() => set(el, choice.value), () => values.input(el) === choice.value);
        }
        const several = has(el, 'multiple'), now = optionsNow(el), wanted = new Set();
        if (!several && choice.options.length !== 1) return {state: 'one'};
        for (const [index, {label: given, nth}] of choice.options.entries()) {
          const label = field(given), on = enabled(now, label);
          if (!on.length) return {state: now.some(x => x.label === label) ? 'option off' : 'no option', index};
          if (!nth && on.length > 1) return {state: 'shared', index};
          if (nth > on.length) return {state: 'too few', index};
          const told = nth && choices.has(el) ? enabled(choices.get(el), label) : [];
          if (told.some((o, i) => o !== on[i])) return {state: 'changed', index};
          wanted.add(on[(nth || 1) - 1]);
        }
        const others = now.filter(x => isChosen(x.o) !== wanted.has(x.o));
        if (!others.length) return {state: 'same'};
        const select = setter(HTMLOptionElement, 'selected');
        const asked = names(now.map(x => [x.label, wanted.has(x.o)]));
        return change(() => { for (const {o} of several ? others : others.filter(x => wanted.has(x.o))) select(o, wanted.has(o)); }, () => {
          // Without `spend`: the page's own code may have used up the time of the call.
          const list = [...optionsOf(el)], on = list.filter(isChosen);
          return on.length === wanted.size && (on.every(o => wanted.has(o)) || names(list.map(o => [labelOf(o), isChosen(o)])) === asked);
        });
      };

      // MARK: for a picture of the page (#2957)

      const PAGE = Symbol.for('page');
      const scaled = (r, z) => ({x: r.x * z, y: r.y * z, width: r.width * z, height: r.height * z});
      const plain = r => scaled(r, 1);
      // The part of the way up that is in the element's own document.
      const within = el => { const all = chain(el), end = all.findIndex((e, i) => i > 0 && tag(e) in documents); return end < 0 ? all : all.slice(0, end); };
      // WebKit versions differ in whether a place is told with the CSS `zoom` around it or without: then both are taken.
      const eitherWay = (el, r) => {
        const z = within(el).reduce((z, e) => z * (parseFloat(getComputedStyle(e).zoom) || 1), 1);
        return z === 1 ? [plain(r)] : [plain(r), scaled(r, z)];
      };
      // Rectangles in the page's own coordinates that surely hold these of `el`. A frame with something turned or zoomed from it up is
      // taken whole, because no place in it is certain.
      const outward = (el, list) => {
        let out = list.flatMap(r => eitherWay(el, r)).filter(r => r.width > 0 && r.height > 0);
        for (let f = windowOf(owner(el))?.frameElement; f && out.length; f = windowOf(owner(f))?.frameElement) {
          const whole = eitherWay(f, rect(f));
          out = whole.length > 1 || within(f).some(turns) ? whole : out.map(r => {
            const m = mapping(f);
            return shared({x: m.x + r.x * m.sx, y: m.y + r.y * m.sy, width: r.width * m.sx, height: r.height * m.sy}, whole[0]);
          }).filter(r => r.width > 0 && r.height > 0);
        }
        return out;
      };
      // One that may have a closed root, which macOS 15 to 26 do not show. A name that the page never registered is only a tag, such as
      // the one around a whole page of Angular; a closed root in it is as unknown as one in a <div>.
      const isUnseen = el => !seesClosedRoots && tag(el).includes('-') && matches(el, ':defined') && !shadow(el);
      const everyIn = root => of(root, r => fn(Document, 'querySelectorAll')(r, '*'), r => fn(ShadowRoot, 'querySelectorAll')(r, '*'));
      // What a picture must not show: every field whose value is never read out and that has one, text drawn as dots, and what is not
      // read at all. All elements are looked at, also those a snapshot leaves out: one with aria-hidden is in the picture too. null: too
      // many for the time.
      const takeCovers = () => {
        const covers = new Map(), roots = [document], end = START + 2000;
        const cover = (el, list) => { if (list.length) covers.set(el, [...(covers.get(el) ?? []), ...list]); };
        let met = 0, hasUnseen = false;
        while (roots.length) {
          for (const el of everyIn(roots.pop())) {
            if (++met % 128 === 0 && performance.now() > end) return null;
            const name = tag(el), root = shadow(el), frame = frameDocument(el), t = name === 'input' ? inputType(el) : '';
            if (root) roots.push(root);
            if (frame) { roots.push(frame); continue; }
            meet(el);
            if (name in documents || name === 'object' || name === 'embed') cover(el, outward(el, [rect(el)]));
            else if (isUnseen(el)) { hasUnseen = true; cover(el, outward(el, [rect(el)])); }
            else if (name in values) {
              if ((!['checkbox', 'radio'].includes(t) || isTyped(el)) && values[name](el) !== '' && isSecret(el, t)) cover(el, outward(el, [rect(el)]));
              continue;
            } else if (isKeptEditor(el) && (first(el) || root)) cover(el, outward(el, [rect(el), textRect(el)]));
            for (let c = first(el); c; c = next(c)) {
              if (type(c) !== 3 || !data(c).trim()) continue;
              if (!isMasked(el)) break;   // the same for every text in it
              const editor = nearest(el, '[contenteditable]'), whole = editor && isEditor(editor) ? editor : null;
              cover(whole ?? el, outward(whole ?? el, whole ? [rect(whole), textRect(whole)] : [textRect(c)]));
            }
          }
        }
        // What such a root draws outside of its element: a click there still names the element.
        const step = Math.max(12, Math.sqrt(innerWidth * innerHeight / 4000));
        for (let y = step / 2; hasUnseen && y < innerHeight; y += step) {
          if (performance.now() > end) return null;
          for (let x = step / 2; x < innerWidth; x += step) {
            const el = hit(x, y);
            if (!el || !isUnseen(el)) continue;
            const isIn = r => x >= r.x && y >= r.y && x <= r.x + r.width && y <= r.y + r.height;
            if (!covers.get(el)?.some(isIn)) cover(el, [{x: x - step, y: y - step, width: 2 * step, height: 2 * step}]);
          }
        }
        return covers;
      };
      // Where a click on a control goes now, as `locate` finds it but without a scroll; null: it is not in view.
      const spotOf = el => {
        const around = chain(el);
        if (around.at(-1) !== top(document)) return null;
        const own = within(el).length, b = toTop(el, rect(el));
        if (around.slice(own).some(turns)) return null;
        if (!isBox(el) && !isField(el) && !(b.x < innerWidth && b.y < innerHeight && b.x + b.width > 0 && b.y + b.height > 0)) return null;
        const by = isBox(el) && !isSeen(el) ? shownLabels(el) : uploadBy(el);
        for (const e of by.length ? by : [el]) { const p = probe(e, chain(e), el); if (p.state === 'found') return p; }
        return null;
      };
      // `most`: how many numbers at most, 0: none.
      const takePlaces = () => {
        const els = most ? store.get(snapshot) : [];
        if (!els) return null;
        const covers = takeCovers(), marks = [], known = new Set(), v = visualViewport, k = v.scale;
        if (!covers) return {state: 'late'};
        for (let i = 0; i < els.length && marks.length < most; i++) {
          const el = els[i], r = known.has(el) ? '' : role(el);   // a text in a control has a ref too: the first is the control's own
          known.add(el);
          if (['', 'heading', 'image', 'frame'].includes(r)) continue;
          const p = spotOf(el);
          if (p) marks.push([i + 1, p.x, p.y, p.width, p.height]);
        }
        const list = [...covers.values()].flatMap((rs, i) => rs.map(r => [i, (r.x - v.offsetLeft) * k, (r.y - v.offsetTop) * k, r.width * k, r.height * k]));
        return {state: 'places', page: globalThis[PAGE] ??= String(Math.random()), width: innerWidth, height: innerHeight, covers: list, marks,
          address: address(location.href)};
      };

      if (op === 'places') { const places = takePlaces(); return places ? JSON.stringify(places) : 'stale'; }
      if (op === 'step') return JSON.stringify(step());
      if (op === 'pick present') return JSON.stringify(tellPresent(true));
      if (op === 'snapshot') return JSON.stringify(takeSnapshot());
      if (op === 'changes') return JSON.stringify(takeChanges());
      if (op === 'selection') return JSON.stringify(takeSelection());
      if (op === 'point' || op === 'pick') return JSON.stringify(lookAt(op === 'pick'));
      // #2795: questions of web.wait, about what a snapshot would tell now. Only yes or no goes out.
      const say = yes => JSON.stringify({state: yes ? 'yes' : 'no'});
      if (op === 'known') return say(states.has(since));
      if (op === 'shows') {
        const plain = s => clean(s).normalize('NFC').toLowerCase().trim(), text = plain(wanted);
        return say(text && readPage(2000).nodes.some(n => [n.label, n.text, n.value].some(s => s && plain(s).includes(text))));
      }
      const el = (store.get(snapshot) ?? picks.get(snapshot))?.[element - 1];
      if (!el) return 'stale';
      if (op === 'listed') {
        const now = readPage(2000);   // one that was cut did not come to all that is there
        return say(now.els.includes(el) || (now.truncated && chain(el).at(-1) === top(document)));
      }
      const around = chain(el);
      if (around.at(-1) !== top(document)) return JSON.stringify({state: 'replaced'});
      if (op === 'focused') { const a = active(); return JSON.stringify({state: a && chain(a).includes(el) ? 'focused' : 'not focused'}); }
      meet(el);
      if (op === 'choices' || op === 'choose') {
        const why = unfit(el);
        return JSON.stringify(why ? {state: why} : op === 'choices' ? {state: 'told', told: tellChoices(el)} : choose(el));
      }
      const frame = around.findIndex((e, i) => i > 0 && tag(e) in documents);
      if (frame > 0 && around.slice(frame).some(turns)) return JSON.stringify({state: 'turned'});
      // The first that gives a point; else the first that is covered.
      const best = list => {
        let place = {state: 'hidden'};
        for (const e of list) {
          const p = probe(e, chain(e), el);
          if (p.state === 'found') return p;
          if (place.state === 'hidden') place = p;
        }
        return place;
      };
      const find = list => {
        let place = best(list);
        for (const e of scroll ? list : []) {
          if (place.state === 'found') break;
          // display: contents has nothing to scroll to, so what is around it.
          const placed = chain(drawingOf(e, false)?.holder ?? e).find(o => getComputedStyle(o).display !== 'contents') ?? e;
          scrollTo(placed, {block: 'center', inline: 'center', behavior: 'instant'});
          place = best(list);
        }
        return place;
      };
      const drawnBy = isBox(el) && !isSeen(el) ? shownLabels(el) : [];
      const places = drawnBy.length ? drawnBy : uploadBy(el);
      let place = find(places.length ? places : [el]);
      // One that has a box, but where nobody can get to: far left of the page, or cut off by what is around it.
      if (place.state === 'hidden' && isBox(el) && !drawnBy.length) place = find(shownLabels(el));
      if (hold && place.state === 'found') keepPick(el, hold);   // #2840
      return JSON.stringify(place);
    } catch { return 'failed'; }
    """#
}
