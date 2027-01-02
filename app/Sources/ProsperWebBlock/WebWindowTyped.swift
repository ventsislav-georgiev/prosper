import Foundation
import WebKit

/// #3691: which fields of a window got a key, a paste or a drop of the person. They are secret until the window closes, as a password field is
/// (WebReaderScript.isSecret), whatever the page makes of them: shown in clear, moved, or copied into another field.
///
/// The page's side runs in the reader's world, which the page cannot reach. It marks a field before any code of the page hears of the key, and asks
/// whose it was. Until the answer is there the field counts as the person's, and a document this script never ran in has only secret fields. Texts
/// that were typed stay in that world, to know a copy by; they are never sent anywhere.
///
/// Not held: what the page itself writes elsewhere (its plain text, its title, its console, a part of the text), and a field the person filled
/// by the mouse alone.
final class WebTypedNews: NSObject, WKScriptMessageHandlerWithReply {
    nonisolated static let name = "typed"

    @MainActor static var script: WKUserScript {
        WKUserScript(source: """
        (() => {
          const get = (C, k) => { const f = Object.getOwnPropertyDescriptor(C.prototype, k).get; return o => Reflect.apply(f, o, []); };
          const all = Document.prototype.querySelectorAll, attribute = Element.prototype.getAttribute;
          const values = { input: get(HTMLInputElement, 'value'), textarea: get(HTMLTextAreaElement, 'value'), select: get(HTMLSelectElement, 'value') };
          const inputType = get(HTMLInputElement, 'type'), editable = get(HTMLElement, 'isContentEditable'), textOf = get(Node, 'textContent');
          const parent = get(Node, 'parentNode'), root = get(Element, 'shadowRoot'), local = get(Element, 'localName'), now = get(ShadowRoot, 'activeElement');
          const nameOf = el => el instanceof HTMLInputElement ? 'input' : el instanceof HTMLTextAreaElement ? 'textarea' : el instanceof HTMLSelectElement ? 'select' : '';
          const valueOf = el => values[nameOf(el)]?.(el) ?? textOf(el);
          // One book for a page and the frames the reader reads.
          let home = globalThis;
          try { if (top.document) home = top; } catch {}
          const book = home[Symbol.for('typed')] ??= (() => {
            // #3708: `last` has the newest value of each field that was not empty, `done` the finished ones. The stages on the way to a value
            // are nobody's secret: "1" on the way to "1200" would hide every "1" of the page.
            const sure = new WeakSet(), asked = new WeakMap(), last = [], done = new Set(), waiting = new Set();
            const finish = value => {
              if (!value) return;
              done.delete(value);
              done.add(value);
              if (done.size > 500) done.delete(done.values().next().value);
            };
            const keeps = (el, value) => {
              const own = last.find(x => x.field.deref() === el);
              if (!value) finish(own?.value);   // it was emptied
              else if (own) own.value = value;
              else last.push({ field: new WeakRef(el), value });
            };
            return {
              documents: new WeakSet(), sure, asked, waiting, finish, keeps,
              has: el => sure.has(el) || (asked.get(el) ?? 0) > 0,
              holds: value => done.has(value) || last.some(x => x.value === value),
              ends: () => {
                for (const x of last) finish(x.value);
                for (const reads of waiting) reads();
              },
            };
          })();
          book.documents.add(document);
          const note = el => { if (book.sure.has(el)) book.keeps(el, valueOf(el)); };
          const mark = async el => {
            const value = valueOf(el), ended = [], reads = () => ended.push(valueOf(el));   // what was finished before the answer came
            book.waiting.add(reads);
            book.asked.set(el, (book.asked.get(el) ?? 0) + 1);
            let isPersons = true;
            try { isPersons = await webkit.messageHandlers.typed.postMessage(0) !== false; } catch {}
            book.waiting.delete(reads);
            if (isPersons) {
              book.sure.add(el);
              if (value) book.keeps(el, value);
              ended.forEach(book.finish);
              note(el);
            }
            book.asked.set(el, book.asked.get(el) - 1);
          };
          // The field, and each editor it is in.
          const fields = e => {
            let el = e.composedPath()[0];
            for (let inner; el instanceof Element && /-|^(article|aside|blockquote|body|div|footer|h[1-6]|header|main|nav|p|section|span)$/.test(local(el)) && root(el) && (inner = now(root(el)));) el = inner;
            if (nameOf(el)) return [el];
            const out = [];
            for (; el; el = parent(el)) if (el instanceof HTMLElement && attribute.call(el, 'contenteditable') !== null && editable(el)) out.push(el);
            return out;
          };
          const MOUSE = ['checkbox', 'radio', 'range', 'color', 'file'];   // these have an input event of a mere click
          const passwords = () => { for (const el of all.call(document, 'input[type=password]')) { book.sure.add(el); book.keeps(el, valueOf(el)); } };
          const typed = e => {
            if (!e.isTrusted || e.metaKey) return;
            for (const el of fields(e)) {
              if (e.type === 'input' && (nameOf(el) === 'select' || nameOf(el) === 'input' && MOUSE.includes(inputType(el)))) continue;
              mark(el);
              setTimeout(() => note(el));   // as the page wrote it anew
            }
          };
          const isEnd = e => e.type === 'focusout' || e.type === 'mousedown' || e.type === 'keydown' && (e.key === 'Enter' || e.key === 'Tab');
          const seen = e => {
            if (!e.isTrusted) return;
            passwords();
            for (const el of fields(e)) note(el);
            if (isEnd(e)) book.ends();
          };
          const listen = () => {
            for (const name of ['keydown', 'input']) window.addEventListener(name, typed, true);
            for (const name of ['focusin', 'focusout', 'mousedown', 'keydown', 'keyup', 'beforeinput']) window.addEventListener(name, seen, true);
          };
          listen();
          new MutationObserver(listen).observe(document, { childList: true });   // document.open() takes every listener away
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: WebReader.world.world)
    }

    /// Only where windows are on: a page alone is read as ever.
    @MainActor static func hears(_ controller: WKUserContentController) {
        guard WebWindow.isOn else { return }
        controller.addUserScript(script)
        controller.addScriptMessageHandler(WebTypedNews(), contentWorld: WebReader.world.world, name: name)
    }

    /// Answered in the same call, so the page has it before what is asked of it next. In doubt it was the person.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        replyHandler((message.webView as? WebBlockView)?.input.isAgents != true, nil)
    }
}

extension WebBlockView {
    /// The reader asks the book above: in a window the person used. What only an agent typed in is read as in a page.
    var keepsTyped: Bool { guardian.block?.opener != nil && input.personWasHere }
}
