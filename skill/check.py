import re, sys
t, h = (open(p, encoding="utf-8").read() for p in sys.argv[1:3])
L = t.split("\n")
H = re.compile(r"^```\w*[ \t]+(.+)$")
ind = lambda s: len(s) - len(s.lstrip(" "))
defs = [m[1] for l in L if (m := H.match(l))]
refs = set(re.findall(r"@\{(.+?)\}", t))
false, name, body, prose, selfs = [], None, [], "", []
for l in L:
    if name is None and (m := H.match(l)):
        name, body = m[1], []
        if f"(#{re.sub('[_ ]', '', name).lower()})" in prose: selfs.append(name)
        continue
    if name is not None and l.startswith("```"):
        for i, x in enumerate(body):
            if (r := re.fullmatch(r"( *)@\{(.+)\}", x)):
                nxt = next((y for y in body[i + 1:] if y.strip()), None)
                if nxt and ind(nxt) > len(r[1]): false.append((name, x.strip()))
        name, prose = None, ""; continue
    if name is not None: body.append(l)
    else: prose += l + "\n"
ids = set(re.findall(r'id="([^"]+)"', h))
print("dupes", sorted({d for d in defs if defs.count(d) > 1}))
print("unused", [d for d in defs if d not in refs and not d.startswith("/")])
print("undefined", sorted(refs - set(defs)))
print("broken links", sorted({x for x in re.findall(r'href="#([^"]+)"', h) if x not in ids}))
print("indented starts", [l for i, l in enumerate(L) if H.match(l) and L[i + 1][:1] in (" ", "\t")])
print("false indents", false)
print("self links", selfs)
print("figures", h.count("<figure>"))
