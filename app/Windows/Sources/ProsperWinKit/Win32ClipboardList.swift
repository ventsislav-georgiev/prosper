// Win32 values for the clipboard history list (#2571, W7), spelled out like Win32.swift's (WinUser.h). A file of its
// own so Win32.swift, Win32Clipboard.swift and Win32Launcher.swift are left to the slices that own them. The names
// differ from the UInt16 key codes in WindowsSnippetKeyboard.swift (vkTab) on purpose: these are WPARAM values as a
// WM_KEYDOWN or WM_CHAR carries them.
#if os(Windows)
import WinSDK

extension Win32 {
    /// VK_TAB and VK_DELETE, as WM_KEYDOWN's wParam.
    public static let vkTabKey: WPARAM = 0x09
    public static let vkDeleteKey: WPARAM = 0x2E
    /// 'P', as WM_KEYDOWN's wParam (Ctrl+P pins).
    public static let vkLetterP: WPARAM = 0x50
    /// VK_CONTROL, as GetKeyState's argument.
    public static let vkControlState: Int32 = 0x11
    /// The WM_CHAR a Tab and a Ctrl+P produce (TAB, DLE).
    public static let charTab: WPARAM = 0x09
    public static let charCtrlP: WPARAM = 0x10
}
#endif
