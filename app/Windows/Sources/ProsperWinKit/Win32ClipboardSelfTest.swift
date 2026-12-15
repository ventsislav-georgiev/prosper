// #2594 round 2 (QA q1588 n1): the delayed-rendering self-test, run by `Prosper.exe --selftest` on the CI runner (never
// by the unit tests: it writes the real clipboard). Office, Excel and browsers put formats on the clipboard with
// SetClipboardData(format, NULL) and render them only when a reader's GetClipboardData sends WM_RENDERFORMAT; the
// owner's SetClipboardData then runs inside the reader's open section. Whether that moves GetClipboardSequenceNumber
// is undocumented, and ClipboardListener.readChecked reads once more when it does. This test plays such an owner with
// a hidden message-only window, has a real ClipboardListener read it over Win32ClipboardSource into a throwaway store,
// and logs whether the number moved inside the render, so the CI log settles the question.
//
// No pump is needed: the listener reads on this thread, and a message sent to a window of the calling thread is a
// direct call of its window procedure, so GetClipboardData returns after the procedure answered WM_RENDERFORMAT.
import Foundation
import ProsperCore

#if os(Windows)
import WinSDK
#endif

/// Checks of the real Win32 clipboard for `Prosper.exe --selftest`.
public enum Win32Clipboard {
    #if os(Windows)
    /// The delayed-rendering round trip: a message-only window promises CF_UNICODETEXT (EmptyClipboard,
    /// SetClipboardData(CF_UNICODETEXT, NULL)), one `ClipboardListener.clipboardDidUpdate` over the real clipboard
    /// makes it render, and the listener must record exactly the rendered text in a store under the temp folder
    /// (removed after). `log` gets one line: the WM_RENDERFORMAT count, whether the sequence number moved inside the
    /// render, the numbers around the read and the listener's re-reads. The window is destroyed and its class
    /// unregistered on every path. Overwrites the real clipboard, as clipboardSelfTest does (accepted on CI). Nil
    /// when it passed, else what failed.
    @MainActor
    public static func delayedRenderSelfTest(log: (String) -> Void) -> String? {
        let text = "Prosper delayed-render selftest \(Foundation.UUID().uuidString.prefix(8))"
        var bytes: [UInt8] = []
        for unit in text.utf16 { withUnsafeBytes(of: unit.littleEndian) { bytes.append(contentsOf: $0) } }
        bytes.append(contentsOf: [0, 0])
        DelayedRenderOwner.start(bytes)
        defer { DelayedRenderOwner.start(nil) }

        let instance = GetModuleHandleW(nil)
        let className = "ProsperDelayedRenderSelfTest"
        let registered = className.withCString(encodedAs: UTF16.self) { name -> Bool in
            var wc = WNDCLASSEXW()
            wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.stride)
            wc.lpfnWndProc = delayedRenderWindowProc
            wc.hInstance = instance
            wc.lpszClassName = name
            return RegisterClassExW(&wc) != 0 || GetLastError() == Win32.errorClassAlreadyExists
        }
        guard registered else { return "delayed render: RegisterClassExW failed, error \(GetLastError())" }
        defer { _ = className.withCString(encodedAs: UTF16.self) { UnregisterClassW($0, instance) } }
        let created = className.withCString(encodedAs: UTF16.self) { name in
            CreateWindowExW(0, name, name, 0, 0, 0, 0, 0, Win32.hwndMessage, nil, instance, nil)
        }
        guard let window = created else { return "delayed render: CreateWindowExW failed, error \(GetLastError())" }
        // Declared after the class's defer, so it runs first: the window goes before its class.
        defer { _ = DestroyWindow(window) }

        guard OpenClipboard(window) else { return "delayed render: OpenClipboard failed, error \(GetLastError())" }
        let emptied = EmptyClipboard()
        SetLastError(0)
        // A NULL handle promises the format; the return is not judged (it may be NULL on success), the error and
        // IsClipboardFormatAvailable after the close are.
        _ = SetClipboardData(Win32.cfUnicodeText, nil)
        let promiseError = GetLastError()
        _ = CloseClipboard()
        guard emptied else { return "delayed render: EmptyClipboard failed" }
        guard promiseError == 0, IsClipboardFormatAvailable(Win32.cfUnicodeText) else {
            return "delayed render: SetClipboardData(CF_UNICODETEXT, NULL) did not promise the format, error \(promiseError)"
        }
        if DelayedRenderOwner.requests != 0 { return "delayed render: rendered before any read" }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prosper-delayed-render-\(Foundation.UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardStore(dir: dir, keySource: { ClipboardCrypto.key(secret: "prosper-delayed-render-selftest") },
                                   maxItems: { 10 })
        // No start(): the listener has no last sequence number, so this one update reads, and no listener window is
        // registered.
        let listener = ClipboardListener(source: Win32ClipboardSource(owner: window), store: store)
        var reports: [String] = []
        listener.report = { reports.append($0) }
        let sequenceBefore = GetClipboardSequenceNumber()
        let decision = listener.clipboardDidUpdate()
        let sequenceAfter = GetClipboardSequenceNumber()

        let renders = DelayedRenderOwner.renders
        let moved = renders.contains { $0.before != $0.after }
        let numbers = renders.map { "\($0.before)->\($0.after)" }.joined(separator: ", ")
        log("delayed render: WM_RENDERFORMAT asked \(DelayedRenderOwner.requests), rendered \(renders.count); "
            + "sequence number moved inside the render: \(moved ? "yes" : "no") (\(numbers)); around the read "
            + "\(sequenceBefore)->\(sequenceAfter); listener re-reads \(listener.rereads)")

        guard DelayedRenderOwner.requests == 1, renders.count == 1 else {
            return "delayed render: WM_RENDERFORMAT asked \(DelayedRenderOwner.requests) times, rendered "
                + "\(renders.count), expected 1 and 1"
        }
        guard let decision else {
            return "delayed render: the listener read nothing (\(reports.joined(separator: ", ")))"
        }
        // #2606: the row is sealed on the image worker and joins the store on this (the main) queue afterwards.
        guard listener.waitForImageWork(timeout: 10) else { return "delayed render: the text was not sealed within 10 s" }
        guard decision.kind == .text, decision.record != nil, store.items.count == 1, let row = store.items.first,
              row.kind == .text, store.text(for: row) == text else {
            return "delayed render: the rendered text was not recorded (decided \(String(describing: decision.kind)), "
                + "\(store.items.count) rows)"
        }
        return nil
    }
    #else
    /// The Mac build's stub: there is no Win32 clipboard to test.
    @MainActor
    public static func delayedRenderSelfTest(log: (String) -> Void) -> String? { nil }
    #endif
}

#if os(Windows)
/// The self-test window's state, read by its window procedure (a C function, so no captures). The loop thread only.
private enum DelayedRenderOwner {
    /// CF_UNICODETEXT's bytes (UTF-16LE with its NUL); nil outside the test.
    nonisolated(unsafe) static var bytes: [UInt8]?
    /// WM_RENDERFORMAT messages for CF_UNICODETEXT.
    nonisolated(unsafe) static var requests = 0
    /// Each successful render's sequence numbers just before and just after its SetClipboardData.
    nonisolated(unsafe) static var renders: [(before: DWORD, after: DWORD)] = []

    static func start(_ text: [UInt8]?) {
        bytes = text
        requests = 0
        renders = []
    }

    /// SetClipboardData of the text, on a clipboard someone else opened (WM_RENDERFORMAT) or this window opened
    /// (WM_RENDERALLFORMATS).
    static func render() {
        guard let bytes else { return }
        let before = GetClipboardSequenceNumber()
        guard Win32ClipboardSource.set(Win32.cfUnicodeText, bytes) else { return }
        renders.append((before, GetClipboardSequenceNumber()))
    }
}

/// WM_RENDERFORMAT for CF_UNICODETEXT renders the text into the reader's open clipboard; WM_RENDERALLFORMATS (the
/// window is being destroyed while still the owner, with the text unrendered) opens the clipboard, renders when it is
/// still the owner, and closes it; WM_DESTROYCLIPBOARD frees nothing (the clipboard owns rendered memory).
private func delayedRenderWindowProc(_ hwnd: HWND?, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
    switch message {
    case Win32.wmRenderFormat:
        if UINT(truncatingIfNeeded: wParam) == Win32.cfUnicodeText {
            DelayedRenderOwner.requests += 1
            DelayedRenderOwner.render()
        }
        return 0
    case Win32.wmRenderAllFormats:
        if DelayedRenderOwner.renders.isEmpty, OpenClipboard(hwnd) {
            if GetClipboardOwner() == hwnd { DelayedRenderOwner.render() }
            _ = CloseClipboard()
        }
        return 0
    case Win32.wmDestroyClipboard:
        return 0
    default:
        return DefWindowProcW(hwnd, message, wParam, lParam)
    }
}
#endif
