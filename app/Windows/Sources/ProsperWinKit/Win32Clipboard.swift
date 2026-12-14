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
    /// GMEM_MOVEABLE: the clipboard takes only movable global memory.
    public static let gmemMoveable: UINT = 0x0002
}
#endif
