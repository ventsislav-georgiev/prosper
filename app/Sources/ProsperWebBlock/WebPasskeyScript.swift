import WebKit

/// #3252: the page's half of a sign-in by phone. Runs in the page's own world, in every frame, before any page code, and only
/// in a block made for a sign-in. It takes the place of the browser's passkey calls and never calls WebKit's own: every kind
/// of question ends here or at WebPasskeys. The page shares this world, so nothing here is a protection of ours: whatever the
/// page sends is checked on the native side.
///
/// Known way around (#2948): in a new frame with a source, the first window, there before the source loads, still has
/// WebKit's own functions.
enum WebPasskeyScript {
    static let handler = "passkeys"

    @MainActor static func userScript() -> WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    /// It keeps its own references, as WebPageScript does. document.open runs it a second time in the same window. A message
    /// leaves out what the page left out, and names no origin: that comes from WebKit.
    static let source = #"""
    (() => {
      'use strict';
      const W = window, C = W.CredentialsContainer, K = W.PublicKeyCredential, A = W.AuthenticatorAssertionResponse;
      if (!C || !K || !A || !W.webkit?.messageHandlers?.passkeys) return;   // not a secure page: a browser has no passkeys there either
      const O = Object, call = Reflect.apply, make = O.create, def = O.defineProperty, protoOf = O.getPrototypeOf;
      const H = W.webkit.messageHandlers.passkeys, post = H.postMessage, U8 = Uint8Array, X = DOMException, T = TypeError, P = Promise, Str = String, then = P.prototype.then;
      const getter = (o, k) => O.getOwnPropertyDescriptor(o, k).get;
      const isView = ArrayBuffer.isView, tp = protoOf(U8.prototype), dp = DataView.prototype, isData = getter(tp, Symbol.toStringTag);
      const abLength = getter(ArrayBuffer.prototype, 'byteLength');
      const parts = p => [getter(p, 'buffer'), getter(p, 'byteOffset'), getter(p, 'byteLength')], ofArray = parts(tp), ofData = parts(dp);
      const aborted = getter(AbortSignal.prototype, 'aborted'), reason = getter(AbortSignal.prototype, 'reason');
      const on = EventTarget.prototype.addEventListener, off = EventTarget.prototype.removeEventListener;
      const isTop = W.top === W;
      const abc = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_', back = {__proto__: null};
      for (let i = 0; i < 64; i++) back[abc[i]] = i;
      const send = m => call(post, H, [m]);
      const isObject = v => v !== null && (typeof v === 'object' || typeof v === 'function');

      // The bytes now, not later: the page may change its buffer after the call. A view may be a part of its buffer.
      const bytes = v => {
        if (isView(v)) {
          const g = call(isData, v, []) === undefined ? ofData : ofArray;
          return new U8(new U8(call(g[0], v, []), call(g[1], v, []), call(g[2], v, [])));
        }
        call(abLength, v, []);   // throws a TypeError when it is not an ArrayBuffer
        return new U8(new U8(v));
      };
      const text = (b, most) => {
        if (b.length > most) return '';   // the native side refuses it, after the same wait as everything else
        let s = '';
        for (let i = 0; i < b.length; i += 3) {
          const n = b[i] << 16 | (b[i + 1] ?? 0) << 8 | (b[i + 2] ?? 0);
          s += abc[n >> 18] + abc[n >> 12 & 63] + (i + 1 < b.length ? abc[n >> 6 & 63] : '') + (i + 2 < b.length ? abc[n & 63] : '');
        }
        return s;
      };
      const buffer = s => {
        const b = new U8(s.length * 3 >> 2);
        for (let i = 0, k = 0, n = 0, bits = 0; i < s.length; i++) {
          n = (n << 6 | back[s[i]]) & 0xffff; bits += 6;
          if (bits >= 8) { bits -= 8; b[k++] = n >> bits & 255; }
        }
        return call(ofArray[0], b, []);
      };
      const failed = (name, words) => new X(words ?? 'The operation either timed out or was not allowed.', name);

      let count = 0, mine = null;
      const seed = text(crypto.getRandomValues(new U8(12)), 12);   // two documents never share a question's name
      call(on, W, ['pagehide', () => { if (mine) send({__proto__: null, op: 'stop', n: mine}); }]);

      // Asks the native side and waits for it or for the page's abort signal.
      const ask = (m, signal) => new P((yes, no) => {
        const n = m.n = seed + '.' + ++count;
        const stop = () => { if (mine === n) mine = null; send({__proto__: null, op: 'stop', n}); no(call(reason, signal, [])); };
        if (signal) call(on, signal, ['abort', stop, {__proto__: null, once: true}]);
        const done = f => v => { if (signal) call(off, signal, ['abort', stop]); if (mine === n) mine = null; f(v); };
        if (mine === null) mine = n;
        call(then, send(m), [
          done(r => r?.sig ? yes(r) : no(r?.no === 'SecurityError' ? failed(r.no, 'The relying party ID is not a registrable domain suffix of, nor equal to the current domain.') : failed('NotAllowedError'))),
          done(() => no(failed('NotAllowedError')))]);
      });
      const signalOf = o => { const s = o.signal; if (s === undefined) return null; call(aborted, s, []); return s; };
      const own = (o, values) => { for (const k in values) def(o, k, {__proto__: null, value: values[k], enumerable: false, configurable: true, writable: false}); return o; };
      const result = r => {
        const response = own(make(A.prototype), {__proto__: null, clientDataJSON: buffer(r.client), authenticatorData: buffer(r.auth), signature: buffer(r.sig), userHandle: r.user ? buffer(r.user) : null});
        return own(make(K.prototype), {__proto__: null, id: r.id, rawId: buffer(r.id), type: 'public-key', authenticatorAttachment: 'cross-platform', response,
          getClientExtensionResults: {getClientExtensionResults() { return {}; }}.getClientExtensionResults,
          toJSON: {toJSON() {
            const j = {clientDataJSON: r.client, authenticatorData: r.auth, signature: r.sig};
            if (r.user) j.userHandle = r.user;
            return {id: r.id, rawId: r.id, response: j, authenticatorAttachment: 'cross-platform', clientExtensionResults: {}, type: 'public-key'};
          }}.toJSON});
      };
      const checked = (self, o) => {
        if (!isObject(self) || protoOf(self) !== C.prototype) throw new T('Can only call this on instances of CredentialsContainer');
        if (o !== undefined && o !== null && !isObject(o)) throw new T('Type error');
        return o ?? {__proto__: null};
      };

      const hooks = {
        async get(options = undefined) {
          const o = checked(this, options), signal = signalOf(o), mediation = o.mediation === undefined ? 'optional' : Str(o.mediation), p = o.publicKey;
          if (mediation !== 'optional' && mediation !== 'required' && mediation !== 'silent' && mediation !== 'conditional') throw new T('Type error');
          if (signal && call(aborted, signal, [])) throw call(reason, signal, []);
          if (p === undefined) throw failed('NotSupportedError', 'Only passkeys are supported.');   // never WebKit's own: the next macOS may show a panel for another kind
          if (!isObject(p)) throw new T('Type error');
          const m = {__proto__: null, op: 'get', challenge: text(bytes(p.challenge), 1024)}, list = p.allowCredentials, rp = p.rpId, limit = p.timeout;
          if (list !== undefined) {
            const allow = [];
            let all = 0;
            const add = v => def(allow, allow.length, {__proto__: null, value: v, enumerable: true, configurable: true, writable: true});
            for (const c of list) { all++; if (Str(c.type) === 'public-key') add(text(bytes(c.id), 1023)); if (allow.length > 64) break; }
            if (all && !allow.length) add('');   // only kinds we do not know: refused, as in a browser
            m.allow = allow;
          }
          if (rp !== undefined) m.rpId = Str(rp);
          if (limit !== undefined) m.timeout = limit >>> 0;
          if (!isTop) return await ask({__proto__: null, op: 'frame'}, signal);   // refused there, after the usual wait
          if (mediation === 'silent') return null;
          if (mediation === 'conditional') return await new P((_, no) => { if (signal) call(on, signal, ['abort', () => no(call(reason, signal, [])), {__proto__: null, once: true}]); });
          return result(await ask(m, signal));
        },
        async create(options = undefined) {
          const o = checked(this, options), signal = signalOf(o);
          if (signal && call(aborted, signal, [])) throw call(reason, signal, []);
          return await ask({__proto__: null, op: 'create'}, signal);
        },
        async store(credential) { checked(this); throw failed('NotSupportedError', 'Storing is not supported.'); },
      };
      const statics = {
        async isUserVerifyingPlatformAuthenticatorAvailable() { return true; },
        async isConditionalMediationAvailable() { return false; },
        async getClientCapabilities() {
          return {conditionalCreate: false, conditionalGet: false, hybridTransport: true, passkeyPlatformAuthenticator: true, relatedOrigins: false,
            signalAllAcceptedCredentials: false, signalCurrentUserDetails: false, signalUnknownCredential: false, userVerifyingPlatformAuthenticator: true};
        },
      };
      const put = (o, k, value) => def(o, k, {__proto__: null, value, writable: true, enumerable: true, configurable: true});
      for (const k in hooks) put(C.prototype, k, hooks[k]);
      for (const k in statics) put(K, k, statics[k]);
      // These tell the system's own passkey store that a passkey is gone or renamed: not from a block.
      for (const k of ['signalUnknownCredential', 'signalAllAcceptedCredentials', 'signalCurrentUserDetails']) delete K[k];
    })();
    """#
}
