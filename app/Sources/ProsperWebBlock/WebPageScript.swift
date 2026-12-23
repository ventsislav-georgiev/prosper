import WebKit

/// #2793: runs in the page's own world, in every frame, before any page code. It takes away what neither the rule list
/// nor the proxy sees (WebRTC, WebTransport) and what outlives its page (keepalive, sendBeacon, fetchLater): #2800
/// showed that such a request, answered with a redirect after the page is gone, reaches this Mac. It also takes away the
/// two calls that show a system panel and have no public delegate method (screen capture, sharing).
/// Left: a worker's own keepalive, which no page script reaches (measured there, accepted in OQ-2778).
package enum WebPageScript {
    @MainActor package static func userScript() -> WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    /// The page can change every global later, so the script keeps its own references.
    package static let source = #"""
    (() => {
      const W = window, F = W.fetch, R = W.Request, P = Proxy, get = Reflect.get, make = Reflect.construct, call = Reflect.apply;
      for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'WebTransport', 'fetchLater']) {
        delete W[name];
        delete Window.prototype[name];
      }
      if (W.MediaDevices) delete MediaDevices.prototype.getDisplayMedia;
      delete Navigator.prototype.share;
      delete Navigator.prototype.canShare;
      // An explicit keepalive: false wins over the one of a Request passed as the first argument.
      const strip = o => o === undefined || o === null ? {keepalive: false}
        : Object(o) !== o ? o
        : new P(o, {get: (t, k) => k === 'keepalive' ? false : get(t, k, t)});
      W.fetch = function fetch(...a) { return call(F, W, a.length ? [a[0], strip(a[1])] : a); };
      W.Request = new P(R, {construct: (t, a, n) => make(t, a.length ? [a[0], strip(a[1])] : a, n)});
      R.prototype.constructor = W.Request;
      Navigator.prototype.sendBeacon = function sendBeacon(url, body) {
        try {
          call(F, W, [url, {method: 'POST', mode: 'no-cors', credentials: 'include', body, keepalive: false}]).catch(() => {});
        } catch {}
        return true;
      };
    })();
    """#
}
