# engine-host

The smallest host of the Prosper engine (#2704): a command-line tool in its own package that builds an
`EngineHost`, starts an `Engine` with the DCH component, waits for the session feed's first list, prints it (one
`title<TAB>state` line per session) and stops. It uses only the engine's public API, so building it proves that API
is public: a `package` symbol does not cross package lines.

## The dependency a real host writes

This example depends on the repo root by path. A host app depends on it by URL and pins the minor version, since the
public API may change between minors while it is young:

```swift
.package(url: "https://github.com/ventsislav-georgiev/prosper", .upToNextMinor(from: "2.201.0")),
```

with `.product(name: "ProsperEngine", package: "prosper")`, plus `ProsperEngineKernel` (EngineHost, ToolLocator,
EngineLog) and `ProsperDCH` (SessionFeed, SessionRow) for the types it names, and `ProsperControl` (#2740:
ControlRegistry, ControlCommand, ControlServer) to serve ctl commands.

## Build

```sh
cd Examples/EngineHost
swift build
```

Running it (`.build/debug/engine-host /path/to/dch`) talks to that dch's sessions, read-only: it waits up to 10 s for
the feed's first list and prints one line per session of dch's default socket dir. The rows are the library's mapping
of dch's list (name, alias, state, counts, group, cwd); the model and effort, the transcript mapping and the extension
rows are Prosper.app's and never reach a host. The host names no pool keeper: it does not start `.agentPool` (#2714: a host that does names one, passes its own
`PoolConfig` to `Engine(host:components:pool:)` and reads `engine.agentPool`; the sample prints its status line then).
Per session it also prints the pending prompt, if any, and (#2709) the open X-ray question count its row carries, the
number of X-ray refs (`engine.xrayReader`) and the open pull requests' labels (`engine.transcriptReader`). (#2712: the
reader's `questions(session:)` lists the open questions themselves, each with the qid `SessionActions.answer` takes; #2726:
`engine.transcriptReader`'s `entries(session:tail:)` gives a session's last transcript entries.) It never
answers, starts or stops anything. It calls `engine.stop()` before it exits: a host stops its engine before dropping
it, since a dropped engine stops nothing it started (the pool's proxy, the session feed's dch follow processes) and
leaves the DCH settings it changed in place.

The ctl commands (#2740): the sample builds a `ControlRegistry` (ProsperControl) with `describe`
(`ControlRegistry.registerDescribe`), the engine's commands (`engine.registerControlCommands(into:)`: Prosper's
`sessions.*`, `history.*` and `xray.*` for DCH, `pool.*` and `ccpool.*` when the engine lists the pool) and one command
of its own, `sample.hello`. It writes none of the engine's commands itself. Only with `--ctl <socket path>` it serves
that registry on the socket (`ControlServer`) for 60 s, for example
`echo '{"cmd":"describe"}' | nc -U /Users/example/engine-host.sock`. `register(_:)` keeps the first command of a
name and returns false for a second one, so a host that registers its own command of an engine name before
`registerControlCommands` serves its own. The sample keeps no change log: a state-changing command runs and replies,
and nothing is recorded or can be undone. The off switch is the host store's `agentControlEnabled` (absent: on), and
the refusal is the registry's `offMessage`, "agent control is off".

Only with `--terminal <session name>` (#2705) it also opens that session's terminal: a `TerminalView` (ProsperTerminal,
reached through the umbrella's dependency) runs `engine.sessionActions?.attach(session:)` in a window it never shows,
prints the screen after 3 s and detaches. That attach is a dch client of the session, so it is off by default.
A host whose file also imports GhosttyTerminal (which has its own `TerminalView`) writes
`ProsperTerminal.TerminalView` there. Dropping a view detaches it (its client gets SIGHUP once the main actor runs);
`detach()` still ends it at once.
`follow(_:)` adds one link to the provider's `onChange` per call that outlives its view: follow a provider from a
long-lived view.
