// Win32 values the keyboard hook's own thread uses (#2592, QA q1576 n2), spelled out (WinUser.h). Kept apart from
// Win32.swift, which other slices edit.
#if os(Windows)
import WinSDK

extension Win32 {
    /// WM_USER: the filter PeekMessageW is given only to create the hook thread's message queue.
    static let wmUser: UINT = 0x0400
    /// PM_NOREMOVE.
    static let pmNoRemove: UINT = 0x0000
}
#endif
