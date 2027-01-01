#!/usr/bin/env python3
"""layout.py <app-dir> <state.json>: #3548. Before a build in a scratch folder that holds another tree's objects; restore_mtimes.py asks it too.

Swift rebuilds the files of another module that name a changed type, and not those that only use a type which has it inside:
on 1 January 2027 ScanFormula got one more member, MemorySearch has it inside by way of ScanRule, and a file that asks for
MemorySearch kept its old object and read the wrong bytes (signal 11). So: when the stored members of a module differ from
those of the last build here, every file of every module above it is touched. Too much at times, never too little.
"""
import json, os, re, sys

IMPORT = re.compile(r"^\s*(?:@\w+(?:\([^)]*\))?\s+|(?:public|package|internal|private|fileprivate)\s+)*import\s+(?:(?:struct|class|enum|func|protocol|typealias)\s+)?(\w+)", re.M)
WORDS = r"(?:@[\w.]+(?:\([^)]*\))?\s+|(?:public|package|internal|private|fileprivate|open|final|lazy|weak|unowned|nonisolated|indirect|dynamic|override|mutating)(?:\(\w+\))?\s+)*"
TYPE = re.compile(WORDS + r"(?:struct|class|enum|actor|extension|protocol)\s+(?!func\b|var\b|let\b)\w")
MEMBER = re.compile(WORDS + r"(?:let|var|case|typealias)\b")


def members(text):
    """Lines that say what a value of each type holds, by indentation."""
    found, above, goes_on = [], [], False
    for line in text.split("\n"):
        bare = line.strip()
        if not bare or bare[0] == "#" or bare.startswith("//"):
            continue
        indent = len(line) - len(line.lstrip())
        while above and above[-1][0] >= indent:
            above.pop()
        is_type = bool(TYPE.match(bare))
        if is_type or goes_on or ((not above or above[-1][1]) and MEMBER.match(bare)):
            code = bare.split(" //")[0]
            found.append(code if is_type or "=" in code.split("{")[0] else code.split("{")[0].rstrip())
            goes_on = not is_type and code.rstrip().endswith(",")
        if bare.count("{") > bare.count("}"):
            above.append((indent, is_type))
    return found


def look(app):
    """module -> its files, its members, the modules it imports"""
    files, holds, needs = {}, {}, {}
    for top in ("Sources", "Tests", "Core/Sources", "ExtensionKit/Sources"):
        for folder, _, names in os.walk(os.path.join(app, top)):
            part = os.path.relpath(folder, os.path.join(app, top)).split(os.sep)[0]
            for name in sorted(names):
                if not name.endswith((".swift", ".c", ".h", ".m")) or part == ".":
                    continue
                path = os.path.join(folder, name)
                with open(path, errors="replace") as f:
                    text = f.read()
                files.setdefault(part, []).append(path)
                if name.endswith(".swift"):
                    holds.setdefault(part, {})[os.path.relpath(path, app)] = members(text)
                    needs.setdefault(part, set()).update(IMPORT.findall(text))
                elif name.endswith(".h"):
                    holds.setdefault(part, {})[os.path.relpath(path, app)] = text
    import hashlib
    sums = {m: hashlib.sha1(json.dumps(holds.get(m, {}), sort_keys=True).encode()).hexdigest() for m in files}
    return files, sums, needs


def above(app, old):
    """Files to be touched, the modules that changed, and the new sums. `old` None: nothing is known, so all."""
    files, sums, needs = look(app)
    if old is None:
        return sorted(p for l in files.values() for p in l), sorted(sums), sums
    changed = {m for m in sums if old.get(m) != sums[m]}
    reached, more = set(), set(changed)
    while more:
        more = {m for m in files if m not in reached and needs.get(m, set()) & (more | reached | changed)}
        reached |= more
    return sorted(p for m in reached for p in files[m]), sorted(changed), {**old, **sums}


if __name__ == "__main__":
    app, state = sys.argv[1:3]
    try:
        old = json.load(open(state))
    except (OSError, ValueError):
        old = None
    paths, changed, sums = above(app, old)
    for path in paths:
        os.utime(path)
    with open(state + ".new", "w") as out:
        json.dump(sums, out)
    os.replace(state + ".new", state)
    print("layout: %s changed what they hold, %d files above them are built again" % (", ".join(changed) if old is not None else "not known which modules", len(paths)))
