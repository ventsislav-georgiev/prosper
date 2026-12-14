// Win32 values the Windows shell uses, spelled out, in one place for every target of app/Windows (#2567 made it in
// ProsperWin/MessageLoop.swift; #2568 moved it here so ProsperWinKit's services and their tests share it).
#if os(Windows)
import WinSDK

/// Win32 values used by the shell, spelled out. Several are macros the Clang importer does not bring into Swift:
/// QS_ALLINPUT is an OR of version-conditional macros, HWND_MESSAGE and STD_OUTPUT_HANDLE are casts. Values are from
/// the Windows SDK headers (WinUser.h, WinBase.h, shellapi.h, Windows 8+ for QS_ALLINPUT's touch and pointer bits;
/// wincrypt.h/dpapi.h, bcrypt.h, KnownFolders.h for the data folder and the device key, #2568).
public enum Win32 {
    public static let infinite: DWORD = 0xFFFF_FFFF
    public static let waitObject0: DWORD = 0
    public static let waitTimeout: DWORD = 258
    public static let waitFailed: DWORD = 0xFFFF_FFFF
    /// QS_KEY | QS_MOUSE | QS_RAWINPUT | QS_TOUCH | QS_POINTER | QS_POSTMESSAGE | QS_TIMER | QS_PAINT | QS_HOTKEY |
    /// QS_SENDMESSAGE.
    public static let qsAllInput: DWORD = 0x1CFF
    public static let mwmoInputAvailable: DWORD = 0x0004
    public static let pmRemove: UINT = 0x0001
    public static let errorClassAlreadyExists: DWORD = 1410

    public static let wmNull: UINT = 0x0000
    public static let wmClose: UINT = 0x0010
    public static let wmQueryEndSession: UINT = 0x0011
    public static let wmQuit: UINT = 0x0012
    public static let wmEndSession: UINT = 0x0016
    public static let wmContextMenu: UINT = 0x007B
    public static let wmCommand: UINT = 0x0111
    public static let wmTimer: UINT = 0x0113
    public static let wmRButtonUp: UINT = 0x0205
    public static let wmApp: UINT = 0x8000
    /// HWND_MESSAGE, `((HWND)-3)`: the parent that makes a window message-only.
    public static var hwndMessage: HWND? { HWND(bitPattern: -3) }

    // #2568: the data folder and the device key.

    /// FOLDERID_LocalAppData {F1B32785-6FBA-4FCF-9D55-7B8E7F157091} (KnownFolders.h), spelled out so nothing depends
    /// on the importer bringing the DEFINE_KNOWN_FOLDER constant in or on linking uuid.lib for it.
    public static var folderIdLocalAppData: GUID {
        GUID(Data1: 0xF1B3_2785, Data2: 0x6FBA, Data3: 0x4FCF, Data4: (0x9D, 0x55, 0x7B, 0x8E, 0x7F, 0x15, 0x70, 0x91))
    }
    /// KF_FLAG_DEFAULT.
    public static let kfFlagDefault: DWORD = 0
    /// CRYPTPROTECT_UI_FORBIDDEN: DPAPI fails instead of showing a prompt.
    public static let cryptProtectUIForbidden: DWORD = 0x1
    /// BCRYPT_USE_SYSTEM_PREFERRED_RNG: BCryptGenRandom with no algorithm handle.
    public static let bcryptUseSystemPreferredRNG: ULONG = 0x2
    /// MOVEFILE_WRITE_THROUGH: MoveFileExW returns after the move is flushed to disk.
    public static let moveFileWriteThrough: DWORD = 0x8
    /// MOVEFILE_REPLACE_EXISTING. Named so a reader sees it is deliberately NOT passed for device.key (#1285).
    public static let moveFileReplaceExisting: DWORD = 0x1
}
#endif
