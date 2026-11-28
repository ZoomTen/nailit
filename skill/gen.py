# gen.py ROOT TEMPLATE OUT EXPECTED: expands %%path a b [dedent]%% lines with source lines.
# %%-path a b%% omits those lines; EXPECTED/<path> gets each source minus its omitted lines.
import os, re, sys
root, tpl, out, exp = sys.argv[1:5]
cache, omit, res = {}, {}, []
for line in open(tpl, encoding="utf-8").read().split("\n"):
    m = re.fullmatch(r"%%(-?)(\S+) (\d+) (\d+)(?: (\d+))?%%", line)
    if not m:
        res.append(line); continue
    path, a, b, d = m[2], int(m[3]), int(m[4]), int(m[5] or 0)
    src = cache.setdefault(path, open(f"{root}/{path}", encoding="utf-8").read().split("\n"))
    if m[1]:
        omit.setdefault(path, set()).update(range(a - 1, b)); continue
    for l in src[a - 1:b]:
        if l and not l.startswith(" " * d):
            sys.exit(f"{path}:{a}-{b}: line not indented by {d}: {l!r}")
        res.append(l[d:] if l else l)
open(out, "w", encoding="utf-8").write("\n".join(res))
for path, src in cache.items():
    os.makedirs(os.path.dirname(f"{exp}/{path}"), exist_ok=True)
    skip = omit.get(path, set())
    open(f"{exp}/{path}", "w", encoding="utf-8").write("\n".join(l for i, l in enumerate(src) if i not in skip))
