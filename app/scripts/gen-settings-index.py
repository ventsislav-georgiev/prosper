#!/usr/bin/env python3
"""Generate Sources/ProsperApp/SettingsIndex.generated.swift from the settings source.

The settings search index has one entry per pane (section: "") plus one per titled
`NeonSection` inside that pane. Literal `NeonRow("...")`, `Toggle("...")` and
`PermissionStatusRow(title: "...")` titles ride along as that entry's keywords, so a row is findable and lands on its section. Nobody hand-maintains it: this script scrapes it out
of the panes themselves, and `SettingsSearchTests.testGeneratedIndexIsCurrent` runs
`--check` so a stale table fails the build rather than silently under-indexing.

A second table, `extensionNativeSettings`, holds the same rows for the native header and
footer views that `SettingsWindow.swift` puts on the page of a built-in extension (#3335),
keyed by extension id. `extensionSettingsIndex(registry:)` joins them to the manifest's
rows at runtime.

What it reads:
  * `SettingsWindow.swift` `content` switch  -> pane id -> pane view struct
  * `SettingsWindow.swift` `switch extID` -> extension id -> every view struct named in
    that case's header and footer, in source order, each read as a root of its own
  * `SettingsWindow.swift` `SettingsTab(id:title:)` literals -> pane id -> pane title
  * every `struct X: View` in Sources/ProsperApp -> its literal `NeonSection("...")`
    titles, in source order, plus references to other view structs (a pane that
    factors a section out into a helper view still gets that section indexed).

What it skips, by design:
  * untitled `NeonSection`s (nothing to search for, nothing to label a result with)
  * non-literal titles (interpolated ones too), e.g. `NeonSection(sec.title, ...)` in the extension pane —
    those are manifest-driven and come from `extensionSettingsIndex(registry:)` at
    runtime instead. Rows under a non-literal title are dropped too (no anchor to
    land on); System Stats indexes its per-module sections in
    `SystemStatsPane.moduleSearchIndex`.
Both counts are printed so they stay visible. So is every view of `switch extID` that has
no struct to read (a static function such as `AgentsMapPane.footer(...)`) or no row.

Usage:
  gen-settings-index.py            # rewrite the generated file
  gen-settings-index.py --check    # exit 1 (with a diff) when it is stale
"""

import difflib
import os
import re
import sys

APP = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCES = os.path.join(APP, "Sources", "ProsperApp")
WINDOW = os.path.join(SOURCES, "SettingsWindow.swift")
OUT = os.path.join(SOURCES, "SettingsIndex.generated.swift")

DECL_RE = re.compile(
    r"^(?:@\w+(?:\([^)]*\))?\s+)*"
    r"(?:public |private |internal |fileprivate |final |@MainActor )*"
    r"(?:struct|class|enum|extension|protocol|actor|func|let|var)\b"
)
STRUCT_RE = re.compile(r"\bstruct (\w+)\s*(?:<[^>]*>)?\s*:\s*[^{]*\bView\b")
CASE_RE = re.compile(r'\bcase "([\w:-]+)":')
TAB_RE = re.compile(r'SettingsTab\(\s*id: "([^"]+)",\s*title: "([^"]+)"')
EXT_CASE_RE = re.compile(r'\bcase ("[^:\n]*"):')
# `FooView(` or `FooView.footer(` in a case of `switch extID`; the wrappers are no content.
HOSTED_RE = re.compile(r"\b([A-Z]\w*(?:\.\w+)?)\(")
WRAPPERS = {"AnyView", "Group", "VStack"}
SECTION_RE = re.compile(r"\b(NeonSection|NeonRow|Toggle|PermissionStatusRow)\(")
TITLE_ARG_RE = re.compile(r'^\s*title: "((?:[^"\\]|\\.)*)"')
LITERAL_RE = re.compile(r'^"((?:[^"\\]|\\.)*)"')


def swift_files():
    for base, _, names in os.walk(SOURCES):
        for name in sorted(names):
            if name.endswith(".swift") and name != os.path.basename(OUT):
                yield os.path.join(base, name)


def scan_structs():
    """struct name -> {'file', 'scroll', 'events'}.

    A view struct runs from its declaration to the next top-level declaration —
    brace counting would be fooled by braces inside string literals. `events` is the
    ordered mix of ('sec', title) and ('ref', struct name) found inside it.
    """
    structs = {}
    skipped = {"untitled": 0, "non_literal": 0}
    for path in swift_files():
        text = open(path, encoding="utf-8").read()
        if "NeonSection(" not in text:
            continue
        current = None
        pending_title = False  # `PermissionStatusRow(` with `title:` on the next line
        for line in text.split("\n"):
            if DECL_RE.match(line):
                match = STRUCT_RE.search(line)
                current = match.group(1) if match else None
                if current:
                    structs.setdefault(
                        current, {"file": path, "scroll": False, "events": []})
            if current is None:
                continue
            entry = structs[current]
            if "NeonScroll" in line:
                entry["scroll"] = True
            if pending_title:
                pending_title = False
                literal = TITLE_ARG_RE.match(line)
                if literal:
                    entry["events"].append(("row", literal.group(1)))
            for hit in SECTION_RE.finditer(line):
                rest = line[hit.end():]
                literal = LITERAL_RE.match(rest) or TITLE_ARG_RE.match(rest)
                if hit.group(1) == "PermissionStatusRow" and not rest.strip():
                    pending_title = True
                elif hit.group(1) != "NeonSection":
                    if literal and literal.group(1) and "\\(" not in literal.group(1):
                        entry["events"].append(("row", re.sub(
                            r"\\u\{([0-9a-fA-F]+)\}",
                            lambda u: chr(int(u.group(1), 16)), literal.group(1))))
                elif literal and "\\(" not in literal.group(1):
                    entry["events"].append(("sec", literal.group(1)))
                elif rest.startswith("nil") or re.match(r"\w+:", rest):
                    skipped["untitled"] += 1
                    entry["events"].append(("sec", ""))
                else:
                    # Computed or interpolated title: no anchor to land on, so its rows are dropped
                    # rather than pinned to the pane top (System Stats indexes its
                    # module sections itself — `SystemStatsPane.moduleSearchIndex`).
                    skipped["non_literal"] += 1
                    entry["events"].append(("sec", None))
            for name in re.findall(r"\b([A-Z]\w+)\(", line):
                if name != current:
                    entry["events"].append(("ref", name))
    return structs, skipped


def read_window():
    text = open(WINDOW, encoding="utf-8").read()
    body = text.split("private var content: some View", 1)[1].split("\n    }", 1)[0]
    panes = {}
    parts = CASE_RE.split(body)
    for pane_id, tail in zip(parts[1::2], parts[2::2]):
        view = re.search(r"\b([A-Z]\w+)\(", tail)
        if view:
            panes.setdefault(pane_id, view.group(1))
    titles = {}
    order = []
    for pane_id, title in TAB_RE.findall(text):
        if pane_id not in titles:
            titles[pane_id] = title
            order.append(pane_id)
    return panes, titles, order


def read_extension_pages():
    """extension id -> the views its case of `switch extID` names, in source order."""
    text = open(WINDOW, encoding="utf-8").read()
    body = text.split("switch extID {", 1)[1].split("\n        default:", 1)[0]
    body = re.sub(r"//.*", "", body)
    parts = EXT_CASE_RE.split(body)
    return {ext_id: [v for v in HOSTED_RE.findall(tail) if v not in WRAPPERS]
            for ids, tail in zip(parts[1::2], parts[2::2])
            for ext_id in re.findall(r'"([^"]+)"', ids)}


def sections_for(struct, structs, panes, seen):
    """A pane's ("sec", title) / ("row", title) events, inlining the helper views it renders.

    A reference is followed only when it names a view struct in the same file that
    is not itself a pane — that is what a factored-out section looks like (e.g.
    `AIModelSection` inside `CompletionsPane`). Anything else is a SwiftUI type or
    a sibling pane, and following it would splice in a foreign pane's sections.
    """
    if struct in seen or struct not in structs:
        return []
    seen.add(struct)
    out = []
    events = structs[struct]["events"]
    # Rows count only in a view that has sections of its own: a section-less helper
    # is usually a sheet editor (e.g. `MCPServerEditor`), whose form rows would
    # otherwise be pinned to whatever section happened to precede the reference.
    own_rows = any(kind == "sec" for kind, _ in events)
    for kind, value in events:
        if kind == "sec" or (kind == "row" and own_rows):
            out.append((kind, value))
        elif (value in structs and value not in panes
              and not structs[value]["scroll"]
              and structs[value]["file"] == structs[struct]["file"]):
            out.extend(sections_for(value, structs, panes, seen))
    return out


def add_rows(sections, events):
    """Sort events into section title -> row keywords.

    "" collects the rows sitting outside any titled section (an untitled NeonSection);
    rows under a non-literal title are dropped.
    """
    current = ""
    for kind, value in events:
        if kind == "sec":
            current = value
            if current is not None:
                sections.setdefault(current, [])
        elif current is not None and value not in sections[current]:
            sections[current].append(value)


def build_extension_pages(structs, pane_structs):
    """extension id -> its section title -> row keywords, and the views left out."""
    pages = {}
    left_out = []
    for ext_id, views in read_extension_pages().items():
        sections = {"": []}
        for view in views:
            events = sections_for(view, structs, pane_structs, set())
            own = {"": []}
            add_rows(own, events)
            if own == {"": []}:
                left_out.append("%s (%s)" % (view, ext_id))
            add_rows(sections, events)
        if not sections[""]:
            del sections[""]
        if sections:
            pages[ext_id] = sections
    return pages, left_out


def keyword_list(keywords):
    return "[%s]" % ", ".join('"%s"' % esc(k) for k in keywords)


def build():
    structs, skipped = scan_structs()
    panes, titles, order = read_window()
    pane_structs = set(panes.values())
    rows = []
    missing = []
    for pane_id in order + [p for p in panes if p not in order]:
        struct = panes.get(pane_id)
        if struct is None:
            missing.append(pane_id)
            continue
        title = titles.get(pane_id, struct)
        sections = {"": []}  # "" is the pane row
        add_rows(sections, sections_for(struct, structs, pane_structs, set()))
        for section, keywords in sections.items():
            rows.append((pane_id, title, section, keywords))
    lines = [
        "// Generated by app/scripts/gen-settings-index.py — do not edit by hand.",
        "// Two tables: the native panes, and the native views on the pages of built-in extensions.",
        "// Re-run the script after adding a settings pane, such a view or a titled NeonSection;",
        "// SettingsSearchTests.testGeneratedIndexIsCurrent fails while this is stale.",
        "",
        "/// Every native settings pane, plus one row per titled section inside it.",
        "/// Extension panes are indexed separately at runtime — see"
        " `extensionSettingsIndex(registry:)`.",
        "let nativeSettingsIndex: [SettingsIndexEntry] = [",
    ]
    for pane_id, title, section, keywords in rows:
        extra = ""
        if keywords:
            extra = ",\n                       keywords: %s" % keyword_list(keywords)
        lines.append(
            '    SettingsIndexEntry(paneID: "%s", paneTitle: "%s", section: "%s"%s),'
            % (esc(pane_id), esc(title), esc(section), extra)
        )
    pages, left_out = build_extension_pages(structs, pane_structs)
    lines += [
        "]",
        "",
        "/// The native header and footer views on the pages of built-in extensions (`switch extID` in",
        "/// SettingsWindow.swift), by extension id: one row per titled section, and \"\" for the rows outside one.",
        "/// `extensionSettingsIndex(registry:)` joins them to the manifest's rows.",
        "let extensionNativeSettings: [String: [ExtensionNativeRow]] = [",
    ]
    for ext_id, sections in pages.items():
        lines.append('    "%s": [' % esc(ext_id))
        for section, keywords in sections.items():
            extra = ",\n                           keywords: %s" % keyword_list(keywords) if keywords else ""
            lines.append('        ExtensionNativeRow(section: "%s"%s),' % (esc(section), extra))
        lines.append("    ],")
    lines += ["]", ""]
    count = len(rows) + sum(map(len, pages.values()))
    return "\n".join(lines), skipped, missing, left_out, count


def esc(value):
    return value.replace("\\", "\\\\").replace('"', '\\"')


def main():
    text, skipped, missing, left_out, count = build()
    check = "--check" in sys.argv
    old = open(OUT, encoding="utf-8").read() if os.path.exists(OUT) else ""
    if check:
        if old == text:
            print("SettingsIndex.generated.swift is current (%d entries)." % count)
            return 0
        sys.stdout.writelines(
            difflib.unified_diff(
                old.splitlines(True), text.splitlines(True),
                fromfile="SettingsIndex.generated.swift (on disk)",
                tofile="SettingsIndex.generated.swift (regenerated)",
            )
        )
        print("\nStale. Run app/scripts/gen-settings-index.py.")
        return 1
    with open(OUT, "w", encoding="utf-8") as handle:
        handle.write(text)
    print("Wrote %s: %d entries." % (os.path.relpath(OUT, APP), count))
    print("Skipped NeonSections: %d untitled, %d non-literal title."
          % (skipped["untitled"], skipped["non_literal"]))
    if missing:
        print("Panes with no view struct in the content switch: %s" % ", ".join(missing))
    if left_out:
        print("Views on extension pages with nothing to index: %s" % ", ".join(left_out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
