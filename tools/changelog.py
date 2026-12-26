#!/usr/bin/python3 -I
"""tools/changelog.py -- one small file per change in changelog.d/, so that branches don't conflict in CHANGELOG.md.

  tools/changelog.py check                 are the files in changelog.d/ well-formed? (the unit tests run this)
  tools/changelog.py show                  the entries of the next release, put together
  tools/changelog.py release X.Y.Z [DATE]  move them into CHANGELOG.md as "## X.Y.Z (DATE)" (default: today)
  tools/changelog.py notes X.Y.Z           that version's section for its release page, wrapped lines joined: GitHub
                                           breaks the line there wherever the file does
  --root DIR                               another checkout than this one

A file, changelog.d/NAME.md, holds a group in bold and its entries, written for users, as CHANGELOG.md will show them:

  **Host updates**
  - New: `HOST_CHECKS`, your own checks of the host, such as "is the NAS mounted?". One that worked before a host
    update and fails after its reboot rolls the host back.

Entries of the same group are put together, in the order of the file names. What already stands under "## Unreleased" in
CHANGELOG.md comes first.
"""
# SPDX-License-Identifier: GPL-3.0-or-later
import datetime, os, re, sys

GROUP = re.compile(r"\*\*[^*]+\*\*$")
WIDTH = 120


def problems(name, text):
    """What is wrong with one file -> list of messages."""
    out = []
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]*\.md", name):
        out.append("name: only a-z, 0-9 and -, ending in .md")
    if not text.endswith("\n") or text.endswith("\n\n"):
        out.append("must end with one newline")
    prev = ""                                   # what the line before was: group, entry (or its continuation), blank
    for n, line in enumerate(text.rstrip("\n").split("\n"), 1):
        if GROUP.match(line):
            if prev in ("group", "entry"):
                out.append(f"line {n}: a blank line belongs before a group")
            kind = "group"
        elif line.startswith("- ") and len(line) > 2:
            kind = "entry"
            if not prev:
                out.append(f"line {n}: starts without a group (**Name**)")
            elif prev == "blank":
                out.append(f"line {n}: no blank lines between entries")
        elif line.startswith("  ") and line.strip():
            kind = "entry"
            if prev != "entry":
                out.append(f"line {n}: continues nothing")
        elif not line:
            kind = "blank"
            if prev != "entry":
                out.append(f"line {n}: blank line in the wrong place")
        else:
            kind = prev or "entry"
            out.append(f"line {n}: neither a group (**Name**), nor an entry (- ...), nor its continuation (two spaces)")
        if len(line) > WIDTH:
            out.append(f"line {n}: longer than {WIDTH} characters")
        if line != line.rstrip():
            out.append(f"line {n}: spaces at the end")
        prev = kind
    if prev == "group":
        out.append("a group without an entry")
    return out


def groups(text):
    """Text -> (what stands before the first group, {group line: its text}), in order; the same group twice is joined."""
    intro, out, cur = [], {}, None
    for line in text.strip("\n").split("\n"):
        if GROUP.match(line):
            cur = out.setdefault(line, [])
        else:
            (intro if cur is None else cur).append(line)
    return "\n".join(intro).strip("\n"), {g: "\n".join(x for x in ls).strip("\n") for g, ls in out.items()}


def combine(texts):
    """Several texts -> one: introductions first, then each group once with everything that belongs to it."""
    intros, all_groups = [], {}
    for text in texts:
        intro, gs = groups(text)
        intros += [intro] if intro else []
        for g, body in gs.items():
            all_groups.setdefault(g, []).append(body)
    return "\n\n".join(intros + [g + "\n" + "\n".join(bs) for g, bs in all_groups.items()])


def files(root):
    d = os.path.join(root, "changelog.d")
    return [os.path.join(d, f) for f in sorted(os.listdir(d)) if not f.startswith(".")] if os.path.isdir(d) else []


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def check(root):
    bad = [f"changelog.d/{os.path.basename(p)}: {m}" for p in files(root) for m in problems(os.path.basename(p), read(p))]
    print("\n".join(bad), file=sys.stderr, end="\n" if bad else "")
    return not bad


def split(log):
    """CHANGELOG.md -> (its title, the text under "## Unreleased", the released versions)."""
    m = re.search(r"^## ", log, re.M)
    head, rest = (log[:m.start()], log[m.start():]) if m else (log, "")
    m = re.match(r"## Unreleased *\n(.*?)(?=^## |\Z)", rest, re.M | re.S)
    return (head, m[1], rest[m.end():]) if m else (head, "", rest)


def unwrap(text):
    """One line per paragraph and entry; tables and code stay as they are."""
    out, code = [], False
    for line in text.split("\n"):
        fence = line.lstrip().startswith("```")
        new = code or fence or re.match(r"\s*([-*>] |\d+\. |#+ |\||$)", line)
        if new or not out or re.match(r"\s*(```|#+ |\||$)", out[-1]) or GROUP.match(out[-1]):
            out.append(line)
        else:
            out[-1] += " " + line.strip()
        code ^= fence
    return "\n".join(out)


def main(argv):
    root = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
    if "--root" in argv[:-1]:
        i = argv.index("--root")
        root = argv[i + 1]
        del argv[i:i + 2]
    cmd = argv[0] if argv else ""
    if cmd in ("-h", "--help", "help"):
        print(__doc__.strip())
        return 0
    if cmd not in ("check", "show", "release", "notes") or len(argv) > {"release": 3, "notes": 2}.get(cmd, 1):
        sys.exit(__doc__)
    if not check(root):
        return 1
    if cmd == "check":
        return 0
    path = os.path.join(root, "CHANGELOG.md")
    head, unreleased, released = split(read(path))
    body = combine([t for t in [unreleased] + [read(p) for p in files(root)] if t.strip()])
    if cmd == "show":
        print(body)
        return 0
    if len(argv) < 2 or not re.fullmatch(r"\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?", argv[1]):
        sys.exit(f"changelog: which version? tools/changelog.py {cmd} X.Y.Z" + " [YYYY-MM-DD]" * (cmd == "release"))
    if cmd == "notes":
        m = re.search(rf"^## {re.escape(argv[1])}(?: [^\n]*)?\n(.*?)(?=^## |\Z)", released, re.M | re.S)
        if not m or not m[1].strip():
            sys.exit(f"changelog: CHANGELOG.md has no section {argv[1]}")
        print(unwrap(m[1].strip("\n")))
        return 0
    version, date = argv[1], argv[2] if len(argv) > 2 else datetime.date.today().isoformat()
    datetime.date.fromisoformat(date)
    if re.search(rf"^## {re.escape(version)}( |$)", released, re.M):
        sys.exit(f"changelog: CHANGELOG.md already has a section {version}")
    if not body:
        sys.exit("changelog: nothing to release: no files in changelog.d/ and nothing under Unreleased")
    with open(path + ".new", "w", encoding="utf-8") as f:
        f.write(f"{head}## {version} ({date})\n\n{body}\n\n{released}".rstrip("\n") + "\n")
    os.replace(path + ".new", path)
    for p in files(root):                       # only once CHANGELOG.md holds them
        os.remove(p)
    print(f"CHANGELOG.md: section {version} ({date}) written, changelog.d/ emptied; read it, then commit both")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
