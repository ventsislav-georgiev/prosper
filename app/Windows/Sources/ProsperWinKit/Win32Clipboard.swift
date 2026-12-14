// Win32 values for the clipboard listener and the tray's menu-loop pump (#2569, W4), spelled out like Win32.swift's
// (WinUser.h, WinBase.h). A file of their own so Win32.swift is left to the slices that own it.
#if os(Windows)
import WinSDK

extension Win32 {
    /// WM_CLIPBOARDUPDATE: sent to a window registered with AddClipboardFormatListener after the clipboard changed.
    public static let wmClipboardUpdate: UINT = 0x031D
    /// WM_ENTERMENULOOP and WM_EXITMENULOOP: a menu's modal loop (TrackPopupMenu) started or ended.
    public static let wmEnterMenuLoop: UINT = 0x0211
    public static let wmExitMenuLoop: UINT = 0x0212
    /// CF_UNICODETEXT and CF_HDROP, the standard clipboard formats.
    public static let cfUnicodeText: UINT = 13
    public static let cfHDrop: UINT = 15
    /// #2572: CF_DIB and CF_DIBV5, the standard bitmap formats (a BITMAPINFOHEADER or BITMAPV5HEADER, then the
    /// colour table or masks, then the pixels). Windows synthesizes each from the other and from CF_BITMAP.
    public static let cfDib: UINT = 8
    public static let cfDibV5: UINT = 17
    /// GMEM_MOVEABLE: the clipboard takes only movable global memory.
    public static let gmemMoveable: UINT = 0x0002
    /// #2594 round 2 (QA q1588 n1): the delayed-rendering messages sent to the clipboard owner. WM_RENDERFORMAT
    /// (wParam: the format) asks for one format, with the clipboard already open by the reader; WM_RENDERALLFORMATS
    /// asks for every unrendered format before the owner is destroyed; WM_DESTROYCLIPBOARD tells the owner
    /// EmptyClipboard took the clipboard from it.
    public static let wmRenderFormat: UINT = 0x0305
    public static let wmRenderAllFormats: UINT = 0x0306
    public static let wmDestroyClipboard: UINT = 0x0307
}
#endif

/// #2594 (QA q1579 n1): the main-queue drain's re-entry guard. MainQueuePump.drain (ProsperWin/MessageLoop.swift)
/// runs through it, so a drain started from inside a drain (a main-queue block that runs a nested modal loop whose
/// WM_TIMER reaches the menu-loop pump) returns at once instead of re-entering libdispatch's main-queue callback.
/// Plain Swift, here beside the pump's other values so ProsperWinKitTests can drive it on the Mac too. One thread
/// only (the loop thread), so no lock.
public final class ReentryGuard {
    private var running = false

    public init() {}

    /// True while `run`'s body runs.
    public var isRunning: Bool { running }

    /// Runs `body` unless a `run` of this guard is already under way; false when it did not run.
    @discardableResult
    public func run(_ body: () -> Void) -> Bool {
        guard !running else { return false }
        running = true
        defer { running = false }
        body()
        return true
    }
}
