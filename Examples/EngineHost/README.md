# engine-host

The smallest host of the Prosper engine (#2704): a command-line tool in its own package that builds an
`EngineHost`, starts an `Engine` with the DCH component, prints the session feed's current list once (one
`title<TAB>state` line per session) and stops. It uses only the engine's public API, so building it proves that API
is public: a `package` symbol does not cross package lines.

## The dependency a real host writes

This example depends on the repo root by path. A host app depends on it by URL and pins the minor version, since the
public API may change between minors while it is young:

```swift
.package(url: "https://github.com/ventsislav-georgiev/prosper", .upToNextMinor(from: "2.x.0")),
```

with `.product(name: "ProsperEngine", package: "prosper")`, plus `ProsperEngineKernel` (EngineHost, ToolLocator,
EngineLog) and `ProsperDCH` (SessionFeed, SessionRow) for the types it names.

## Build

```sh
cd Examples/EngineHost
swift build
```

Running it (`.build/debug/engine-host /path/to/dch`) talks to that dch's sessions, read-only. Today it prints no
lines: the mapping from dch's list to sessions is still set by Prosper.app itself, so a host's feed lists none yet.
