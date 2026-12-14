// Win32 values for the global hotkey and the launcher popup (#2574, W5), spelled out like Win32.swift's (WinUser.h,
// WinError.h, windef.h). A file of their own so Win32.swift and Win32Clipboard.swift are left to the slices that own
// them. RegisterHotKey's MOD_* flags are in HotKey.swift (WindowsHotKey.Modifier) so the mapping builds on the Mac.
#if os(Windows)
import WinSDK

extension Win32 {
    /// WM_HOTKEY: posted to the window that registered the hotkey; wParam is the id.
    public static let wmHotKey: UINT = 0x0312
    /// WM_ACTIVATE; the low word of wParam is WA_INACTIVE when the window loses activation.
    public static let wmActivate: UINT = 0x0006
    public static let waInactive: WPARAM = 0
    public static let wmKeyDownMsg: UINT = 0x0100  // WM_KEYDOWN as UINT; KeyboardHook has wmKeyDown as UInt (#2592)
    public static let wmChar: UINT = 0x0102
    public static let wmSetFont: UINT = 0x0030
    public static let vkReturn: WPARAM = 0x0D
    public static let vkEscape: WPARAM = 0x1B
    /// EN_CHANGE, the high word of WM_COMMAND's wParam when an edit control's text changed.
    public static let enChange: UINT = 0x0300
    /// EM_SETSEL (wParam 0, lParam -1 selects all).
    public static let emSetSel: UINT = 0x00B1

    public static let wsPopup: DWORD = 0x8000_0000
    public static let wsChild: DWORD = 0x4000_0000
    public static let wsVisible: DWORD = 0x1000_0000
    public static let wsExTopmost: DWORD = 0x0000_0008
    public static let wsExToolWindow: DWORD = 0x0000_0080
    public static let esAutoHScroll: DWORD = 0x0080
    public static let ssLeftNoWordWrap: DWORD = 0x000C
    public static let ssNoPrefix: DWORD = 0x0080
    public static let ssEndEllipsis: DWORD = 0x4000

    public static let swHide: Int32 = 0
    public static let swShow: Int32 = 5
    public static let swpNoActivate: UINT = 0x0010
    public static let swpShowWindow: UINT = 0x0040
    /// HWND_TOPMOST, `((HWND)-1)`.
    public static var hwndTopmost: HWND? { HWND(bitPattern: -1) }
    /// MONITOR_DEFAULTTONEAREST.
    public static let monitorDefaultToNearest: DWORD = 2
    /// GWLP_WNDPROC, for subclassing the popup's edit control with SetWindowLongPtrW.
    public static let gwlpWndProc: Int32 = -4
    /// COLOR_WINDOW; a class brush is `(HBRUSH)(COLOR_WINDOW + 1)`.
    public static let colorWindow: Int = 5
    /// IDC_ARROW, MAKEINTRESOURCE(32512).
    public static let idcArrow: Int = 32512
    /// FW_NORMAL, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH for
    /// CreateFontW.
    public static let fwNormal: Int32 = 400
    public static let defaultCharset: DWORD = 1
    public static let clearTypeQuality: DWORD = 5
    /// USER_DEFAULT_SCREEN_DPI.
    public static let defaultDpi: UINT = 96
    /// DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, `((DPI_AWARENESS_CONTEXT)-4)` (Windows 10 1703+).
    public static var dpiAwarenessContextPerMonitorAwareV2: DPI_AWARENESS_CONTEXT? { DPI_AWARENESS_CONTEXT(bitPattern: -4) }
}
#endif
