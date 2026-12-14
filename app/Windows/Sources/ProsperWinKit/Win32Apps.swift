// Win32 values for the Start-menu app index and the launcher's app rows (#2575, W6), spelled out like Win32.swift's
// (KnownFolders.h, WinUser.h). A file of their own so Win32.swift and Win32Launcher.swift stay with the slices that
// own them; every name here was checked against `rg "static let <name>"` over app/Windows/Sources first.
#if os(Windows)
import WinSDK

extension Win32 {
    /// FOLDERID_Programs {A77F5D77-2E2B-44C3-A6A2-ABA601054A51}: the per-user Start menu's Programs folder
    /// (%APPDATA%\Microsoft\Windows\Start Menu\Programs).
    public static var folderIdPrograms: GUID {
        GUID(Data1: 0xA77F_5D77, Data2: 0x2E2B, Data3: 0x44C3, Data4: (0xA6, 0xA2, 0xAB, 0xA6, 0x01, 0x05, 0x4A, 0x51))
    }
    /// FOLDERID_CommonPrograms {0139D44E-6AFE-49F2-8690-3DAFCAE6FFB8}: the all-users Start menu's Programs folder
    /// (%ProgramData%\Microsoft\Windows\Start Menu\Programs).
    public static var folderIdCommonPrograms: GUID {
        GUID(Data1: 0x0139_D44E, Data2: 0x6AFE, Data3: 0x49F2, Data4: (0x86, 0x90, 0x3D, 0xAF, 0xCA, 0xE6, 0xFF, 0xB8))
    }
    /// SW_SHOWNORMAL, ShellExecuteW's nShowCmd.
    public static let swShowNormal: Int32 = 1
    /// SWP_NOZORDER: SetWindowPos keeps the window's place in the z-order (the popup's resize as its rows change).
    public static let swpNoZOrder: UINT = 0x0004
    /// VK_UP and VK_DOWN as WM_KEYDOWN's wParam: the launcher's row selection.
    public static let vkUpArrow: WPARAM = 0x26
    public static let vkDownArrow: WPARAM = 0x28
    /// #2598: SEE_MASK_FLAG_NO_UI (no error box on a failed ShellExecuteExW) and SEE_MASK_NOASYNC (wait for a DDE
    /// conversation before returning), SHELLEXECUTEINFOW's fMask (shellapi.h).
    public static let seeMaskFlagNoUI: ULONG = 0x0000_0400
    public static let seeMaskNoAsync: ULONG = 0x0000_0100
    /// #2598: COINIT_DISABLE_OLE1DDE (objbase.h), with COINIT_APARTMENTTHREADED (`coinitApartmentThreaded`) for the
    /// launch thread's COM, as the ShellExecuteEx documentation asks.
    public static let coinitDisableOle1Dde: DWORD = 0x4
    /// #2598: FILE_ATTRIBUTE_REPARSE_POINT (winnt.h) and INVALID_FILE_ATTRIBUTES (fileapi.h), GetFileAttributesW's.
    public static let fileAttributeReparsePoint: DWORD = 0x0000_0400
    public static let invalidFileAttributes: DWORD = 0xFFFF_FFFF
}
#endif
