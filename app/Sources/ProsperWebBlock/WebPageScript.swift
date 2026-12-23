import WebKit

/// #2793: runs in the page's own world, in every frame, before any page code. It takes away what neither the rule list
/// nor the proxy sees (WebRTC, WebTransport) and what outlives its page (keepalive, sendBeacon, fetchLater): #2800
/// showed that such a request, answered with a redirect after the page is gone, reaches this Mac. It also takes away the
/// two calls that show a system panel and have no public delegate method (screen capture, sharing), and the page's calls
/// to the clipboard. All of it is best effort: a page can look for a way around a script that shares its world.
/// Known ways around:
/// - A new frame with a source: the script does not reach the frame's first window, the one that is there before the
///   source loads, so the original functions can be taken from it (#2824).
/// - A frame whose reply starts with an unfinished comment and then waits: the document is there before the script runs.
///   So no script can be complete; only WebKit's lockdown mode keeps WebRTC out for good (#2824).
/// - A worker's own keepalive, which no page script reaches (measured in #2800, accepted in OQ-2778).
package enum WebPageScript {
    @MainActor package static func userScript() -> WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    /// The page can change every global later, so the script keeps its own references. Every object WebKit or the script
    /// reads options from has no prototype: a page's trap or getter on Object.prototype would be handed the original
    /// Request, or could set keepalive again.
    package static let source = #"""
    (() => {
      const W = window, F = W.fetch, R = W.Request, P = Proxy, O = Object, get = Reflect.get, make = Reflect.construct, call = Reflect.apply;
      for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'WebTransport', 'fetchLater']) {
        delete W[name];
        delete Window.prototype[name];
      }
      if (W.MediaDevices) delete MediaDevices.prototype.getDisplayMedia;
      delete Navigator.prototype.share;
      delete Navigator.prototype.canShare;
      if (W.Clipboard) for (const name of ['read', 'readText', 'write', 'writeText']) delete W.Clipboard.prototype[name];
      const X = Document.prototype.execCommand, lower = String.prototype.toLowerCase;
      const clipboard = {__proto__: null, copy: 1, cut: 1, paste: 1, pasteandmatchstyle: 1, pasteasplaintext: 1, pasteasquotation: 1};
      Document.prototype.execCommand = function execCommand(...a) {
        if (a.length) a[0] = `${a[0]}`;   // read once: an object could give another name the second time
        return a.length && clipboard[call(lower, a[0], [])] ? false : call(X, this, a);
      };
      // An explicit keepalive: false wins over the one of a Request passed as the first argument.
      const strip = o => o === undefined || o === null ? {__proto__: null, keepalive: false}
        : O(o) !== o ? o
        : new P(o, {__proto__: null, get: (t, k) => k === 'keepalive' ? false : get(t, k, t)});
      W.fetch = function fetch(...a) { return call(F, W, a.length ? [a[0], strip(a[1])] : a); };
      W.Request = new P(R, {__proto__: null, construct: (t, a, n) => make(t, a.length ? [a[0], strip(a[1])] : a, n)});
      R.prototype.constructor = W.Request;
      Navigator.prototype.sendBeacon = function sendBeacon(url, body) {
        try {
          call(F, W, [url, {__proto__: null, method: 'POST', mode: 'no-cors', credentials: 'include', body, keepalive: false}]).catch(() => {});
        } catch {}
        return true;
      };
    })();
    """#
}
