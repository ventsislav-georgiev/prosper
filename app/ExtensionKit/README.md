# ProsperExtensionKit

The SDK for Prosper's extension API v2: the wire types, the client and the XPC contract that Prosper and a native
extension share (docs/extension-api-v2.md, sections 4 to 6). Foundation only, no dependencies, macOS 15 or later.

## Licence

GPLv3, like the rest of this repository (see the LICENSE file at the repository root).

## Using it from an extension

Today the package lives in this repository, so an extension depends on it by path:

```swift
dependencies: [
    .package(path: "../prosper/app/ExtensionKit"),
],
targets: [
    .target(name: "MyExtension", dependencies: [
        .product(name: "ProsperExtensionKit", package: "ExtensionKit"),
    ]),
]
```

Prosper itself uses it the same way (`.package(path: "ExtensionKit")` in app/Package.swift). Build it alone with
`swift build --package-path app/ExtensionKit`.

If you also depend on the repo-root package (ProsperEngine, for example to host extensions with its
`ProsperExtensions` products), use its `ProsperExtensionKit` product (`.product(name: "ProsperExtensionKit", package:
"prosper")`) and drop this path dependency: both declare the same `ProsperExtensionKit` module, and SwiftPM refuses a
graph that has it twice. Do not add both.

## Later

The kit gets its own repository (docs/extension-api-v2.md, section 3); the path dependency then becomes a URL one.
