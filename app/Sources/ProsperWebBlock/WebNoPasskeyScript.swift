import WebKit

/// #3350: runs in the page's own world, in every frame, before any page code, in every block but one made for a sign-in
/// (WebPasskeyScript). WebKit tells a page that passkeys work, but without an entitlement Prosper does not have, the question
/// fails after the person pressed Continue. So the page sees a browser without passkeys and goes to its other ways at once.
/// It is no protection: the page shares this world.
///
/// Known way around, as in WebPageScript (#2824): in a new frame with a source, the first window, there before the source
/// loads, still has WebKit's own functions. A question asked there fails as before.
enum WebNoPasskeyScript {
    @MainActor static func userScript() -> WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    /// Any other question goes on to WebKit, without a `publicKey`: a getter could give one the second time it is read.
    /// document.open runs it a second time in the same window, over its own functions.
    static let source = #"""
    (() => {
      const W = window, C = W.CredentialsContainer, P = Proxy, O = Object, X = DOMException, read = Reflect.get, call = Reflect.apply;
      for (const name of ['PublicKeyCredential', 'AuthenticatorAttestationResponse', 'AuthenticatorAssertionResponse', 'AuthenticatorResponse']) delete W[name];
      if (!C) return;   // not a secure page
      const without = o => new P(o, {__proto__: null, get: (t, k) => k === 'publicKey' ? undefined : read(t, k, t)});
      for (const name of ['get', 'create']) {
        const own = C.prototype[name];
        C.prototype[name] = {async [name](options) {
          if (O(options) !== options) return call(own, this, [options]);
          if (options.publicKey !== undefined) throw new X('The operation is not supported.', 'NotSupportedError');
          return call(own, this, [without(options)]);
        }}[name];
      }
    })();
    """#
}
