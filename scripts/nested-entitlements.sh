#!/usr/bin/env bash
# The entitlements of every program nested in Prosper.app (#3047): one table, the pass that signs by it and the check
# that fails the bundle when a program differs from it. bundle.sh runs both; the check also runs alone on any folder.
#
#   nested-entitlements.sh sign  <app> <codesign flags...>   sign each nested program again with its own row
#   nested-entitlements.sh check <app>                       compare every nested Mach-O with its row and the app's own
#                                                            program with its rights, verify the seal, refuse a
#                                                            ProsperAppStage or ProsperMemoryTool with its debug words
#                                                            or a ProcessLabPractice with a word of the sample hosts
#                                                            (a release)
#   nested-entitlements.sh check-plain <app>                 the same for a build signed without any entitlements
#
# Self-test: python3 -I -B scripts/ci/nested_entitlements_test.py
set -euo pipefail

JIT=com.apple.security.cs.allow-jit
DEBUGGER=com.apple.security.cs.debugger

# <Mach-O inside the app>|<what codesign signs: the file or its bundle>|<entitlements, space separated, sorted by key>
# The order is the signing order: a program stands before the bundle that holds it.
# "Answers": the process macOS holds responsible for its privacy questions (TCC). Nothing here disclaims it, so a child
# Prosper starts is answered for by Prosper, and a program launchd starts answers for itself.
# Give a program a right only with the reason in its row.
table() {
  cat <<TABLE
# Root daemon: pmset, IOKit power and SMC, XPC. No JIT, no Apple Events, no EventKit, no audio. Answers: itself (launchd).
Contents/MacOS/ProsperHelper|Contents/MacOS/ProsperHelper|
# Root daemon (#3200): reads of the kernel for Process Inspector, a signature check, XPC. None, above all not the debugger
# one: it must not be able to open a program. Only in a bundle made with PROSPER_PROCESS_HELPER=1. Answers: itself (launchd).
Contents/MacOS/ProsperProcessHelper|Contents/MacOS/ProsperProcessHelper|
# Holds a socket and checks a signature (Darwin, Security); runs nothing. Answers: Prosper.
Contents/MacOS/CCPoolKeeper|Contents/MacOS/CCPoolKeeper|
# Owns the invisible display of app blocks and checks a signature (CoreGraphics, Security); runs nothing. Answers: Prosper.
Contents/MacOS/ProsperAppStage|Contents/MacOS/ProsperAppStage|
# The memory tool of Process Lab (#3053): the debugger right alone, and no other program here may have it: with it macOS lets
# the tool ask for the memory of an unhardened program of the same person. No get-task-allow (others could open the tool), no
# disable-library-validation, no unsigned memory, no DYLD variables, no JIT (nobody else's code runs in it). Only in a bundle
# made with PROSPER_MEMORY_TOOL=1. Answers: Prosper (its child, not disclaimed).
Contents/MacOS/ProsperMemoryTool|Contents/MacOS/ProsperMemoryTool|$DEBUGGER
# The practice program of Process Lab (#3557): made-up numbers in a window. None, above all no get-task-allow: it is signed by our
# team, so others could open it and act under that name. Prosper never starts it: it is only the source of a copy that is signed
# anew on the Mac. Only in a bundle made with PROSPER_MEMORY_TOOL=1. Answers: nobody (it does not run).
Contents/MacOS/ProcessLabPractice|Contents/MacOS/ProcessLabPractice|
# XPC broker, Foundation only; runs nothing. Answers: itself (launchd agent).
Contents/MacOS/ProsperExtensionBroker|Contents/MacOS/ProsperExtensionBroker|
# C, libSystem and libutil only. It never had any: --deep does not sign what lies in Resources, bundle.sh signs dch on
# its own, without entitlements. Answers: Prosper while it runs; after that not measured.
Contents/Resources/dch|Contents/Resources/dch|
# JavaScriptCore needs JIT. Upstream's own build has no Apple Events, microphone or calendars either. Answers: Prosper.
Contents/Helpers/bun|Contents/Helpers/bun|$JIT
# Upstream signs it with JIT and none of the other three. Answers: Prosper.
Contents/Helpers/codex|Contents/Helpers/codex|$JIT
# Sparkle ships none of the four. Upstream's Autoupdate carries com.apple.application-identifier in its ad hoc signature;
# our build never kept it, and it stays out: like keychain-access-groups it needs a profile a bare program cannot hold.
# Answers: itself (launchd starts the XPC services and the installer).
Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate|Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate|
Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app/Contents/MacOS/Updater|Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app|
Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc/Contents/MacOS/Downloader|Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc|
Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc/Contents/MacOS/Installer|Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc|
# Libraries: macOS reads entitlements from a program, never from a library it loads.
Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle|Contents/Frameworks/Sparkle.framework|
Contents/Frameworks/llama.framework/Versions/A/llama|Contents/Frameworks/llama.framework|
TABLE
}
rows() { table | grep -v '^#'; }

# The app's own program is not nested: bundle.sh signs it with the app. #3051: its rights are checked too, so that a new one
# is a decision made here. MLX needs JIT; Apple Events, calendars and audio input: the reasons stand in bundle.sh. The
# keychain group needs the embedded profile: macOS does not start a program that has the group without it.
MAIN=Contents/MacOS/ProsperApp
MAIN_RIGHTS="com.apple.security.automation.apple-events $JIT com.apple.security.device.audio-input com.apple.security.personal-information.calendars"
PROFILE=Contents/embedded.provisionprofile

check_main() {
  local app="$1" plain="$2" got want=""
  if [[ "$plain" == 0 ]]; then
    want="$MAIN_RIGHTS"
    [[ ! -f "$app/$PROFILE" ]] || want="$want keychain-access-groups=<array>"
  fi
  if ! got="$(entitlements_of "$app/$MAIN")"; then
    echo "error: $MAIN is not signed, or its entitlements cannot be read." >&2; return 1
  fi
  [[ "$got" == "$want" ]] || { echo "error: $MAIN carries entitlements [$got], this script says [$want]." >&2; return 1; }
}

sign_nested() {
  local app="$1" file target ents key plist
  shift
  plist="$(mktemp -t prosper-nested-ent)"
  while IFS='|' read -r file target ents; do
    [[ -f "$app/$file" ]] || continue
    if [[ -z "$ents" ]]; then
      codesign "$@" --preserve-metadata=identifier "$app/$target"
    else
      {
        printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0">\n<dict>\n'
        for key in $ents; do printf '\t<key>%s</key>\n\t<true/>\n' "$key"; done
        printf '</dict>\n</plist>\n'
      } > "$plist"
      codesign "$@" --preserve-metadata=identifier --entitlements "$plist" "$app/$target"
    fi
  done < <(rows)
  rm -f "$plist"
}

# Every Mach-O file below the folder, by its first four bytes, relative to it. Links are not followed.
machos() {
  /usr/bin/perl -MFile::Find -e '
    my $root = shift;
    find({ no_chdir => 1, wanted => sub {
      return if -l $_ || !-f _;
      open(my $f, "<:raw", $_) or die "cannot read $_: $!\n";
      my $n = read($f, my $b, 4);
      print substr($_, length($root) + 1), "\n"
        if $n && $n == 4 && unpack("H*", $b) =~ /^(cafebabe|cafebabf|cffaedfe|cefaedfe|feedfacf|feedface)$/;
    } }, $root);' "$1" | LC_ALL=C sort
}

# The entitlements a file is signed with: sorted keys on one line; a value other than true is shown, so it never matches.
entitlements_of() {
  local xml
  xml="$(codesign -d --entitlements - --xml "$1" 2>/dev/null)" || return 1
  [[ -n "$xml" ]] || return 0
  xml="$(plutil -convert xml1 -o - - <<< "$xml")" || return 1
  /usr/bin/perl -0777 -ne '
    my @k;
    while (m{<key>(.*?)</key>\s*(<[^>]*>)}gs) { push @k, $2 eq "<true/>" ? $1 : "$1=$2" }
    print join(" ", sort @k);' <<< "$xml"
}

# The words only a debug build of a program knows, each program with its own. The check of a release rests on the long one of
# each: never shorten or drop it. The compiler can put a word of up to 15 bytes into the code, not into the file as text.
# #3068, ProsperAppStage (StageProgram.swift): with them any program could have it make a display. Long: --make-a-real-display.
STAGE_WORDS=(--any-parent --make-a-real-display)
# #3419, ProsperMemoryTool (LabProgram.swift): with them it takes a made-up yes for the person's, from any parent. Long:
# --made-up-memory-asker.
MEMORY_TOOL_WORDS=(--any-parent --made-up-memory-asker)

# #3557, ProcessLabPractice: it takes no word at all. These are of the two sample hosts of the tests, which do what a pipe tells them:
# the words MemoryPractice is started with, the one the sample tool beside it hands on (nested_entitlements_test.py reads both sources),
# and what each says to an order it cannot follow. The orders themselves ("set", "own", "list") are parts of names in any program.
# The debug words of the two above are looked for in it as well.
PRACTICE_WORDS=(--hand-port --ask-port --room --limit --break --any-memory-tool-signature "error no such command" "no clean-up process yet")

# no_debug_words <file> <word>...: a file that cannot be read counts as one that has them.
no_debug_words() {
  local word rc
  for word in "${@:2}"; do
    rc=0
    LC_ALL=C /usr/bin/grep -aqF -e "$word" "$1" || rc=$?
    [[ "$rc" != 0 ]] || { echo "error: $1 contains $word: a debug build of it must not ship." >&2; return 1; }
    [[ "$rc" == 1 ]] || { echo "error: cannot search $1 for $word." >&2; return 1; }
  done
}

check_nested() {
  local app="$1" plain="$2" list file row want got bad=0 seen=0
  list="$(machos "$app")" || { echo "error: cannot list the programs in $app" >&2; return 1; }
  while IFS= read -r file; do
    [[ -n "$file" && "$file" != "$MAIN" ]] || continue
    seen=$((seen + 1))
    row="$(rows | awk -F'|' -v f="$file" '$1 == f')"
    if [[ -z "$row" ]]; then
      echo "error: $file is not in the table of scripts/nested-entitlements.sh: add it with the entitlements it needs and why." >&2
      bad=1; continue
    fi
    case "$plain${file##*/}" in
      0ProsperAppStage) no_debug_words "$app/$file" "${STAGE_WORDS[@]}" || bad=1 ;;
      0ProsperMemoryTool) no_debug_words "$app/$file" "${MEMORY_TOOL_WORDS[@]}" || bad=1 ;;
      0ProcessLabPractice)
        no_debug_words "$app/$file" "${PRACTICE_WORDS[@]}" "${STAGE_WORDS[@]}" "${MEMORY_TOOL_WORDS[@]}" || {
          echo "error: $file holds a word of a sample host of the tests or of a debug build." >&2; bad=1; } ;;
    esac
    want="${row##*|}"
    [[ "$plain" == 0 ]] || want=""
    if ! got="$(entitlements_of "$app/$file")"; then
      echo "error: $file is not signed, or its entitlements cannot be read." >&2
      bad=1; continue
    fi
    if [[ "$got" != "$want" ]]; then
      echo "error: $file carries entitlements [$got], the table says [$want]." >&2
      bad=1
    fi
  done <<< "$list"
  check_main "$app" "$plain" || bad=1
  if [[ "$seen" == 0 ]]; then
    echo "error: no nested program found in $app" >&2
    bad=1
  fi
  if ! codesign --verify --deep --strict "$app"; then
    echo "error: the signature of $app does not verify." >&2
    bad=1
  fi
  [[ "$bad" == 0 ]] || return 1
  if [[ "$plain" == 0 ]]; then
    echo "Entitlements: $seen nested programs and the app carry what the table says."
  else
    echo "Entitlements: $seen nested programs, all in the table, carry none."
  fi
}

usage() { echo "usage: nested-entitlements.sh sign <app> <codesign flags...> | check <app> | check-plain <app>" >&2; exit 2; }
[[ $# -ge 2 && -d "$2" ]] || usage
APP="${2%/}"
case "$1" in
  sign) shift 2; [[ $# -gt 0 ]] || usage; sign_nested "$APP" "$@" ;;
  check) check_nested "$APP" 0 ;;
  check-plain) check_nested "$APP" 1 ;;
  *) usage ;;
esac
