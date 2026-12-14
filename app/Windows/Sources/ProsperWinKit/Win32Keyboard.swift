// Win32 values the keyboard hook's own thread uses (#2592, QA q1576 n2), spelled out (WinUser.h). Kept apart from
// Win32.swift, which other slices edit.
#if os(Windows)
import WinSDK

extension Win32 {
    /// WM_USER: the filter PeekMessageW is given only to create the hook thread's message queue.
    static let wmUser: UINT = 0x0400
    /// PM_NOREMOVE.
    static let pmNoRemove: UINT = 0x0000

    // #2590: the UI Automation password check on the FocusWatchThread (UIAutomationFocus.swift).

    /// EVENT_OBJECT_FOCUS (WinUser.h).
    static let eventObjectFocus: DWORD = 0x8005
    /// WINEVENT_OUTOFCONTEXT: the callback runs in Prosper, delivered through the message loop of the thread that set
    /// the hook (the FocusWatchThread).
    static let wineventOutOfContext: DWORD = 0x0000
    /// WINEVENT_SKIPOWNPROCESS: no events for Prosper's own windows.
    static let wineventSkipOwnProcess: DWORD = 0x0002
    /// COINIT_APARTMENTTHREADED (objbase.h).
    static let coinitApartmentThreaded: DWORD = 0x2
    /// CLSCTX_INPROC_SERVER (wtypesbase.h).
    static let clsctxInprocServer: DWORD = 0x1
    /// RPC_E_CHANGED_MODE (winerror.h): COM is already initialized on this thread in another apartment.
    static let rpcEChangedMode = Int32(bitPattern: 0x8001_0106)
    /// UIA_IsPasswordPropertyId (UIAutomationClient.h).
    static let uiaIsPasswordPropertyId: Int32 = 30019
    /// LOAD_LIBRARY_SEARCH_SYSTEM32 (libloaderapi.h).
    static let loadLibrarySearchSystem32: DWORD = 0x0000_0800
    /// DESKTOP_READOBJECTS (WinUser.h).
    static let desktopReadObjects: DWORD = 0x0001
    /// UOI_NAME (WinUser.h).
    static let uoiName: Int32 = 2

    /// CLSID_CUIAutomation8 {E22AD333-B25F-460C-83D0-0581107395C9} (UIAutomationClient.h): Windows 8+ CUIAutomation,
    /// which hands out IUIAutomation2 (the timeouts). Spelled out, as `folderIdLocalAppData` is.
    static var clsidCUIAutomation8: GUID {
        GUID(Data1: 0xE22A_D333, Data2: 0xB25F, Data3: 0x460C, Data4: (0x83, 0xD0, 0x05, 0x81, 0x10, 0x73, 0x95, 0xC9))
    }
    /// IID_IUIAutomation2 {34723AFF-0C9D-49D0-9896-7AB52DF8CD8A}.
    static var iidIUIAutomation2: GUID {
        GUID(Data1: 0x3472_3AFF, Data2: 0x0C9D, Data3: 0x49D0, Data4: (0x98, 0x96, 0x7A, 0xB5, 0x2D, 0xF8, 0xCD, 0x8A))
    }
}
#endif
