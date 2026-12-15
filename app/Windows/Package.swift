// swift-tools-version: 6.0
import PackageDescription

// Prosper for Windows (#2561, docs/windows-app-design.md section 6). Its own package, so neither the Mac app's
// app/Package.swift nor its CI resolves it; it takes the shared logic from ProsperCore (../Core) by path and nothing
// else. windows-core.yml builds and runs it on Swift for Windows.
//
// W1 (#2565): `prosper-smoke`, a console tool that proves ProsperCore links and runs from a Windows exe: calc, units,
// a sealed ClipboardStore round trip, and where Foundation's UserDefaults persists. It is plain Foundation +
// ProsperCore, so `swift build` here also passes on the Mac. Platforms match ../Core/Package.swift.
let package = Package(
    name: "ProsperWindows",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "prosper-smoke", targets: ["ProsperSmoke"]),
        .executable(name: "Prosper", targets: ["ProsperWin"]),
    ],
    dependencies: [
        .package(path: "../Core"),
    ],
    targets: [
        .executableTarget(
            name: "ProsperSmoke",
            dependencies: [
                .product(name: "ProsperCore", package: "Core"),
            ]
        ),
        // W2 (#2567): `Prosper`, the Win32 shell (message-only window, main-queue pump, tray). A GUI-subsystem exe on
        // Windows, so starting it opens no console window. Swift emits `main`, and the WINDOWS subsystem makes the
        // linker look for WinMainCRTStartup, so the entry is set back to the CRT's mainCRTStartup (which calls
        // `main`). unsafeFlags are allowed in a root package; nothing depends on app/Windows. On the Mac the target is
        // a stub that prints a note and exits 64.
        .executableTarget(
            name: "ProsperWin",
            dependencies: [
                "ProsperWinKit",
                .product(name: "ProsperCore", package: "Core"),
            ],
            linkerSettings: [
                .linkedLibrary("User32", .when(platforms: [.windows])),
                .linkedLibrary("Shell32", .when(platforms: [.windows])),
                .unsafeFlags(
                    ["-Xlinker", "/SUBSYSTEM:WINDOWS", "-Xlinker", "/ENTRY:mainCRTStartup"],
                    .when(platforms: [.windows])
                ),
            ]
        ),
        // W3 (#2568): the shell's testable logic, one file per Windows service (DataFolder, WindowsDeviceKey, the
        // shared Win32 constants; W4 clipboard, W5 hotkey and launcher, W9 snippets add theirs here). ProsperWin is the
        // exe around it. Each service is #if os(Windows) where it calls Win32, so the Mac build compiles it too.
        // The Win32 libraries are named here because DPAPI (Crypt32), BCrypt, the known-folder call (Shell32) and
        // CoTaskMemFree (Ole32) are not all in every WinSDK submodule's autolink.
        .target(
            name: "ProsperWinKit",
            dependencies: [
                .product(name: "ProsperCore", package: "Core"),
            ],
            linkerSettings: [
                .linkedLibrary("Crypt32", .when(platforms: [.windows])),
                .linkedLibrary("Bcrypt", .when(platforms: [.windows])),
                .linkedLibrary("Shell32", .when(platforms: [.windows])),
                .linkedLibrary("Ole32", .when(platforms: [.windows])),
            ]
        ),
        // Rows for ProsperWinKit, run by `swift test` here on the Windows runner with real Win32 (DPAPI, temp folders
        // only, never the real %LOCALAPPDATA%\Prosper). On the Mac the Win32 rows compile out and one row skips.
        .testTarget(
            name: "ProsperWinKitTests",
            dependencies: [
                "ProsperWinKit",
                .product(name: "ProsperCore", package: "Core"),
            ]
        ),
    ]
)
