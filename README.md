<div align="center">

<img width="128" height="128" src="assets/AppIcon.png" alt="Prosper icon">

# Prosper

**Your Mac, autocompleted.** A local-LLM command palette and system-wide autocomplete — plus a suite of native power-tools (windows, system monitors, menu-bar control, and more). 100% on-device.

[![Platform](https://img.shields.io/badge/Apple%20Silicon-black?logo=apple)](#install)
[![Release](https://img.shields.io/github/v/release/ventsislav-georgiev/prosper?label=release)](https://github.com/ventsislav-georgiev/prosper/releases/latest)
[![License](https://img.shields.io/badge/license-GPLv3-blue)](LICENSE)

<br>

<p align="center"><img width="960" height="724" alt="Command palette part 1 — calc, percentages, units, currency, time zones" src="https://github.com/user-attachments/assets/ab5b9ed2-ccbb-4e4f-8343-feb659ee0392" /></p>

<sub>Everything runs locally. No cloud, no daemon, no typed text leaving your machine.</sub>

</div>

---

## Features

**Modular by design.** Prosper ships lean and stays out of your way — most features are off until you switch them on, so you run only what you need; nothing else costs you memory, permissions, or a model download. And it's **local by architecture, not by promise**: Swift with in-process MLX inference, so nothing leaves your Mac but the one-time model pull. Jump to anything that catches your eye:

**⌨️ The command palette**
- [**Command palette**](#command-palette) — calc, units, currency, time zones, base64, shell, app launcher, file search… one hotkey, type, `⏎`.

**🖥️ Power tools for your whole Mac**
- [**System monitors**](#system-stats) — CPU, memory, GPU, network, temps, fans, battery & power, with rich live popovers in the menu bar.
- [**Window management**](#window-management) — drag-to-edge snapping plus custom drag-into-zone layouts.
- [**Menu-bar management**](#menu-bar-management) — hide and space your menu-bar icons.
- [**Calendar**](#calendar) — an Itsycal-style menu-bar calendar with month grid, event dots, and agenda.
- [**Browser router**](#browser-router) — make Prosper your default browser and route each link by domain.
- [**Input switching**](#input-switcher) — auto-set your keyboard input source by the focused app.
- [**Lid-stay-awake**](#openlid) — keep your Mac running with the lid closed, no charger or display required.

**⚡ Instant utilities**
- [**Clipboard history**](#clipboard-history) — searchable, pinnable history with automatic link / email / color typing.
- [**Translate**](#translate) — best translation plus alternatives, fully on-device.
- [**Text Viewer**](#text-viewer) — open Markdown and plain text files in a read-only window, formatted, nothing fetched from the web.
- [**QuickLinks & QuickDirs**](#quicklinks--quickdirs) — saved URL templates and per-directory actions.
- [**Snippets**](#snippets) — expand saved text with dynamic placeholders in any app.
- [**Bookmarks**](#bookmarks) — search and open bookmarks across 9 browsers at once.

**🎨 Make it yours**
- [**Themes**](#themes) — re-skin the whole app from a flat 12-token color palette.
- [**Extensions**](#extensions) — add commands in Lua with no recompile; install from the Marketplace.

**🤖 On-device AI** *(experimental)*
- [**Inline autocomplete**](#inline-autocomplete) — ghost-text continuations at your caret in *any* app.
- [**Coding agent**](#coding-agent) — a local, tool-using agent (`⌥G`): files, shell, MCP — no API key, no cloud.
- [**AI Models**](#ai-models) — download, load, rename, and add your own models from a Hugging Face URL.
- [**Personalization**](#on-device-personalization) — train a private LoRA on your accepted completions.

Everything is [private by design](#privacy) and [free & open source](#license) — built on a lot of great work we [gratefully credit](#acknowledgements).

---

## Install

```sh
brew install --cask ventsislav-georgiev/tap/prosper
```

<details>
<summary>Other ways to install</summary>

- **Direct download** — grab `Prosper-<version>.zip` from the [latest release](https://github.com/ventsislav-georgiev/prosper/releases/latest), unzip, drag to `/Applications`. Signed + notarized, so it opens normally — no Gatekeeper workaround.

</details>

---

## Command palette

`⌥Space` opens a floating palette. `⏎` pastes the result where you were typing, `Esc` cancels. The two clips above walk the expression commands end to end — calc → units → currency → time zones, then emoji → shell → live base64 → fuzzy app launch — without ever closing the palette.

| Command | Example | Result |
| --- | --- | --- |
| **Calc** | `128*24` · `52% of 900` · `120 + 10%` | `3072` · `468` · `132` |
| **Unit** | `1 year to minutes` | `525960 minutes` |
| **Currency** | `32 usd to eur` · `$30 CAD + 5 USD - 7 EUR` | today's FX (cached daily), mixed-currency math |
| **Time** | `2:30 pm HKT in Berlin` · `time in Tokyo` | cross-zone conversion, city or zone names |
| **App** | `o Safari` | launch app by name (fuzzy) |
| **Files** | `f report.pdf` | Spotlight file/folder search, open one |
| **Shell** | `> date` | run command, output inline |
| **Base64** | `base64 hi` / `unbase64 aGk=` | live dual-pane encode/decode |
| **Bookmarks** | `bm github` | search browser bookmarks (Chrome/Brave/Edge/Vivaldi/Opera/Arc/Safari/Firefox/Zen), open one |
| **Snippets** | `sn sig` · `sn add` | insert a saved snippet (dynamic placeholders); `add`/`rm`/`list` to manage |
| **QuickLink** | `ql gh anthropics/repo` | open a saved URL/path with `{query}` |
| **QuickDir** | `qd projects api` | browse a saved dir's subfolders, run its action on one |
| **Window** | `win left` / `win max` | snap the focused window (also `⌃⌥←→↑↓` / `⌃⌥⏎` / `⌃⌥C` global hotkeys) |
| **Emoji** | `:fire` | 🔥 |
| **Meta** | `:q` / `:c` / `:s` | quit / clear clipboard history / open Settings |
| **Translate** | *free text* (or `⌥L`) | best translation + alternatives, on-device |
| **Sessions** | `s tell api to run the tests` · `s what waits on me` | talk to your Claude and Codex sessions: [how it works](docs/sessions-mode.md) |


<p align="center"><img width="960" height="724" alt="Command palette part 2 — emoji, shell, live base64, fuzzy app launch" src="https://github.com/user-attachments/assets/987e6aae-5e03-4479-9030-9d63b2f41ea0" /></p>

> **Launch an app with one chord.** Select any app in the launcher and press `⌘⇧K` (or **Actions → Assign Shortcut…**) to bind a global hotkey that launches or focuses it — `⌘⇧D` for DBeaver, no runner in between. Manage them all in **Settings → Shortcuts → App Shortcuts**. These are Carbon hotkeys, so they need no Accessibility permission and they sync with your other Macs.

> **Bind an extension command to a chord.** **Settings → Shortcuts → Extension Commands** lists everything the enabled extensions can do and binds a hotkey that runs it outright — no launcher, nothing to type. Extensions that list a fixed set of targets are expanded one row each, so you can bind *one specific* System Settings pane, *one* Quick Toggle (dark mode, hidden files, empty Trash…), or *one* saved script. The defaults an extension ships with (OpenLid's `⌘⌥⌃L`) show up in the same list and are yours to rebind or turn off. Menu commands are the exception — they belong to whichever app is frontmost, so bind a Command Shortcut to **Menu Commands** and search them in the launcher instead.

> **Shortcut already taken?** Another launcher may own the hotkey (Raycast claims `⌥Space` by default). Prosper detects the conflict on launch and notifies; rebind in **Settings → Shortcuts**.

---

## System Stats

_Opt-in — turn on the modules you want in **Settings → System Stats**._ Native menu-bar system monitors in Prosper's style — **CPU, memory, GPU, network, temperatures, fans, battery, and power**. Pick which modules show and in what order; built entirely on public, on-device APIs (no Accessibility, Screen Recording, or root just to read your stats). Every sampler runs in microseconds and the bar updates once a second, so the monitors don't add measurable load to the thing they measure.

Click any module for a live history chart and full breakdown:

- **CPU** — per-core load bars, system/user/idle split, efficiency vs performance cores with live clocks, load average, uptime.
- **Memory** — app/wired/compressed usage, cached files, real kernel memory-pressure level, swap.
- **GPU** — utilization with renderer/tiler breakdown, a Neural-Engine estimate, VRAM, core count, FPS presented.
- **Network** — up/down throughput, live latency & jitter with a reachability badge, connectivity-history grid, active interface + MAC + Wi-Fi signal, local & public IP with country flag, and a per-process download/upload list.
- **Sensors** — full temperature list, fan speeds, labeled voltage/current rails.
- **Power** — live CPU, GPU, Neural Engine, and DRAM wattage with total.
- **Battery** — charge, health, cycle count, live draw, voltage, amperage, capacity, adapter wattage, time remaining.

<p align="center">
<img height="320" alt="System Stats — CPU popover" src="https://github.com/user-attachments/assets/226741ec-7b70-45e8-9433-ffd96bf542db" />
<img height="320" alt="System Stats — Memory popover" src="https://github.com/user-attachments/assets/4eeff975-a974-4a00-8d33-9142a2d5ca76" />
<img height="320" alt="System Stats — Network popover" src="https://github.com/user-attachments/assets/12c8e042-c3aa-47fe-a7e3-db7284cfdd33" />
<img height="320" alt="System Stats — GPU popover" src="https://github.com/user-attachments/assets/100b3d91-8c3d-4ee3-a368-6112b80c7860" />
</p>
<p align="center">
<img height="300" alt="System Stats — Power popover" src="https://github.com/user-attachments/assets/5c311744-5939-4b1a-a400-e558749ce180" />
<img height="300" alt="System Stats — Sensors popover" src="https://github.com/user-attachments/assets/1860ceb7-eb05-4af6-b803-b8f0fa7298a9" />
<img height="300" alt="System Stats — Battery popover" src="https://github.com/user-attachments/assets/40bed14b-4b2a-4575-94b6-421dfcd3a463" />
</p>

---

## Window management

Snap and tile windows without a separate window manager. Drag a window to a screen edge (or use `win left` / `win max` in the palette, or the `⌃⌥←→↑↓` / `⌃⌥⏎` / `⌃⌥C` global hotkeys) to snap it. For more than halves and quarters, define your own **layouts**: paint a grid in **Settings → Windows**, then drag a window into a zone to drop it there. Gaps are equal on every side. A stateless take on Rectangle's drag-snapping and Mosaic's drag-into-zone layouts.

<p align="center"><img width="960" alt="Window management — drag-into-zone Mosaic-style layouts" src="https://github.com/user-attachments/assets/4b288b0b-7017-4f37-a102-3e941730f3ec" /></p>

---

## Menu Bar Management

_Opt-in — turn it on in **Settings → Extensions**._ Hide menu-bar icons behind a divider you reveal on demand, add spacing between icons, and pick the chevron style — with **no Accessibility or Screen Recording permission** on a windowed menu bar. Which icons are tucked away is positional: ⌘-drag an icon to the left of the chevron to hide it, and back to the right to show it again — the same native gesture macOS already uses for arranging the bar, so Prosper never fights the system over icon order. The clickable chevron is a separate, always-on-screen item, so showing/hiding never sweeps it (or Prosper's own icon) off screen. A native take on Ice / Bartender.

<p align="center"><img width="688" alt="Menu Bar Management — hidden section revealed" src="https://github.com/user-attachments/assets/c928fc57-0174-41a3-bbcf-355061d9c0f4" /></p>

---

## Calendar

_Opt-in — turn it on in **Settings → Extensions**._ A menu-bar calendar in the spirit of Itsycal: click the date in your menu bar for a month grid with **event dots** (optionally colored per calendar), weekend highlighting, ISO week numbers, and an **agenda list** of upcoming events — click any day to see its events, double-click to jump to Calendar.app. The menu-bar icon comes in four styles (filled or outlined day badge, plain glyph, or a fully custom datetime pattern like `EEE, d MMM HH:mm`) with configurable text weight and font style, or hide it entirely and open the popup with a global shortcut. Pick which calendars show, set the first day of the week, resize the grid by dragging, and pin the popup to keep it open. Reads your macOS calendars via EventKit — asks for Calendar access on first enable, and everything stays on your Mac.

<p align="center"><img width="312" height="400" alt="Calendar — menu-bar month grid with event dots and agenda" src="https://github.com/user-attachments/assets/d9417d18-23ad-4a06-8984-6be36f68ee84" /></p>

---

## Browser router

_Opt-in — it hijacks the system default browser, so turn it on in **Settings → Extensions** first, then make Prosper your default from its settings pane._ Once enabled, every clicked link is routed to the right
browser by domain — work links to Chrome, personal to Safari, a localhost rule to
whatever you like. Set it up in **Settings → URL Dispatcher**: a one-click *Make
Prosper the Default Browser* button, a fallback browser for unmatched links, and a
**domain → browser** rule list (first match wins, plain substring). Nothing is
hardcoded; rules live in your config. A stateless port of [Finicky](https://github.com/johnste/finicky) /
Hammerspoon URL routing — and the Hammerspoon facade runs an existing
`hs.urlevent.httpCallback` config unmodified.

<p align="center"><img width="647" height="661" alt="URL Dispatcher — domain → browser routing rules" src="https://github.com/user-attachments/assets/532cc8b4-044a-4b2f-816b-234c5423c7a5" /></p>

---

## Input Switcher

_Opt-in — turn it on in **Settings → Extensions**._ Automatically set your keyboard input source by focused app. Pick one default input for every app, then add per-app overrides — choose an app and the input source it should use; when that app comes to the front Prosper switches the layout for you, and switches back to your default elsewhere. A native take on the common Hammerspoon input-switching recipe.

<p align="center"><img width="648" height="505" alt="Input Switcher — per-app keyboard input source" src="https://github.com/user-attachments/assets/7685d8a4-b5dc-4239-b178-aea5064ac01f" /></p>

---

## OpenLid

_Opt-in — off by default._ Keep your Mac awake with the lid closed — no external display or charger required. **Toggle Mac Awake** flips the clamshell-sleep override on/off, guarded by your battery, network, and AC-power state so it won't drain a disconnected laptop. **OpenLid Status** shows what's currently keeping it awake (read-only); **Toggle Display Awake** keeps the screen from sleeping / the screensaver from kicking in while the lid is open.

Works **out of the box** — no `sudo`, no Terminal, no `sudoers` edit. The lid override needs root, so Prosper installs a tiny privileged helper the first time you enable it (one-time approval in **System Settings → Login Items**); it uses no memory when idle. Choose Quit in Prosper's own menu and your Mac sleeps with the lid closed again at once. After any other end (an update, a crash, Quit in the Dock) the Mac first stays awake while Prosper comes back: up to 4 hours on mains power, about 2 minutes on battery. Nothing is installed unless you use the feature.

Inspired by: https://github.com/openlid/openlid

<p align="center"><img width="637" height="486" alt="OpenLid — keep Mac awake with the lid closed" src="https://github.com/user-attachments/assets/593086f9-089f-4e53-8431-3840aace222c" /></p>

---

## Clipboard history

_Opt-in — enable in **Settings → General**._ `⇧⌥A` opens a floating history (text, files, image previews). Blobs live on disk; concealed/transient types are skipped.

<p align="center"><img width="960" height="724" alt="prosper-demo-clipboard" src="https://github.com/user-attachments/assets/0c54151f-ed67-4606-b104-2164e914a903" /></p>

Text is auto-typed into **link / email / color** (with a color swatch preview) for at-a-glance icons and filtering. In-panel keys: `⏎` paste · `⌘.` pin (pinned entries sort to the top and survive eviction / clear-all) · `⌘E` rename · `⌘P` cycle the type filter · `⌘⌫` delete · `↑↓` navigate · `Esc` dismiss.

---

## Translate

`⌥L` (or just type a sentence) — best translation plus alternative renderings, entirely on-device. A single ambiguous word lists its candidate meanings; a full sentence picks up the context.

<p align="center"><img width="960" height="724" alt="prosper-demo-translate" src="https://github.com/user-attachments/assets/0683c69a-955c-434b-8448-b80758b4b64e" /></p>

---

## Text Viewer

A built-in extension. Prosper appears in Finder's **Open With** menu for plain text files (Markdown, logs, CSV, scripts, source code), and Files search rows for Markdown and `.txt` have an **Open in Prosper** action; from a terminal, `open -a Prosper <file>` opens any file but HTML there. The file opens in a read-only window with selection, Copy, Find (`⌘F`), Open in the default app and Reveal in Finder, and the window reloads when the file changes.

Markdown is shown formatted: headings, emphasis, code, nested and task lists, quotes, tables. Links show their full target on hover; web and mail links open on a click, links to other text files open in another viewer window, and any other local file is only revealed in Finder, never opened or run. Images inside the file's folder are drawn; images from the web are never downloaded.

Prosper does not make itself the default app for these files. **Settings → Text Viewer → Make Prosper the Default** does that for `.txt` and Markdown when you ask for it.

---

## QuickLinks & QuickDirs

Saved URLs with `{query}` templates and saved directories with per-dir actions — browse with a prefix, create new ones inline with `ql add` / `qd add`.

<p align="center"><img width="960" height="724" alt="prosper-demo-links" src="https://github.com/user-attachments/assets/a9a19b68-4f7d-4324-bbb4-dda5b2710ccb" /></p>

---

## Snippets

Insert saved text snippets with dynamic placeholders — type `sn`, pick one, and it expands at your caret in any app. Manage them inline: `sn add` opens a capture dialog, `sn rm` / `sn list` (an empty `sn` query lists everything).

---

## Bookmarks

Search and open browser bookmarks from the palette — type `bm` and filter across **Chrome, Brave, Edge, Vivaldi, Opera, Arc, Safari, Firefox, and Zen** at once. Refresh with `bm import`; `bm browsers` lists what was found.

---

## Themes

Re-skin the whole app — palette, menu-bar, and dock chrome — from a flat 12-token color palette, with instant redraw. Pick one in **Settings → Personalization**. Ships with the built-in neon-blue console theme and a warm **amber** theme; extensions can contribute their own (`[[contributes.themes]]` → `theme.json`). See [Writing extensions](extensions.md).

<p align="center"><img width="637" height="804" alt="Themes — re-skin the whole app from a 12-token palette" src="https://github.com/user-attachments/assets/ec16cd42-52fc-412f-be07-4cd6772e68a2" /></p>

---

## Extensions

Add commands without recompiling — small **Lua** scripts, auto-loaded, routed by regex. Manage in **Settings → Extensions**: enable/disable, edit live (everything lives in `~/.config/prosper/extensions`), reset bundled extensions to original, **install from GitHub** by pasting a repo URL, or browse the **Marketplace** to one-click-install (and publish) signed extensions — fresh installs stay untrusted until you grant trust. The marketplace opens in its own window with search, All / Themes / Extensions filters, and sort by recently updated or most downloaded.

<p align="center"><img width="764" height="523" alt="Extensions Marketplace — browse and install signed extensions" src="https://github.com/user-attachments/assets/29ba6637-b9fa-4f2b-907d-5bee73624229" /></p>

The built-in commands above (calc, currency, units, base64, quicklinks, quickdirs, snippets, window, open, find files, translate, shell, browser bookmarks, System Settings panes, kill process, saved scripts, app updates, paste as plain text, plus the OpenLid, clipboard auto-clear and URL-dispatcher automations) *are* Lua extensions — open them in Settings to see how they're written, or use them as templates. Extensions can also **contribute themes** (a flat 12-token palette that re-skins the whole app, including menu-bar/dock chrome — pick one in **Settings → Personalization**) and drive **system automation** — global hotkeys, key remaps, app launchers, screen/power control, filesystem watches — the Hammerspoon territory, with a facade that even loads an unmodified `~/.hammerspoon/init.lua`. See [Writing extensions](extensions.md).

---

## On-device AI *(experimental)*

The features below run a local LLM in-process. They're powerful but still maturing — quality and latency track the model and your Mac's RAM, so treat them as experimental and tune the model in **Settings → AI Models**.

### Inline autocomplete

_Opt-in · experimental — enable it (and grant Accessibility) in **Settings → Completions**._ Once on, type in *any* text field → Prosper shows a continuation as ghost text at the caret.

<p align="center"><img width="960" height="290" alt="prosper-demo-typing" src="https://github.com/user-attachments/assets/69ba3409-27c7-469d-91c6-2e2048dc3f46" /></p>

| Key | Action |
| --- | --- |
| `→` | accept whole suggestion |
| `Tab` / `⌥→` | accept one word (repeat to walk word-by-word) |
| `⌥Tab` | pass a literal Tab through (form navigation) |
| `Esc` | dismiss + stay quiet in that field until focus moves |
| `⌥.` | regenerate the suggestion in place |
| `⌃` + `` ` `` | force a fresh suggestion (also lifts an `Esc` mute) |

- **Type-through ghost** — keep typing what the ghost predicts and it absorbs your keystrokes in place (no flicker, no re-request); steer toward a different word and it snaps to your word instantly while the model catches up.
- **Always suggests** — quiet only for security: password managers, Secure Input, browser address bars (plus your own `Esc` / per-app rules). Whether the context is "enough" is your call, not the model's.
- **Screen-aware context** — nearby on-screen text and the visible conversation (local OCR), plus app/site-specific prompt context, sharpen suggestions in chat apps and browsers.
- **Live indicator** (optional accessory icon) — pulses while thinking, shows a lock under Secure Input, turns orange when generation failed (click it, or hit `⌥.`, to retry). The menu bar names the app holding Secure Input when completions are paused.
- **Electron/Chromium-aware caret tracking** — Slack, Discord & co. hide caret geometry from assistive tooling; Prosper unlocks their accessibility tree and pins the ghost to the real caret, baseline-aligned with your text.
- Completion length (short/medium/long), optional trailing space after the final word-accept, custom AI instructions, per-app/per-domain rules, hide-overlays-on-click — **Settings → Completions / Apps**. The menu-bar icon also toggles completions for the app you were just using.
- **Frees its own RAM** — the model unloads when you turn completions off, and after an idle timeout (default 2 min, configurable), reloading on demand. The inline hot path is untouched.

Typing `:name` also ghost-replaces with an emoji on accept.

### Coding agent

_Opt-in · experimental._ `⌥G` opens a chat window with a local, tool-using coding agent — it reads and edits files, runs shell commands, and calls MCP tools, all driven by a local model (default **Qwen3.6 35B-A3B** on Macs with 32 GB of RAM or more; a Mac that already has Qwen3-Coder 30B downloaded keeps it until Qwen3.6 is downloaded; lighter Qwen3 variants selectable in **Settings → Agent**). No API key, no cloud round-trip — the model server is loopback-only and never exposed to the network.

> First agent use downloads two things on demand (so an install that never opens the agent stays slim): the model, and the ~86 MB Codex helper binary (pinned release, SHA-256-verified). Both are cached for later launches.

<p align="center"><img width="640" height="506" alt="Coding agent — local tool-using chat window" src="https://github.com/user-attachments/assets/c9d12305-c91d-45ee-8ef9-687133ceef8b" /></p>

- **Real tool use** — file read/write, shell, and any MCP server you add; approvals surface inline so you stay in control of writes and commands.
- **Run from the terminal** — `prosper agent [--cwd <dir>] <prompt…>` queues a one-shot run against the already-running app (sessions persist).
- **Extensible** — bring your own **MCP servers** (`~/.config/prosper/mcp.json`), **lifecycle hooks** (`~/.config/prosper/hooks.json`, Claude Code-compatible schema), and **JS/TS plugins** (opencode-style, run on a sandboxed Bun host). Manage in **Settings → Agent**.

### AI Models

One place to manage every on-device model — **Settings → General → AI Models**. Download or delete models, load/unload them on demand, and watch live loaded-state and measured RAM as they come and go. Rename any model to a friendly label, or add your own from a Hugging Face URL (custom models slot in for the **coding agent**; inline autocomplete stays pinned to the Gemma 4 VLM). The picker is always sorted smallest-to-largest by RAM footprint. Nothing is downloaded until you actually use the feature that needs it.

<p align="center"><img width="640" height="606" alt="AI Models management" src="https://github.com/user-attachments/assets/ee5a74f6-6904-448d-aa1f-67e14c434748" /></p>

### On-device personalization

_Opt-in._ With personalization on, Prosper records your **accepted** completions to a local, encrypted-at-rest store (off by default; **Delete All** any time). From those it can train a per-user **LoRA adapter** on-device — the model learns *your* phrasing without anything leaving your Mac. Everything here is opt-in and stays local. Per-app behavior (force-enable accessibility for Electron/Chromium apps, caret-mirror fallback, custom instructions) is configurable in **Settings → Apps**.

---

## Local LLM limitations

- **Ghost text** renders in a floating overlay at the caret — macOS forbids drawing inside another app's text view. Accepting inserts via synthesized keystrokes / Accessibility.
- Quality/latency track the model: E2B is fast and light; E4B is better but slower.
- First launch downloads the model (~8.9 GB for the default E4B QAT 8-bit; smaller variants from ~4.3 GB) to the HuggingFace Hub cache at `~/.config/prosper/hf`; later launches are instant. (An existing `~/Documents/huggingface` cache from older builds is migrated there automatically on first run.)

---

## Agent control

Coding agents on your Mac (Claude Code, Codex and the like) can drive Prosper's Agent Sessions through a command-line interface: `ProsperApp ctl <command> [--json '<args>']`, run with the `ProsperApp` binary inside `Prosper.app` (`Contents/MacOS/ProsperApp`). It talks to the running app over a local socket and prints one JSON reply (exit 0 ok, 1 error, 2 Prosper not running). Start with `ProsperApp ctl describe`: it lists every command with its arguments and whether it changes anything.

- **Read** sessions, History, layouts, settings, extensions, themes and ccpool status; wait for a session to go idle (`sessions.wait`), read its screen or transcript, search its X-ray (`xray.search`, `xray.ref`) and read its X-ray prompts (`xray.chapters`), task list (`xray.tasks`), memories (`xray.memory`) and what began since you were last there (`xray.recap`). Reads always work.
- **Change** things the way the window does: start a session in a folder with a first prompt, put two side by side, resume from History with or without a message, say something to an idle session, rename, switch model or effort, switch layouts, change a setting.
- **Agent kits** — `kits.list` shows every installed kit with its pieces, settings and notes; `kits.install` installs one from `https://github.com/<owner>/<repo>` or a local folder, trusts it and applies it (with `off` pieces and `settings`); `kits.apply` updates or changes an installed kit; `kits.repair`, `kits.rollback` and `kits.remove` are the kit pane's buttons. With the switch on, a kits command approves its own config file changes (no sheet); the reply lists every config file change it approved (not the kit's own files) and the Claude Code permission, env and shell startup slots they write, and `ctl log` counts and names them. `kits.install` never replaces an installed extension.
- **You stay in control** — **Settings → General → Let agents control Prosper** turns every change off (reads still answer). Each change shows a short notice with **Undo** where an undo exists; `ProsperApp ctl log` lists the recent ones. A message to a session cannot start with `/` or `!`, and secrets are never readable.

```sh
ProsperApp ctl sessions.new --json '{"agent":"claude","cwd":"/Users/example/project","prompt":"Fix the failing test"}'
ProsperApp ctl sessions.say --json '{"name":"project","text":"Run the tests"}'
ProsperApp ctl sessions.wait --json '{"name":"project","changed":true}'
```

Claude can also open web pages beside its session, once you turn that on: [the browser pane](docs/browser-pane.md).

The [Prosper agent kit](https://github.com/ventsislav-georgiev/prosper-agentkit) installs these rules for Claude Code, so an agent learns the commands without being told.

---

## Menu bar & Settings

Prosper lives in the notification tray: toggle completions globally or per-app, switch completion length, open the runner/clipboard, check for updates, quit.

A full **Settings** window (`⌥\`) covers General (incl. AI Models) / Shortcuts / Windows / QuickLinks / QuickDirs / Extensions / Agent / Completions / Context / Apps / Personalization / Statistics / About — per-app enable lists, Disable-Tab list, model selector, custom AI instructions, hotkey rebinding, and usage stats.

The sidebar has a search field (`⌘F` to focus, `Esc` to clear): type part of any pane or section name — "mixer", "clipboard", "themes" — and picking a result jumps straight to that section, scrolled to and briefly highlighted. Extension sections are searchable too, and appear or vanish with the extension.

<p align="center"><img width="960" height="724" alt="prosper-demo-system" src="https://github.com/user-attachments/assets/e61519a5-1cc9-4452-ab09-aa7de9580adc" /></p>

---

## Permissions

Inline autocomplete needs one macOS privacy permission, requested when you enable the feature:

- **Accessibility** — drives the global keystroke tap: watch keys, read the focused field / caret, and insert accepted suggestions. The tap is an active session event tap, so Accessibility alone authorizes it — Input Monitoring (the listen-only HID grant) is not used.

Grant in **System Settings → Privacy & Security**. Settings → Context links straight to the pane and shows a live status check. (Screen Recording is needed only for screenshot / OCR context.)

---

## Updates

Prosper is **Developer ID-signed and notarized by Apple** — it opens normally, no Gatekeeper workaround. It auto-updates via [Sparkle](https://sparkle-project.org) straight from GitHub Releases — use **Check for Updates** in the menu, or update via `brew` (the cask sets `auto_updates true`, so both coexist).

---

## Support Prosper

Prosper is **free, and stays free** — every feature, no paywalls, no subscription. If it earns a place in your workflow and you'd like to chip in, there's an optional, pay-what-you-want supporter option in **Settings → Account** (think *buy me a coffee*). Entirely optional; nothing is gated behind it.

Optionally sign in (passwordless) to sync your settings across Macs — also free, and **end-to-end encrypted with a key that never leaves your devices**. The server stores only ciphertext; no one (not even us) can read your settings.

<p align="center"><img width="640" height="691" alt="Automatic end-to-end encrypted cloud settings sync" src="https://github.com/user-attachments/assets/f05b4961-9789-4043-ad2b-35047b0701cf" /></p>

---

## Privacy

All inference — including optional LoRA fine-tuning — is local and in-process. Personalization data (accepted completions) is stored on-device in an encrypted-at-rest database and never transmitted. Outbound network is limited to (1) the one-time model download on first launch, (2) at most one currency-rate fetch per day (only if you use the currency command), cached locally, (3) anonymous usage analytics (see below), and (4) — *only if you choose to sign in* — passwordless account and optional settings sync (end-to-end encrypted with an on-device key; the server only ever sees ciphertext). No typed text ever leaves your machine.

### Anonymous usage analytics

Prosper sends anonymous usage analytics once a day to help prioritize what to improve. It is **on by default and opt-out** — turn it off any time in **Settings → Analytics**, which also shows the *exact* payload that will be sent.

What's collected is strictly **counters and on/off flags** — never personal data:

- A random anonymous id (generated on-device, unlinkable to you or your data).
- App version, OS, locale, and the AI model ids you run.
- Per-feature usage **counts** for built-in extensions (e.g. how many times the calculator ran).
- **Counts only** of things you've customized — user extensions, MCP servers, hooks, commands, agents, quicklinks, shortcuts, plugins, per-app rules, etc.
- Settings state as booleans (enabled/disabled).

It **never** sends typed text, completion contents, your name, custom prompts/instructions, file paths, links, app/domain names, or any free text — only the counts and flags above. Data goes to [Aptabase](https://aptabase.com) (EU region).

---

## Extending Prosper

Prosper is free and open source. Extend it without touching the core: write **Lua extensions** (no recompile) — see [extensions.md](extensions.md) — or bring your own **MCP servers**, **agent lifecycle hooks**, and **JS/TS plugins** (see [Coding agent](#coding-agent)). Or build from source — `app/` (Swift) and `server/` (Cloudflare Worker) live in this repo.

To build your own app on what drives Prosper (agent sessions, terminals, global shortcuts, the account pool), depend on **ProsperEngine**, this repo's root Swift package, pinned to a minor version: `.package(url: "https://github.com/ventsislav-georgiev/prosper", .upToNextMinor(from: "2.201.0"))`. [Examples/EngineHost](Examples/EngineHost) is a small host; the CHANGELOG's Engine section lists each release's engine changes.

---

## Acknowledgements

Prosper takes inspiration — ideas, UI/UX, and implementation know-how — from a number of projects we admire:

- **[exelban/Stats](https://github.com/exelban/stats)** — the System Stats modules (CPU / RAM / GPU / network / disk / sensors / fans) and their popups. Much of our know-how for the private IOReport / IOHID sensor paths and the SMC fan-control sequence came from studying it.
- **[jordanbaird/Ice](https://github.com/jordanbaird/Ice)** — the menu-bar management (hiding, item spacing) and the event-tap wrapper.
- **[Itsycal](https://github.com/sfsam/Itsycal)** — the menu-bar calendar: icon styles, month grid, and agenda.
- **[openlid/openlid](https://github.com/openlid/openlid)** — the OpenLid lid-stay-awake feature.
- **[vorssaint/vorssaint-utils](https://github.com/vorssaint/vorssaint-utils)** — the per-app volume mixer: the process-tap + aggregate-device engine, the boost limiter, the microphone input picker and mute-everything sweep, and the panel's UI/UX; the drag-a-region screen-capture overlay behind Copy Text from Screen; and the Finder keyboard habits — F2 to rename the selection, ⌘X then ⌘V to move files into the front window, and ⌘V to save a copied image there as a PNG.
- **[Raycast](https://www.raycast.com)** & **[Alfred](https://www.alfredapp.com)** — the command palette / launcher, clipboard history, snippets, and QuickLinks.
- **[Cotypist](https://cotypist.app)** — on-device inline autocomplete.
- **[Hammerspoon](https://github.com/Hammerspoon/hammerspoon)** — the Lua automation / scripting bridge.
- **[Rectangle](https://github.com/rxhanson/Rectangle)** — drag-to-edge window snapping.
- **[Mosaic](https://www.lightpillar.com/mosaic.html)** — drag-into-zone window layouts.

Huge thanks to all of them — their work shaped ours. Also building on mlx-swift, swift-transformers, GRDB.swift, Sparkle, TOMLDecoder, and Apple's Vision / ScreenCaptureKit.

---

## License

Prosper is **free and open source**, licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE). You're free to use, study, modify, and redistribute it; derivative works must also be GPLv3. Every feature is free; [supporting](#support-prosper) the project is optional.
