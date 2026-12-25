// swift-tools-version: 6.0
import PackageDescription

// #2704: a host outside the engine package, built against its public API only (a `package` symbol does not cross
// package lines, so this build fails if the API it uses is not public). A real host writes the URL form instead:
// .package(url: "https://github.com/ventsislav-georgiev/prosper", .upToNextMinor(from: "2.201.0"))
let package = Package(
    name: "EngineHost",
    platforms: [
        .macOS(.v15)
    ],
    dependencies: [
        // The repo-root manifest (ProsperEngine). Named, so the products below resolve whatever the checkout's folder is called.
        .package(name: "ProsperEngine", path: "../.."),
    ],
    targets: [
        .executableTarget(
            name: "engine-host",
            dependencies: [
                .product(name: "ProsperEngine", package: "ProsperEngine"),
                .product(name: "ProsperEngineKernel", package: "ProsperEngine"),
                .product(name: "ProsperDCH", package: "ProsperEngine"),
                // #2740: the ctl framework (ControlRegistry, ControlCommand, ControlServer), to serve the engine's commands.
                .product(name: "ProsperControl", package: "ProsperEngine"),
                // #2761: the extension host (ExtensionRegistry) and its Mac services, to list an extensions folder.
                .product(name: "ProsperExtensions", package: "ProsperEngine"),
                .product(name: "ProsperExtensionsMac", package: "ProsperEngine"),
                // #2974: the web block (WebBlocks), to open one page.
                .product(name: "ProsperWebBlock", package: "ProsperEngine"),
            ],
            path: "Sources/engine-host"
        ),
    ]
)
