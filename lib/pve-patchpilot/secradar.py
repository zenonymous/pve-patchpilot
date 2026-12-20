#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""secradar.py -- security radar and end-of-life radar: pure functions, files/stdin in, text out (no network here;
the shell fetches and caches).

  secradar.py ghsa VERSION [COMPONENT] < repository-advisories.json   (COMPONENT: Pi-hole's Core/Web/FTL)
      -> "id<TAB>severity<TAB>cve<TAB>patched<TAB>published<TAB>summary" for each published advisory whose vulnerable
         range contains VERSION
  secradar.py osv-query ECOSYSTEM < pkgs           (pkgs: "source installed candidate" lines)
      -> the OSV.dev /v1/querybatch request body (two queries per source package: installed and candidate version)
  secradar.py osv-fixed PKGS RESPONSE              -> "source<TAB>id,id,..." vulnerabilities the update fixes
  secradar.py vulns DIR ID...                       -> "id<TAB>cve<TAB>severity" from cached OSV records (DIR/ID.json)
  secradar.py kev KEV_JSON CVE...                   -> "cve<TAB>dateAdded<TAB>name" for CVEs on the CISA KEV list
  secradar.py eol PRODUCT_JSON CYCLE TODAY          -> "eol|soon|ok|unknown<TAB>eol-date<TAB>days-left<TAB>latest"
  secradar.py ecosystem ID VERSION_ID VERSION       -> OSV ecosystem name (Debian:13, Ubuntu:24.04:LTS, Alpine:v3.24, ...)
"""
import json, os, re, sys
from datetime import date

SEV_ORDER = {"critical": 4, "high": 3, "medium": 2, "moderate": 2, "low": 1}


# ---- versions (app releases, semver-ish) ----
def vkey(v):
    """comparable key for app versions: v1.2.3, 12.0-RC5, 2.38.3, 1.0.0-beta.2"""
    v = str(v).strip().lstrip("vV")
    m = re.match(r"^(\d+(?:\.\d+)*)(.*)$", v)
    if not m: return None
    nums = [int(x) for x in m.group(1).split(".")]
    rest = m.group(2).lstrip("-+._~").lower()
    # a pre-release sorts before the release: (0, tag, n) < (1,)
    if rest and re.match(r"^(alpha|beta|rc|pre|preview|dev)", rest):
        t = re.match(r"^([a-z]+)\.?(\d*)", rest)
        pre = (0, t.group(1), int(t.group(2) or 0))
    else:
        pre = (1,)
    return nums, pre


def vcmp(a, b):
    ka, kb = vkey(a), vkey(b)
    if ka is None or kb is None: return None
    na, nb = ka[0][:], kb[0][:]
    n = max(len(na), len(nb)); na += [0] * (n - len(na)); nb += [0] * (n - len(nb))
    if na != nb: return 1 if na > nb else -1
    if ka[1] != kb[1]: return 1 if ka[1] > kb[1] else -1
    return 0


def in_range(version, rng):
    """GitHub vulnerable_version_range: '< 12.0', '>= 1.0, < 1.57.0', '= 1.2.3' -> True/False/None (can't tell)"""
    if not rng: return None
    for part in rng.split(","):
        m = re.match(r"^\s*(<=|>=|<|>|=)?\s*(\S+)\s*$", part)
        if not m: return None
        op, ver = m.group(1) or "=", m.group(2)
        c = vcmp(version, ver)
        if c is None: return None
        if not {"<": c < 0, "<=": c <= 0, ">": c > 0, ">=": c >= 0, "=": c == 0}[op]: return False
    return True


def fix_versions(patched, component=""):
    """'10.8.10' / '>=1.57.0' / '3.3.5, 3.4.1' / free text 'Core >=v6.4.2 FTL >=v6.6.1' -> version strings; with
    COMPONENT (Pi-hole's Core/Web/FTL), the version named for that component wins"""
    text = patched or ""
    if component:
        m = re.search(r"\b%s\b\s*[>=^~]*\s*(v?\d+(?:\.\d+)+)" % re.escape(component), text, re.I)
        if m: return [m.group(1)]
    return re.findall(r"v?\d+(?:\.\d+)+(?:-[0-9A-Za-z.]+)?", text) if re.search(r"[A-Za-z]{3}", re.sub(r"v\d", "", text)) \
        else [p for p in (re.sub(r"^[\s>=^~]+", "", x).strip() for x in text.split(",")) if vkey(p)]


def fixed_by(version, patched, component=""):
    """vendors often enter open ranges ('>=10.8.0') but name the fix ('10.8.10'): at or above the newest fix, or a fix on
    the installed version's own release line (same major.minor: backports), means not affected"""
    ps = [p for p in fix_versions(patched, component) if vkey(p)]
    if not ps: return False
    newest = max(ps, key=lambda p: (vkey(p)[0], vkey(p)[1]))
    at_least = lambda p: (lambda c: c is not None and c >= 0)(vcmp(version, p))   # (vcmp: 0 = equal, None = unknown)
    if at_least(newest): return True
    line = lambda v: vkey(v)[0][:2]
    return bool(vkey(version)) and any(line(p) == line(version) and at_least(p) for p in ps)


def ghsa(advisories, version, component=""):
    out = []
    for a in advisories if isinstance(advisories, list) else []:
        if a.get("state", "published") != "published" or a.get("withdrawn_at"): continue
        hit, patched = False, []
        for v in a.get("vulnerabilities") or []:
            rng = v.get("vulnerable_version_range") or ""
            # no upper bound and no fixed version: can't be judged (repository advisories are published once a fix
            # exists, so the vendor most likely just didn't fill it in) -> not reported
            if "<" not in rng and not fix_versions(v.get("patched_versions"), component): continue
            if in_range(version, rng) and not fixed_by(version, v.get("patched_versions"), component):
                hit = True
                if v.get("patched_versions"): patched.append(v["patched_versions"])
        if hit:
            out.append((a.get("ghsa_id", "?"), (a.get("severity") or "unknown").lower(), a.get("cve_id") or "-",
                        ", ".join(sorted(set(patched))) or "-", (a.get("published_at") or "")[:10],
                        re.sub(r"\s+", " ", (a.get("summary") or "").strip())[:140]))
    return sorted(out, key=lambda r: (-SEV_ORDER.get(r[1], 0), r[0]))


# ---- OSV ----
def ecosystem(os_id, version_id, version):
    os_id = os_id.lower()
    if os_id == "debian": return "Debian:" + version_id.split(".")[0]
    if os_id == "ubuntu": return "Ubuntu:" + version_id + (":LTS" if "LTS" in version else "")
    if os_id == "alpine": return "Alpine:v" + ".".join(version_id.split(".")[:2])
    if os_id == "almalinux": return "AlmaLinux:" + version_id.split(".")[0]
    if os_id in ("rocky", "rockylinux"): return "Rocky Linux:" + version_id.split(".")[0]
    return ""


def read_pkgs(text):
    out = []
    for line in text.splitlines():
        f = line.split()
        if len(f) >= 3 and f[1] != f[2]: out.append((f[0], f[1], f[2]))
    return out


def osv_query(eco, pkgs):
    q = []
    for src, inst, cand in pkgs:
        for v in (inst, cand):
            q.append({"package": {"ecosystem": eco, "name": src}, "version": v})
    return json.dumps({"queries": q})


def osv_fixed(pkgs, response):
    res = response.get("results") or []
    out = []
    for i, (src, inst, cand) in enumerate(pkgs):
        if 2 * i + 1 >= len(res): break
        before = {v["id"] for v in (res[2 * i].get("vulns") or [])}
        after = {v["id"] for v in (res[2 * i + 1].get("vulns") or [])}
        fixed = sorted(before - after)
        if fixed: out.append((src, ",".join(fixed)))
    return out


def cve_of(vid, rec=None):
    m = re.search(r"CVE-\d{4}-\d+", vid)
    if m: return m.group(0)
    for a in (rec or {}).get("aliases") or []:
        if a.startswith("CVE-"): return a
    for a in (rec or {}).get("upstream") or []:
        if a.startswith("CVE-"): return a
    return "-"


def cvss3(vector):
    """CVSS 3.x base score from a vector string (CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:N/I:N/A:H -> 7.5), None if invalid"""
    try:
        m = dict(p.split(":", 1) for p in vector.split("/")[1:])
        sc = m["S"] == "C"
        av = {"N": 0.85, "A": 0.62, "L": 0.55, "P": 0.2}[m["AV"]]; ac = {"L": 0.77, "H": 0.44}[m["AC"]]
        pr = {"N": 0.85, "L": 0.68 if sc else 0.62, "H": 0.5 if sc else 0.27}[m["PR"]]; ui = {"N": 0.85, "R": 0.62}[m["UI"]]
        cia = [{"H": 0.56, "L": 0.22, "N": 0.0}[m[k]] for k in ("C", "I", "A")]
    except (KeyError, ValueError):
        return None
    iss = 1 - (1 - cia[0]) * (1 - cia[1]) * (1 - cia[2])
    imp = 7.52 * (iss - 0.029) - 3.25 * (iss - 0.02) ** 15 if sc else 6.42 * iss
    if imp <= 0: return 0.0
    raw = min((1.08 if sc else 1) * (imp + 8.22 * av * ac * pr * ui), 10)
    i = round(raw * 100000)   # CVSS 3.1 "roundup" to one decimal, done in integers
    return i / 100000.0 if i % 10000 == 0 else (i // 10000 + 1) / 10.0


def severity_of(rec):
    """Debian urgency / Ubuntu priority / a CVSS score, as low|medium|high|critical|unknown"""
    for aff in rec.get("affected") or []:
        es = aff.get("ecosystem_specific") or {}
        u = str(es.get("urgency") or es.get("priority") or "").lower().rstrip("*")
        if u in ("low", "medium", "high", "critical"): return u
        if u == "unimportant": return "low"
    for s in rec.get("severity") or []:   # the distribution's own rating first (it knows how the package is used there)
        if s.get("type") in ("Ubuntu",) and str(s.get("score", "")).lower() in SEV_ORDER:
            return str(s["score"]).lower()
    for s in rec.get("severity") or []:
        sc = str(s.get("score", ""))
        x = float(sc) if re.match(r"^\d+(\.\d+)?$", sc) else cvss3(sc) if sc.startswith("CVSS:3") else None
        if x is not None:
            return "critical" if x >= 9 else "high" if x >= 7 else "medium" if x >= 4 else "low" if x > 0 else "unknown"
    ds = (rec.get("database_specific") or {}).get("severity")
    if isinstance(ds, str) and ds.lower() in SEV_ORDER: return ds.lower()
    return "unknown"


def vulns(d, ids):
    out = []
    for vid in ids:
        try:
            rec = json.load(open(os.path.join(d, vid + ".json"), encoding="utf-8"))
        except (OSError, ValueError):
            rec = {}
        out.append((vid, cve_of(vid, rec), severity_of(rec) if rec else "unknown"))
    return out


def kev(doc, cves):
    idx = {v.get("cveID"): v for v in (doc.get("vulnerabilities") or [])}
    return [(c, idx[c].get("dateAdded", "?"), (idx[c].get("vulnerabilityName") or "")[:100]) for c in cves if c in idx]


# ---- end of life (endoflife.date API v1) ----
def eol(doc, cycle, today):
    rels = ((doc.get("result") or {}).get("releases")) or []
    r = next((x for x in rels if str(x.get("name")) == str(cycle)), None)
    if r is None: return ("unknown", "-", "-", "-")
    d = r.get("eolFrom")
    latest = ((r.get("latest") or {}).get("name")) or "-"
    if not d:
        return ("eol" if r.get("isEol") else "ok", "-", "-", latest)
    left = (date.fromisoformat(d) - date.fromisoformat(today)).days
    return ("eol" if left <= 0 or r.get("isEol") else "soon" if left <= 90 else "ok", d, str(left), latest)


def main(argv):
    rd = lambda p: json.load(open(p, encoding="utf-8"))
    try:
        if len(argv) in (3, 4) and argv[1] == "ghsa":
            rows = ghsa(json.load(sys.stdin), argv[2], argv[3] if len(argv) == 4 else "")
        elif len(argv) == 3 and argv[1] == "osv-query":
            print(osv_query(argv[2], read_pkgs(sys.stdin.read()))); return 0
        elif len(argv) == 4 and argv[1] == "osv-fixed":
            rows = osv_fixed(read_pkgs(open(argv[2], encoding="utf-8").read()), rd(argv[3]))
        elif len(argv) >= 3 and argv[1] == "vulns":
            rows = vulns(argv[2], argv[3:])
        elif len(argv) >= 3 and argv[1] == "kev":
            rows = kev(rd(argv[2]), argv[3:])
        elif len(argv) == 5 and argv[1] == "eol":
            rows = [eol(rd(argv[2]), argv[3], argv[4])]
        elif len(argv) == 5 and argv[1] == "ecosystem":
            print(ecosystem(argv[2], argv[3], argv[4])); return 0
        else:
            print(__doc__, file=sys.stderr); return 64
    except (OSError, ValueError) as e:
        print(f"secradar: {e}", file=sys.stderr); return 1
    for r in rows: print("\t".join(r))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
