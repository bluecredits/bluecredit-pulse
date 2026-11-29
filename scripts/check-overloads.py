#!/usr/bin/env python3
"""Finds SQL functions defined with two different argument lists in schema.sql without the old one being dropped.
Postgres keeps both, which makes calls ambiguous or leaves an old, unpatched copy callable (the review's B14/B21).
Usage: python3 scripts/check-overloads.py supabase/schema.sql
Intended overloads go in ALLOWED."""
import re, sys
ALLOWED = set()
sql = open(sys.argv[1]).read()
sql_nc = re.sub(r"--[^\n]*", "", sql)

def types(args):
    out, depth, cur = [], 0, ""
    for ch in args:
        if ch == "(": depth += 1
        if ch == ")": depth -= 1
        if ch == "," and depth == 0: out.append(cur); cur = ""
        else: cur += ch
    if cur.strip(): out.append(cur)
    res = []
    for a in out:
        a = re.split(r"\s+(default|=)\s+", a.strip(), flags=re.I)[0].strip().lower()
        a = re.sub(r"^(in|out|inout|variadic)\s+", "", a)
        parts = a.split(None, 1)
        t = parts[1] if len(parts) == 2 and not parts[0] in ("double", "character", "timestamp", "time") else a
        res.append(re.sub(r"\s+", " ", t).replace("public.", ""))
    return tuple(res)

defs = {}   # name -> {signature: last position}
for m in re.finditer(r"create\s+(?:or\s+replace\s+)?function\s+public\.(\w+)\s*\(", sql_nc, re.I):
    i, depth = m.end(), 1
    while depth:
        depth += {"(": 1, ")": -1}.get(sql_nc[i], 0); i += 1
    defs.setdefault(m.group(1), {})[types(sql_nc[m.end():i - 1])] = m.start()
drops = {}
for m in re.finditer(r"drop\s+function\s+if\s+exists\s+public\.(\w+)\s*\(([^;]*?)\)\s*(?:cascade)?\s*;", sql_nc, re.I):
    drops.setdefault(m.group(1), []).append((types(m.group(2)), m.start()))
bad = 0
for name, sigs in sorted(defs.items()):
    if len(sigs) < 2 or name in ALLOWED: continue
    live = [s for s, pos in sigs.items() if not any(d == s and dp > pos for d, dp in drops.get(name, []))]
    if len(live) > 1:
        bad += 1
        print(f"{name}: defined with {len(live)} argument lists still live: " + " | ".join("(" + ", ".join(s) + ")" for s in live))
if bad: print(f"{bad} function(s) with more than one live argument list. Drop the old one or add the name to ALLOWED."); sys.exit(1)
print(f"{len(defs)} functions, no accidental overloads")
