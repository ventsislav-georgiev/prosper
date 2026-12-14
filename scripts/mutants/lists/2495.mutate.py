#!/usr/bin/env python3 -I
"""#2495 mutants: mutate.py <copy>/app <name>; text edits only, each anchor asserted to occur exactly once."""
import json, os, sys
LIST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "2495.json")
def main():
    app, name = sys.argv[1], sys.argv[2]
    lst = json.load(open(LIST if os.path.exists(LIST) else os.path.join(app, "..", "scripts/mutants/lists/2495.json")))
    m = next(x for x in lst["mutants"] if x["name"] == name)
    p = os.path.join(app, m["file"][len("app/"):])
    s = open(p).read()
    assert s.count(m["old"]) == 1, (name, s.count(m["old"]))
    open(p, "w").write(s.replace(m["old"], m["new"]))
    print("applied", name, p)
main()
