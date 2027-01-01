#!/usr/bin/env bash
# Assemble a Prosper.app bundle from the built Swift binary.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROFILE="${1:-release}"

BIN="$ROOT/app/.build/$PROFILE/ProsperApp"
if [[ ! -x "$BIN" ]]; then
  echo "error: $BIN not found. Run scripts/build.sh $PROFILE first." >&2
  exit 1
fi

# Staging a stale binary is silent poison: a dev bundle once shipped a 5h-old
# build and every validation "passed" against code that wasn't there. If any
# source is newer than the built binary, rebuild before staging.
if [[ -n "$(find "$ROOT/app/Sources" "$ROOT/app/Core/Sources" "$ROOT/app/ExtensionKit/Sources" -name '*.swift' -newer "$BIN" -print -quit)" ]]; then
  echo "bundle: sources newer than $BIN — rebuilding ($PROFILE)…" >&2
  bash "$ROOT/scripts/build.sh" "$PROFILE"
fi

APP="$ROOT/dist/Prosper.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/scripts/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN" "$APP/Contents/MacOS/ProsperApp"

# Stamp the version into the bundled Info.plist. The source scripts/Info.plist
# carries a placeholder; the real version comes from PROSPER_VERSION (set by CI
# from the pushed git tag, or by scripts/release.sh). Never edited by hand.
#   CFBundleShortVersionString — the marketing version, e.g. "2.1.0" or
#                                "2.1.0-beta.3" for a pre-release.
#   CFBundleVersion           — must be a monotonically increasing integer for
#                               Sparkle. Derived so that pre-releases sort BELOW
#                               their final and increase among themselves:
#                                 build = (MAJOR*1e6 + MINOR*1e3 + PATCH)*1000 + PRE
#                               where PRE = 999 for a final release and the beta
#                               number (1..998) for "-beta.N". Thus
#                                 2.55.0-beta.1 → 2055000001
#                                 2.55.0-beta.2 → 2055000002
#                                 2.55.0        → 2055000999  (> any of its betas)
#                                 2.54.0        → 2054000999  (< 2.55.0-beta.1)
#                               The ×1000 jump keeps the new scheme far above any
#                               build stamped by the old MAJOR*1e6+… formula, so
#                               already-installed clients still see newer builds.
VERSION="${PROSPER_VERSION:-}"
if [[ -n "$VERSION" ]]; then
  IFS=. read -r _maj _min _pat <<< "${VERSION%%-*}"
  # Pre-release component: 999 for a final build, else the trailing beta number.
  if [[ "$VERSION" == *-* ]]; then
    _pre="${VERSION##*.}"           # "2.55.0-beta.3" → "3"
    [[ "$_pre" =~ ^[0-9]+$ ]] || _pre=1   # tolerate "-beta" with no number
  else
    _pre=999
  fi
  _base=$(( (10#${_maj:-0}) * 1000000 + (10#${_min:-0}) * 1000 + (10#${_pat:-0}) ))
  BUILD=$(( _base * 1000 + (10#${_pre}) ))
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Info.plist"
  echo "Version: $VERSION (build $BUILD)"
fi
if [[ -f "$ROOT/scripts/AppIcon.icns" ]]; then
  cp "$ROOT/scripts/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi
# Menu-bar status icon (neon hand, transparent bg). Loaded via Bundle.main by
# MenuBarController.
if [[ -f "$ROOT/scripts/MenuBarIcon.png" ]]; then
  cp "$ROOT/scripts/MenuBarIcon.png" "$APP/Contents/Resources/MenuBarIcon.png"
fi
# Third-party notices (#822: the terminal's MIT licences). The standard About
# panel (orderFrontStandardAboutPanel) shows Contents/Resources/Credits.rtf.
cp "$ROOT/scripts/Credits.rtf" "$APP/Contents/Resources/Credits.rtf"

# Bundled system extensions (calc, …). These live in the package source tree;
# ExtensionRegistry loads them from Contents/Resources/extensions via
# Bundle.main. We copy the source dir directly (NOT the SwiftPM-generated
# Prosper_ProsperApp.bundle): a resource bundle at the .app root would break the
# code-signature seal, and one under Contents/Resources can't be found by
# SwiftPM's Bundle.module accessor (which looks at the .app root). See
# Package.swift / ExtensionRegistry.bundledSystemDir.
if [[ -d "$ROOT/app/Sources/ProsperApp/Resources/extensions" ]]; then
  /usr/bin/ditto "$ROOT/app/Sources/ProsperApp/Resources/extensions" \
    "$APP/Contents/Resources/extensions"
  # Dev-only extension tests (*.test.lua) aren't runtime code — keep them out of
  # the shipped app. The loader only runs each manifest's main entry anyway.
  /usr/bin/find "$APP/Contents/Resources/extensions" -name '*.test.lua' -delete
else
  echo "warn: Resources/extensions not found — system extensions won't ship." >&2
fi

# Bundled lexicon (word-frequency + bigram dictionaries) backing the non-LLM
# completion-candidate provider (Lexicon/SymSpell). Same seal-safe rationale as
# extensions above: copy the source dir straight into Contents/Resources and
# load via Bundle.main. See Autocomplete/Lexicon.swift.
if [[ -d "$ROOT/app/Sources/ProsperApp/Resources/lexicon" ]]; then
  /usr/bin/ditto "$ROOT/app/Sources/ProsperApp/Resources/lexicon" \
    "$APP/Contents/Resources/lexicon"
else
  echo "warn: Resources/lexicon not found — completion candidates degrade to OS lexicon only." >&2
fi

# Dependency resource bundles. Place them under Contents/Resources so they are
# part of the signed bundle. Two are read from there at run time:
# mlx-swift_Cmlx.bundle (default.metallib, asserted below) and
# GhosttyKit_GhosttyTerminal.bundle (the Agent Sessions terminal, #822: our
# libghostty-spm fork looks in Contents/Resources; upstream looks at the .app
# root and traps; release.yml asserts it shipped). The rest (GRDB/Crypto privacy
# manifests, swift-transformers Hub tokenizer fallbacks) have Bundle.module
# accessors that look at the .app root and so won't resolve them, but none are
# reached on the Gemma code path (swift-transformers only consults Hub.bundle
# for models whose tokenizer_config lacks a tokenizer_class; Gemma's has one).
shopt -s nullglob
for b in "$ROOT/app/.build/$PROFILE"/*.bundle; do
  cp -R "$b" "$APP/Contents/Resources/"
done
shopt -u nullglob

# Bundle the `dch` terminal binary into Resources so DchSessionServer can spawn
# it with zero user install ("user installs nothing" goal). DchCommand.dchPath
# probes Resources/dch first. Build it fresh from the sibling dch clone when
# present (canonical fork, version-locked to this build); a prebuilt dch there
# (release.yml stages the release asset, #865) is copied as is; otherwise fall
# back to a dch already on PATH. The final --deep reseal signs it as part of the bundle.
DCH_SRC="${DCH_SRC:-$ROOT/../dch}"
if [[ -f "$DCH_SRC/Makefile.in" ]]; then
  ( cd "$DCH_SRC" && ./configure >/dev/null 2>&1 && make >/dev/null 2>&1 ) \
    || echo "warn: dch build failed — falling back to PATH copy." >&2
fi
if [[ -x "$DCH_SRC/dch" ]]; then
  cp "$DCH_SRC/dch" "$APP/Contents/Resources/dch"
elif command -v dch >/dev/null 2>&1; then
  cp "$(command -v dch)" "$APP/Contents/Resources/dch"
else
  echo "warn: dch not found ($DCH_SRC or PATH) — Remote Terminal won't spawn sessions." >&2
fi

# Apple MLX loads its GPU kernels from default.metallib inside
# mlx-swift_Cmlx.bundle (staged by scripts/build.sh via xcodebuild — plain
# `swift build` can't compile Metal shaders). Without it the app aborts on the
# first model load: "MLX error: Failed to load the default metallib." Fail the
# bundle rather than ship a signed app that crashes on startup.
METALLIB="$APP/Contents/Resources/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"
if [[ ! -f "$METALLIB" ]]; then
  echo "error: $METALLIB missing — MLX will crash on model load. Run scripts/build.sh $PROFILE first." >&2
  exit 1
fi

# Code-signing identity. A STABLE identity (self-signed cert or Developer ID)
# makes macOS keep TCC grants (e.g. Accessibility) across rebuilds:
# the grant is keyed to the signing identity, not the per-build cdhash that
# ad-hoc signing ("-") produces — which is why ad-hoc builds lose the grant on
# every rebuild (the toggle stays ON in System Settings but no longer matches the
# new binary). Resolution order:
#   1. $PROSPER_SIGN_IDENTITY (explicit; CI sets this from an imported cert)
#   2. a "Developer ID Application: … (TEAMID)" cert (notarizable, prompt-free)
#   3. a keychain identity named "Prosper Self-Signed" (scripts/make-signing-cert.sh)
#   4. ad-hoc "-" (works, but the TCC grant resets each rebuild)
IDENTITY="${PROSPER_SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  # Prefer a real Developer ID Application cert when one is installed — that is
  # the only identity that can be notarized (clean, prompt-free first launch).
  DEVID_LINE=$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application" | head -n1 || true)
  if [[ -n "$DEVID_LINE" ]]; then
    # Sign by the full common name so a single Team's cert is unambiguous.
    IDENTITY=$(sed -E 's/.*"([^"]+)".*/\1/' <<< "$DEVID_LINE")
  elif security find-identity -v -p codesigning 2>/dev/null | grep -q "Prosper Self-Signed"; then
    IDENTITY="Prosper Self-Signed"
  fi
fi
IDENTITY="${IDENTITY:--}"

# Notarization is only possible with a Developer ID Application cert. When that is
# the identity, we sign with the Hardened Runtime (--options runtime) + a secure
# timestamp + entitlements — all mandatory for the notary service to accept the
# app. Other identities keep the legacy ad-hoc/self-signed path (no hardened
# runtime: a restricted entitlement would make AMFI kill the launch without a
# provisioning profile).
NOTARIZE=0
TEAM_ID=""
if [[ "$IDENTITY" == "Developer ID Application"* ]]; then
  NOTARIZE=1
  # Extract the 10-char Team ID from the trailing "(TEAMID)" in the cert name.
  TEAM_ID=$(sed -E 's/.*\(([A-Z0-9]{10})\).*/\1/' <<< "$IDENTITY")
  echo "Signing: $IDENTITY — Developer ID, Hardened Runtime (notarizable)."
elif [[ "$IDENTITY" == "-" ]]; then
  echo "Signing: ad-hoc (TCC grants reset on each rebuild; run scripts/make-signing-cert.sh for a stable identity, or import a Developer ID cert to notarize)."
else
  echo "Signing: $IDENTITY (stable, self-signed — TCC grants persist, but NOT notarizable; import a Developer ID cert for prompt-free launches)."
fi

# codesign flag set shared by every signature in this bundle. Hardened Runtime +
# secure timestamp are required by the notary service and harmless elsewhere
# (but a timestamp needs network, so only request it when notarizing).
SIGN_FLAGS=(--force --sign "$IDENTITY")
if [[ "$NOTARIZE" == 1 ]]; then
  SIGN_FLAGS+=(--options runtime --timestamp)
fi

# Bundle the Sparkle framework. The binary links @rpath/Sparkle.framework, but
# SwiftPM only stages it under .build (inside the xcframework) — it is never
# copied into the app. Copy it into Contents/Frameworks and add the matching
# rpath so dyld resolves it at runtime (without this the app aborts on launch:
# "Library not loaded: @rpath/Sparkle.framework").
SPARKLE=$(/usr/bin/find "$ROOT/app/.build/artifacts" \
  -path '*/Sparkle.xcframework/*/Sparkle.framework' -type d 2>/dev/null | /usr/bin/head -n1)
if [[ -n "$SPARKLE" ]]; then
  mkdir -p "$APP/Contents/Frameworks"
  /usr/bin/ditto "$SPARKLE" "$APP/Contents/Frameworks/Sparkle.framework"
  if ! otool -l "$APP/Contents/MacOS/ProsperApp" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/ProsperApp"
  fi
  # Sign the framework + its nested helpers (Autoupdate/Updater.app, XPC) first.
  codesign "${SIGN_FLAGS[@]}" --deep "$APP/Contents/Frameworks/Sparkle.framework" >/dev/null 2>&1 || \
    echo "warn: codesign Sparkle.framework failed." >&2
else
  echo "warn: Sparkle.framework not found under .build/artifacts — auto-update will not load." >&2
fi

# Bundle the llama framework (llama.cpp binaryTarget backing LlamaInlineEngine).
# Same @rpath story as Sparkle above. macOS slice only; ditto follows the
# Versions/A symlink layout correctly.
LLAMA_FW=$(/usr/bin/find "$ROOT/app/.build/artifacts" \
  -path '*/llama.xcframework/macos-*/llama.framework' -type d 2>/dev/null | /usr/bin/head -n1)
if [[ -n "$LLAMA_FW" ]]; then
  mkdir -p "$APP/Contents/Frameworks"
  /usr/bin/ditto "$LLAMA_FW" "$APP/Contents/Frameworks/llama.framework"
  if ! otool -l "$APP/Contents/MacOS/ProsperApp" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/ProsperApp"
  fi
  codesign "${SIGN_FLAGS[@]}" --deep "$APP/Contents/Frameworks/llama.framework" >/dev/null 2>&1 || \
    echo "warn: codesign llama.framework failed." >&2
else
  echo "warn: llama.framework not found under .build/artifacts — llama inline engine will not load." >&2
fi

# Optional coding-agent helper: the Codex binary at Contents/Helpers/codex (resolved
# first by AgentController.resolveCodexExecutable). On-demand by design — a missing
# helper is expected, not a failure: the app downloads the pinned, SHA-256-verified
# release into Application Support on first agent use (keeps the base app ~86 MB
# slimmer). This only stages a binary already on the build machine.
"$ROOT/scripts/bundle-codex.sh" "$APP" "$IDENTITY" || \
  echo "warn: bundle-codex.sh failed; codex will be downloaded on first agent use." >&2

# Bun plugin host: always stage plugin-host.js; stage the bun runtime only if one is
# available at build time (on-demand download otherwise — keeps the base app slim).
# A build-time bun whose version is not the pin fails the build (#182): the plugin
# host is tested against the pinned release only.
"$ROOT/scripts/bundle-bun.sh" "$APP" "$IDENTITY"

# Privileged lid-sleep helper daemon (ProsperHelper) behind openlid's "keep
# awake with the lid closed". It runs `pmset -a disablesleep` as root via launchd,
# so the feature needs NO sudoers entry. The app installs it lazily through
# SMAppService.daemon — only the first time the user actually disables lid sleep —
# and it idle-exits when no client is connected, so it costs nothing until used.
#
# Two pieces must ship in the bundle and be sealed by the final signature:
#   1. the executable at Contents/MacOS/ProsperHelper
#   2. the launchd plist at Contents/Library/LaunchDaemons/<label>.plist whose
#      BundleProgram points at (1) and whose MachServices advertises the XPC port.
LID_HELPER_BIN="$ROOT/app/.build/$PROFILE/ProsperHelper"
# Generic label — daemon does lid-sleep + remote-wake + fan control. The legacy
# .lidhelper item is unregistered once on launch (LidSleepHelper.migrateLegacyLabelOnLaunch).
LID_HELPER_LABEL="eu.illegible.prosper.helper"
if [[ -x "$LID_HELPER_BIN" ]]; then
  cp "$LID_HELPER_BIN" "$APP/Contents/MacOS/ProsperHelper"
  mkdir -p "$APP/Contents/Library/LaunchDaemons"
  cat > "$APP/Contents/Library/LaunchDaemons/$LID_HELPER_LABEL.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LID_HELPER_LABEL</string>
	<key>BundleProgram</key>
	<string>Contents/MacOS/ProsperHelper</string>
	<key>MachServices</key>
	<dict>
		<key>$LID_HELPER_LABEL</key>
		<true/>
	</dict>
	<!-- RunAtLoad: launch on every boot/login so the daemon can read its
	     remote-wake config and, if enabled, go resident + hold the IOPMConnection
	     dark-wake observer (a launchd job is DEFERRED in dark wake, so it MUST
	     already be running). Disabled (the default) → it idle-exits in ~10s, so
	     lid-only users pay almost nothing. -->
	<key>RunAtLoad</key>
	<true/>
	<!-- KeepAlive ONLY on abnormal exit. The daemon idle-exits with a clean
	     exit(0) (SuccessfulExit=true) → launchd leaves it down, preserving "costs
	     nothing when disabled". But a CRASH while remote-wake is armed would
	     otherwise kill the feature silently until the next reboot (the dark-wake
	     observer is resident-only; nothing re-launches it while asleep). So restart
	     only on a non-zero/signal exit, where RunAtLoad-equivalent re-init reads the
	     config and re-arms. A crash while disabled just re-idle-exits cleanly,
	     after the lid grace if it finds sleep disabled (#2872). -->
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>AssociatedBundleIdentifiers</key>
	<array>
		<string>eu.illegible.prosper</string>
	</array>
</dict>
</plist>
PLIST
  # Sign the helper explicitly (hardened runtime + timestamp when notarizing) so
  # it carries the right identity before the final --deep reseal. The daemon
  # accepts XPC only from a client matching this same Team's Developer ID
  # requirement (see ProsperHelper/main.swift), so a stable identity matters.
  codesign "${SIGN_FLAGS[@]}" "$APP/Contents/MacOS/ProsperHelper" >/dev/null 2>&1 || \
    echo "warn: codesign ProsperHelper failed." >&2
else
  echo "warn: $LID_HELPER_BIN not found — lid-stay-awake (openlid) will be inert. Run scripts/build.sh $PROFILE first." >&2
fi

# #3200: the read-only root daemon of Process Inspector (ProsperProcessHelper). A bundle carries it only with
# PROSPER_PROCESS_HELPER=1, which the release workflow sets (#3322). launchd starts it when the app asks for its Mach service,
# and it ends by itself: no RunAtLoad, no KeepAlive.
if [[ "${PROSPER_PROCESS_HELPER:-}" == 1 ]]; then
  PROCESS_HELPER_BIN="$ROOT/app/.build/$PROFILE/ProsperProcessHelper"
  PROCESS_HELPER_LABEL="eu.illegible.prosper.processhelper"
  # Whom the app talks to: ProcessHelperSignature.helper, word for word (ProcessHelperServiceSourceTests compares them).
  PROCESS_HELPER_RULE='identifier "eu.illegible.prosper.processhelper" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "V5XV3994L8"'
  [[ -x "$PROCESS_HELPER_BIN" ]] || { echo "error: $PROCESS_HELPER_BIN not found. Run scripts/build.sh $PROFILE first." >&2; exit 1; }
  cp "$PROCESS_HELPER_BIN" "$APP/Contents/MacOS/ProsperProcessHelper"
  mkdir -p "$APP/Contents/Library/LaunchDaemons"
  cat > "$APP/Contents/Library/LaunchDaemons/$PROCESS_HELPER_LABEL.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$PROCESS_HELPER_LABEL</string>
	<key>BundleProgram</key>
	<string>Contents/MacOS/ProsperProcessHelper</string>
	<key>MachServices</key>
	<dict>
		<key>$PROCESS_HELPER_LABEL</key>
		<true/>
	</dict>
	<key>AssociatedBundleIdentifiers</key>
	<array>
		<string>eu.illegible.prosper</string>
	</array>
</dict>
</plist>
PLIST
  # #3305: the app talks only to a helper with this identifier (ProcessHelperSignature.swift); by itself codesign takes the file name.
  codesign "${SIGN_FLAGS[@]}" --identifier "$PROCESS_HELPER_LABEL" "$APP/Contents/MacOS/ProsperProcessHelper" >/tmp/prosper-cs-helper.log 2>&1 || {
    echo "error: codesign ProsperProcessHelper failed. codesign output:" >&2
    sed 's/^/  codesign(helper): /' /tmp/prosper-cs-helper.log >&2
    exit 1   # #3322: the app would refuse it, and a root program does not go out unsigned
  }
fi

# #1676: the ccpool port keeper (Contents/MacOS/CCPoolKeeper), a user-level process the app spawns while the ccpool
# proxy runs; it holds the port across an update relaunch and hands it only to a peer signed as Prosper with this
# same team, so it carries the app's identity.
KEEPER_BIN="$ROOT/app/.build/$PROFILE/CCPoolKeeper"
if [[ -x "$KEEPER_BIN" ]]; then
  cp "$KEEPER_BIN" "$APP/Contents/MacOS/CCPoolKeeper"
  codesign "${SIGN_FLAGS[@]}" "$APP/Contents/MacOS/CCPoolKeeper" >/dev/null 2>&1 || \
    echo "warn: codesign CCPoolKeeper failed." >&2
else
  echo "warn: $KEEPER_BIN not found — the ccpool port is not kept across a relaunch. Run scripts/build.sh $PROFILE first." >&2
fi

# #3061: the helper that owns the invisible display of app blocks (Contents/MacOS/ProsperAppStage). Prosper starts it over
# a pipe, and it serves only a parent signed as Prosper with this same team, so it carries the app's identity.
STAGE_BIN="$ROOT/app/.build/$PROFILE/ProsperAppStage"
if [[ -x "$STAGE_BIN" ]]; then
  cp "$STAGE_BIN" "$APP/Contents/MacOS/ProsperAppStage"
  codesign "${SIGN_FLAGS[@]}" "$APP/Contents/MacOS/ProsperAppStage" >/dev/null 2>&1 || \
    echo "warn: codesign ProsperAppStage failed." >&2
else
  echo "warn: $STAGE_BIN not found — app blocks cannot start. Run scripts/build.sh $PROFILE first." >&2
fi

# #3419: the memory tool of Process Lab (Contents/MacOS/ProsperMemoryTool), a child of Prosper on a pipe. A bundle carries it
# only with PROSPER_MEMORY_TOOL=1, and nothing sets that yet, the release workflow neither (nested_entitlements_test.py says
# what comes first). Its one right, com.apple.security.cs.debugger, stands in nested-entitlements.sh. What it can do:
#   Developer ID, release:  has its right: it may ask macOS for the memory of an unhardened program of the same person.
#   Developer ID, debug:    the check refuses its debug words, so there is no bundle, as before for ProsperAppStage.
#   self-signed and ad hoc: signed without any right, and without a team it trusts no parent: it ends before it opens
#                           anything. What protects here is that the last pass takes every right away.
# Asked for and not to be had ends the bundling. MemoryToolClient.swift asks for this identifier; an ad hoc signature
# would by itself take another one than the file name.
if [[ "${PROSPER_MEMORY_TOOL:-}" == 1 ]]; then
  MEMORY_TOOL_BIN="$ROOT/app/.build/$PROFILE/ProsperMemoryTool"
  [[ -x "$MEMORY_TOOL_BIN" ]] || { echo "error: $MEMORY_TOOL_BIN not found. Run scripts/build.sh $PROFILE first." >&2; exit 1; }
  cp "$MEMORY_TOOL_BIN" "$APP/Contents/MacOS/ProsperMemoryTool"
  if ! MEMORY_TOOL_LOG="$(codesign "${SIGN_FLAGS[@]}" --identifier ProsperMemoryTool "$APP/Contents/MacOS/ProsperMemoryTool" 2>&1)"; then
    echo "error: codesign ProsperMemoryTool failed. codesign output:" >&2
    sed 's/^/  codesign(memory tool): /' <<< "$MEMORY_TOOL_LOG" >&2
    exit 1
  fi
  # #3557: the practice program of Process Lab goes along with the tool, never without it: hardened, without any right. Prosper
  # never starts this file, and started from here it ends at once: it is the source of the copy that a person opens.
  PRACTICE_BIN="$ROOT/app/.build/$PROFILE/ProcessLabPracticeApp"
  [[ -x "$PRACTICE_BIN" ]] || { echo "error: $PRACTICE_BIN not found. Run scripts/build.sh $PROFILE first." >&2; exit 1; }
  cp "$PRACTICE_BIN" "$APP/Contents/MacOS/ProcessLabPractice"
  if ! PRACTICE_LOG="$(codesign "${SIGN_FLAGS[@]}" --identifier ProcessLabPractice "$APP/Contents/MacOS/ProcessLabPractice" 2>&1)"; then
    echo "error: codesign ProcessLabPractice failed. codesign output:" >&2
    sed 's/^/  codesign(practice program): /' <<< "$PRACTICE_LOG" >&2
    exit 1
  fi
fi

# #2625: the extension API v2 mode (b) broker (docs/extension-api-v2.md section 3). A launch agent Prosper registers
# with SMAppService.agent at launch; launchd starts it on the first lookup of its Mach names. It takes Prosper's checkIn
# only from a peer meeting `identifier "eu.illegible.prosper" and certificate leaf = H"<sha1>"`, where the sha1 is
# the signing certificate's, computed here at signing time and never checked in (it changes when the certificate is
# renewed). An ad-hoc build has no certificate, so it gets no pin and the broker refuses every checkIn.
BROKER_BIN="$ROOT/app/.build/$PROFILE/ProsperExtensionBroker"
BROKER_LABEL="eu.illegible.prosper.extensions"
if [[ -x "$BROKER_BIN" ]]; then
  cp "$BROKER_BIN" "$APP/Contents/MacOS/ProsperExtensionBroker"
  HOST_LEAF_SHA1=""
  if [[ "$IDENTITY" != "-" ]]; then
    # find-identity prints `N) <SHA-1 of the certificate> "<name>"`; take the line whose quoted name is the identity.
    HOST_LEAF_SHA1=$(security find-identity -v -p codesigning 2>/dev/null \
      | awk -v n="\"$IDENTITY\"" 'index($0, n) { print tolower($2); exit }' || true)
    [[ "$HOST_LEAF_SHA1" =~ ^[0-9a-f]{40}$ ]] || HOST_LEAF_SHA1=""
  fi
  if [[ -z "$HOST_LEAF_SHA1" ]]; then
    echo "warn: no host pin for the extensions broker ($IDENTITY): every checkIn is refused, so mode (b) extensions cannot reach this build." >&2
  fi
  mkdir -p "$APP/Contents/Library/LaunchAgents"
  {
    cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$BROKER_LABEL</string>
	<key>BundleProgram</key>
	<string>Contents/MacOS/ProsperExtensionBroker</string>
	<key>MachServices</key>
	<dict>
		<key>$BROKER_LABEL</key>
		<true/>
		<key>$BROKER_LABEL.host</key>
		<true/>
	</dict>
	<key>AssociatedBundleIdentifiers</key>
	<array>
		<string>eu.illegible.prosper</string>
	</array>
PLIST
    if [[ -n "$HOST_LEAF_SHA1" ]]; then
      cat <<PLIST
	<key>EnvironmentVariables</key>
	<dict>
		<key>PROSPER_HOST_LEAF_SHA1</key>
		<string>$HOST_LEAF_SHA1</string>
	</dict>
PLIST
    fi
    printf '</dict>\n</plist>\n'
  } > "$APP/Contents/Library/LaunchAgents/$BROKER_LABEL.plist"
  codesign "${SIGN_FLAGS[@]}" --identifier eu.illegible.prosper.extensions "$APP/Contents/MacOS/ProsperExtensionBroker" >/dev/null 2>&1 || \
    echo "warn: codesign ProsperExtensionBroker failed." >&2
else
  echo "warn: $BROKER_BIN not found — mode (b) extensions cannot reach Prosper. Run scripts/build.sh $PROFILE first." >&2
fi

# Sign the bundled dch binary. It lives in Resources (not a --deep standard
# code location), and DchSessionServer posix_spawns it — under hardened runtime
# an unsigned/foreign-signed spawn is killed, so it needs this Team's signature.
if [[ -f "$APP/Contents/Resources/dch" ]]; then
  codesign "${SIGN_FLAGS[@]}" "$APP/Contents/Resources/dch" >/dev/null 2>&1 || \
    echo "warn: codesign dch failed." >&2
fi

# #3363: the memory tool as it lies in the finished bundle, after the last signature; nothing to do when it is not there. A
# failure ends the bundling.
#   release: it meets the rule by which Prosper proves its child (StagePeer.child asks PortKeeper.systemSigned; word for word:
#            nested_entitlements_test.py compares them) and has the hardened runtime. Its rights: nested-entitlements.sh check.
#   plain:   (self-signed, ad hoc) its identifier. Whose it is cannot be checked without a team, and it has no hardened runtime.
#            It needs neither: without a team Prosper and the tool trust nobody, so no program is opened.
check_memory_tool() {
  local tool="$APP/Contents/MacOS/ProsperMemoryTool" team="$TEAM_ID" rule told
  [[ -e "$tool" || "${PROSPER_MEMORY_TOOL:-}" == 1 ]] || return 0
  if [[ "$1" == plain ]]; then
    codesign --verify -R='identifier "ProsperMemoryTool"' "$tool" || {
      echo "error: ProsperMemoryTool is not signed under the name ProsperMemoryTool." >&2; return 1; }
    echo "Memory tool: signed under its name. Without a team nobody can tell whose it is, so Process Lab opens no program in this build."
    return 0
  fi
  rule="anchor apple generic and certificate leaf[subject.OU] = \"$team\" and identifier \"ProsperMemoryTool\""
  codesign --verify -R="$rule" "$tool" || {
    echo "error: ProsperMemoryTool does not meet the rule by which Prosper proves it (PortKeeper.systemSigned)." >&2; return 1; }
  told="$(codesign -dv "$tool" 2>&1)" && grep -qE '^CodeDirectory .* flags=0x[0-9a-f]+\(([^)]*,)?runtime[,)]' <<< "$told" || {
    echo "error: ProsperMemoryTool lacks the hardened runtime." >&2; return 1; }
}

# #3557: the same look at the practice program: there exactly when PROSPER_MEMORY_TOOL=1 asked for it, under its own name, and in a
# release of our team and hardened. That it has no right: nested-entitlements.sh check.
check_practice_program() {
  local program="$APP/Contents/MacOS/ProcessLabPractice" team="$TEAM_ID" rule told
  if [[ "${PROSPER_MEMORY_TOOL:-}" != 1 ]]; then
    [[ ! -e "$program" ]] || { echo "error: ProcessLabPractice is in a bundle that was made without PROSPER_MEMORY_TOOL=1." >&2; return 1; }
    return 0
  fi
  [[ -e "$program" ]] || { echo "error: ProcessLabPractice is missing from a bundle made with PROSPER_MEMORY_TOOL=1." >&2; return 1; }
  if [[ "$1" == plain ]]; then
    codesign --verify -R='identifier "ProcessLabPractice"' "$program" || {
      echo "error: ProcessLabPractice is not signed under the name ProcessLabPractice." >&2; return 1; }
    return 0
  fi
  rule="anchor apple generic and certificate leaf[subject.OU] = \"$team\" and identifier \"ProcessLabPractice\""
  codesign --verify -R="$rule" "$program" || {
    echo "error: ProcessLabPractice is not signed by our team under the name ProcessLabPractice." >&2; return 1; }
  told="$(codesign -dv "$program" 2>&1)" && grep -qE '^CodeDirectory .* flags=[^ ]*[(,]runtime[,)]' <<< "$told" || {
    echo "error: ProcessLabPractice lacks the hardened runtime." >&2; return 1; }
}

# Sign the app last (seals the whole bundle). A stable identity persists the TCC
# grant; ad-hoc still works but resets permissions on each rebuild.
if [[ "$NOTARIZE" == 1 ]]; then
  # --- Developer ID / notarization path ---------------------------------------
  # Embed a provisioning profile if one is staged. It is REQUIRED to use the
  # restricted keychain-access-groups entitlement (AMFI kills the launch without
  # it). Register App ID eu.illegible.prosper with the Keychain Sharing capability in
  # the Developer portal, download the Developer ID provisioning profile, and
  # save it as scripts/embedded.provisionprofile (gitignored). Without it we
  # still notarize, just with a hardened-runtime-only entitlement set — the
  # iCloud-Keychain sync key (SyncKeyStore) then stays on the LOCAL device key.
  PROFILE_SRC="$ROOT/scripts/embedded.provisionprofile"
  if [[ -f "$PROFILE_SRC" ]]; then
    cp "$PROFILE_SRC" "$APP/Contents/embedded.provisionprofile"
  fi

  # The --deep seal applies its --entitlements to EVERY nested binary it signs, so
  # it must NEVER carry keychain-access-groups. That entitlement is restricted:
  # AMFI only honors it when an embedded provisioning profile authorizes it, and a
  # profile can live only in a bundle's Contents — never on a bare Mach-O helper.
  # Sparkle's Autoupdate is exactly such a bare helper; stamp keychain-access-groups
  # onto it and AMFI kills its exec with -413 "No matching profile found", which
  # silently breaks auto-update (the updater's XPC service never registers, so the
  # app shows "An error occurred while running the updater"). The --deep pass
  # therefore uses a profile-free, hardened-runtime-only entitlement set;
  # keychain-access-groups is added afterward to the top-level app executable alone.
  # allow-jit: MLX JIT-compiles Metal kernels at runtime.
  # automation.apple-events: osascript host API / Hammerspoon-compat URL routing
  #   drives other apps via NSAppleScript ("tell application Safari ..."); without
  #   it that is denied (errAEEventNotPermitted). Unrestricted, safe on the deep set.
  # personal-information.calendars: EventKit for the Calendar extension. Under the
  #   hardened runtime requestFullAccessToEvents silently fails without it — no TCC
  #   prompt, and Prosper never appears in System Settings > Privacy > Calendars.
  #   Must ALSO be in scripts/Prosper.entitlements (profile reseal replaces the
  #   main executable's entitlements when embedded.provisionprofile is present).
  # device.audio-input: process taps for the Volume Mixer (System Audio Recording).
  #   Hardened runtime refuses AudioHardwareCreateProcessTap without it, so every
  #   per-app volume/route silently no-ops. Same reseal caveat as calendars.
  # NOTE: keep this plist comment-free. AMFI's entitlement parser
  # (AMFIUnserializeXML) is stricter than plutil and rejects an XML comment that
  # contains a double hyphen (e.g. a literal "--deep"), failing the whole sign with
  # "Failed to parse entitlements: syntax error". Put notes in bash, not the heredoc.
  BASE_ENT="$(mktemp -t prosper-base-ent).plist"
  cat > "$BASE_ENT" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.cs.allow-jit</key>
	<true/>
	<key>com.apple.security.automation.apple-events</key>
	<true/>
	<key>com.apple.security.personal-information.calendars</key>
	<true/>
	<key>com.apple.security.device.audio-input</key>
	<true/>
</dict>
</plist>
PLIST
  # Seal the whole app with --deep + the profile-free entitlements. --deep is
  # REQUIRED here, not optional: it propagates SIGN_FLAGS (incl. --options runtime
  # --timestamp) to every nested item — Sparkle.framework, Helpers/bun, and the
  # plain Helpers/plugin-host.js script (Helpers is a codesign "nested code" dir, so
  # an unsigned file there fails the seal: "code object is not signed at all").
  # Apple discourages --deep for notarization, BUT an earlier attempt to replace
  # it with inside-out signing broke CI's generate_appcast with
  # errSecCSResourcesNotFound -67056 on the release-config (xcodebuild) product —
  # a failure that local `codesign --verify` does NOT catch (v2.88.1). --deep is
  # the known-good path for this bundle; do not "fix" it to inside-out without
  # reproducing against a real release-config build + the Sparkle generate_appcast
  # validator. See memory: prosper-release-flow.
  # --preserve-metadata=identifier: the seal keeps each nested binary's own identifier. Without it the deep pass
  # re-derives it from the file name, and the extensions broker must keep eu.illegible.prosper.extensions, which
  # clients pin (#2654).
  if ! codesign "${SIGN_FLAGS[@]}" --deep --preserve-metadata=identifier --entitlements "$BASE_ENT" "$APP" >/tmp/prosper-cs.log 2>&1; then
    echo "warn: codesign failed — bundle is not validly signed. codesign output:" >&2
    sed 's/^/  codesign(deep): /' /tmp/prosper-cs.log >&2
  fi
  # #3047: the pass above gave the nested programs the app's four entitlements, the root helper too. Sign each one
  # again with only its own (the table in nested-entitlements.sh), inside out, then seal the app again WITHOUT --deep:
  # the seal covers the nested signatures, so it comes after them, with or without a profile.
  if ! bash "$ROOT/scripts/nested-entitlements.sh" sign "$APP" "${SIGN_FLAGS[@]}" >/tmp/prosper-cs-nested.log 2>&1 ||
     ! codesign "${SIGN_FLAGS[@]}" --entitlements "$BASE_ENT" "$APP" >>/tmp/prosper-cs-nested.log 2>&1; then
    echo "error: signing the nested programs again failed. codesign output:" >&2
    sed 's/^/  codesign(nested): /' /tmp/prosper-cs-nested.log >&2
    exit 1
  fi
  rm -f "$BASE_ENT"

  if [[ -f "$PROFILE_SRC" ]]; then
    # Authorize keychain-access-groups on the MAIN executable only: re-sign the
    # top-level bundle WITHOUT --deep, so nested helpers keep the profile-free
    # signature from the pass above (Autoupdate stays launchable). This reseal
    # recomputes CodeResources over the already-signed nested code — it does not
    # re-sign it — and seals Contents/embedded.provisionprofile that authorizes
    # the entitlement. Full entitlements incl. keychain-access-groups; stamp the
    # real Team ID.
    APP_ENT="$(mktemp -t prosper-app-ent).plist"
    sed "s/__TEAM_ID__/$TEAM_ID/g" "$ROOT/scripts/Prosper.entitlements" > "$APP_ENT"
    if ! codesign "${SIGN_FLAGS[@]}" --entitlements "$APP_ENT" "$APP" >/tmp/prosper-cs-kc.log 2>&1; then
      echo "error: codesign with the keychain entitlement failed. codesign output:" >&2
      sed 's/^/  codesign(keychain): /' /tmp/prosper-cs-kc.log >&2
      exit 1   # #3051: such a build would go out without iCloud-Keychain sync
    fi
    rm -f "$APP_ENT"
    echo "Entitlements: hardened runtime + keychain-access-groups ($TEAM_ID.eu.illegible.prosper) on the app executable — iCloud-Keychain sync enabled; nested helpers profile-free."
  else
    echo "Entitlements: hardened runtime only (no scripts/embedded.provisionprofile — iCloud-Keychain sync stays on the device key)."
  fi
  # Fails the bundle when a nested program carries other entitlements than its row or has no row, or the app itself others
  # than its own.
  bash "$ROOT/scripts/nested-entitlements.sh" check "$APP"
  # #3322: after the last signature: the root helper meets the rule by which the app decides whether to talk to it.
  if [[ "${PROSPER_PROCESS_HELPER:-}" == 1 ]] &&
     ! codesign --verify -R="$PROCESS_HELPER_RULE" "$APP/Contents/MacOS/ProsperProcessHelper"; then
    echo "error: ProsperProcessHelper does not meet the rule the app asks of it (ProcessHelperSignature.swift)." >&2
    exit 1
  fi
  check_memory_tool release || exit 1
  check_practice_program release || exit 1
  echo "Signed for notarization. Next: scripts/notarize.sh   (submits + staples)."
else
  # --- Self-signed / ad-hoc path (unchanged) ----------------------------------
  # No entitlements: the device secret lives in ~/.config/prosper/device.key (see
  # DatabaseKey.swift) — the keychain-access-groups / data-protection-keychain
  # route is unusable for a self-signed app (restricted entitlement: AMFI kills
  # the launch without a provisioning profile), and the legacy keychain re-prompts
  # after every update (per-build cdhash partition list).
  codesign --force --deep --preserve-metadata=identifier --sign "$IDENTITY" "$APP" >/dev/null 2>&1 || \
    echo "warn: codesign failed; permissions may not persist across rebuilds." >&2
  # No entitlements here, but a nested program without a row in the table fails now, not in the release.
  bash "$ROOT/scripts/nested-entitlements.sh" check-plain "$APP"
  check_memory_tool plain || exit 1
  check_practice_program plain || exit 1
fi

echo "Bundled: $APP"
echo "Run:     open \"$APP\"   (or: \"$APP/Contents/MacOS/ProsperApp\" for console logs)"
