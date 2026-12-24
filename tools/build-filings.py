#!/usr/bin/env python3
"""Builds filings.json — early-career US base salaries per firm, from the
Department of Labor's H-1B wage filings.

Every US employer hiring on an H-1B files the salary it will pay, with the job
title, the worksite and the prevailing-wage level, and the Department publishes
all of it each quarter (Office of Foreign Labor Certification, "LCA disclosure
data"). It is a federal government work, so public domain: unlike self-reported
salary sites, it can be downloaded, reduced and committed.

    python3 -m pip install openpyxl
    python3 tools/build-filings.py --fetch [cache-dir]     # the latest four quarters
    python3 tools/build-filings.py LCA_Disclosure_Data_FY2026_Q*.xlsx

--fetch finds the newest quarterly files at the addresses the Department uses —
it has published under three different paths, one with a typo — and downloads
the four most recent into the cache directory (default .local-audit/lca),
skipping any already there. They are 80-250 MB each. A case can appear in more
than one quarter's file, so filings are counted once per case number.

What is kept: certified, full-time filings for the firms in companies.json
without senior/staff/lead-type titles — junior pay, not a firm's whole ladder.
Not the prevailing-wage level: quant firms file new-grad researchers at level
III-IV because the level follows the job's requirements, so filtering on it
dropped Jump Trading entirely. Each filing states a range, and its midpoint is
the figure: SIG files the legal minimum as the bottom ("$88,100 - $222,000"), so
the bottom alone read as a third of what it pays. They are grouped by firm, kind
of role and worksite, and reduced to a count and quartiles of annual base
salary. Base only: the filings carry no bonus or equity.
"""
import json
import re
import statistics
import sys
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# Firms whose filing name isn't their roster name followed by a legal suffix.
# Listed in full where a bare prefix would catch the wrong employer —
# Susquehanna University, Citadel Roofing, IMC Capital Investment.
EMPLOYERS = {
    "SIG": ["SUSQUEHANNA INTERNATIONAL", "SUSQUEHANNA SECURITIES"],
    "IMC Trading": ["IMC AMERICAS", "IMC FINANCIAL MARKETS", "IMC TRADING",
                    "POLAR OPERATIONS LLC D B A IMC MARKETS"],
    "Jump Trading": ["JUMP OPERATIONS", "JUMP TRADING"],
    "DRW": ["DRW HOLDINGS", "DRW TRADING", "DRW TECHNOLOGIES"],
    "Meta": ["META PLATFORMS", "FACEBOOK"],
    "Google": ["GOOGLE LLC", "GOOGLE INC"],
    "Citadel": ["CITADEL ENTERPRISE AMERICAS", "CITADEL AMERICAS SERVICES",
                "CITADEL ENTP SERVICES", "CITADEL LLC"],
    "Citadel Securities": ["CITADEL SECURITIES"],
    "D. E. Shaw": ["D E SHAW", "DE SHAW"],
    "Hudson River Trading": ["HUDSON RIVER TRADING"],
    "Two Sigma": ["TWO SIGMA"],
    "Jane Street": ["JANE STREET"],
    "Optiver": ["OPTIVER"],
    "Amazon": ["AMAZON COM SERVICES", "AMAZON DEVELOPMENT CENTER", "AMAZON WEB SERVICES"],
    "Apple": ["APPLE INC"],
    "Microsoft": ["MICROSOFT CORPORATION"],
    "Nvidia": ["NVIDIA CORPORATION"],
    "JPMorgan Chase": ["JPMORGAN CHASE"],
    "Goldman Sachs": ["GOLDMAN SACHS"],
}
SUFFIXES = r"(?:LLC|L L C|LLP|LP|L P|INC|INCORPORATED|CORP|CORPORATION|CO|COMPANY|LTD|LIMITED|PLC|HOLDINGS|GROUP|US|USA|AMERICAS|AMERICA|SERVICES)"
SENIOR = re.compile(r"\b(senior|sr|staff|principal|lead|manager|director|head|vp|vice president|"
                    r"partner|chief|architect|distinguished|fellow|ii|iii|iv|l[4-9]|e[5-9])\b", re.I)


def norm(name):
    s = re.sub(r"[^A-Z0-9 ]", " ", name.upper())
    return re.sub(r"\s+", " ", s).strip()


def employer_matcher(firms):
    """employer name -> roster firm, or None."""
    rules = []
    for firm in firms:
        prefixes = EMPLOYERS.get(firm) or [norm(firm)]
        for p in prefixes:
            rules.append((norm(p), firm))
    # Longest first, so "CITADEL SECURITIES" wins over "CITADEL".
    rules.sort(key=lambda r: -len(r[0]))

    def match(employer):
        e = norm(employer)
        for prefix, firm in rules:
            if e == prefix or e.startswith(prefix + " "):
                rest = e[len(prefix):].strip()
                # Only legal suffixes may follow a bare roster name, so "JUMP" is
                # Jump Trading's and not "JUMPSTART TECHNOLOGIES".
                if not rest or firm in EMPLOYERS or re.fullmatch(rf"(?:{SUFFIXES}\s*)+", rest):
                    return firm
        return None
    return match


def role(title):
    """The kinds of role the app groups by — LevelsFYI.role in Pay.swift."""
    t = title.lower()
    builds = any(w in t for w in ("engineer", "developer", "software"))
    if "quant" in t and ("developer" in t or " dev" in t):
        return "quantDeveloper"
    if "quant" in t and "research" in t:
        return "quantResearch"
    if ("trader" in t or "trading" in t) and not builds:
        return "quantTrader"
    if "data scien" in t:
        return "data"
    if any(w in t for w in ("fpga", "asic", "hardware")):
        return "hardware"
    if builds:
        return "software"
    return None


def annual(amount, unit):
    per = {"year": 1, "month": 12, "bi-weekly": 26, "week": 52, "hour": 2080}
    u = (unit or "").strip().lower()
    for k, m in per.items():
        if u.startswith(k):
            return amount * m
    return None


def number(v):
    if v is None:
        return None
    if isinstance(v, (int, float)):
        return float(v)
    try:
        return float(re.sub(r"[^0-9.]", "", str(v)) or "nan")
    except ValueError:
        return None


def rows(path):
    from openpyxl import load_workbook
    wb = load_workbook(path, read_only=True, data_only=True)
    sheet = wb.worksheets[0]
    it = sheet.iter_rows(values_only=True)
    header = [str(h or "").strip().upper() for h in next(it)]
    col = {h: i for i, h in enumerate(header)}

    def pick(*names):
        for n in names:
            if n in col:
                return col[n]
        raise SystemExit(f"{path}: no column {names[0]} (has {', '.join(header[:12])}, …)")

    c = dict(case=pick("CASE_NUMBER"), status=pick("CASE_STATUS"), employer=pick("EMPLOYER_NAME"), title=pick("JOB_TITLE"),
             city=pick("WORKSITE_CITY", "WORKSITE_CITY_1"), state=pick("WORKSITE_STATE", "WORKSITE_STATE_1"),
             wage=pick("WAGE_RATE_OF_PAY_FROM", "WAGE_RATE_OF_PAY_FROM_1"),
             wage_to=pick("WAGE_RATE_OF_PAY_TO", "WAGE_RATE_OF_PAY_TO_1"),
             unit=pick("WAGE_UNIT_OF_PAY", "WAGE_UNIT_OF_PAY_1"),
             fulltime=pick("FULL_TIME_POSITION"), begin=pick("BEGIN_DATE"))
    for r in it:
        yield {k: r[i] if i < len(r) else None for k, i in c.items()}
    wb.close()


def main(paths):
    roster = json.load(open(ROOT / "companies.json"))["companies"]
    match = employer_matcher(sorted({c["name"] for c in roster}))
    groups = defaultdict(list)
    cases = set()
    seen = kept = 0
    latest = ""
    for path in paths:
        print(f"reading {path} …", file=sys.stderr)
        for r in rows(path):
            seen += 1
            # Exactly "Certified": "Certified - Withdrawn" is a hire that didn't happen.
            if str(r["status"] or "").strip().upper() != "CERTIFIED":
                continue
            if str(r["fulltime"] or "Y").upper()[:1] != "Y":
                continue
            firm = match(str(r["employer"] or ""))
            title = str(r["title"] or "")
            kind = role(title) if firm else None
            if not kind or SENIOR.search(title):
                continue
            low, high = number(r["wage"]) or 0, number(r["wage_to"])
            mid = (low + high) / 2 if high and high > low else low
            pay = annual(mid, r["unit"])
            if not pay or not 40_000 <= pay <= 600_000:
                continue
            if r["case"] in cases:
                continue
            cases.add(r["case"])
            city = str(r["city"] or "").strip().title()
            state = str(r["state"] or "").strip().upper()
            groups[(firm, kind, city, state)].append(pay)
            kept += 1
            latest = max(latest, str(r["begin"] or "")[:10])

    out = defaultdict(list)
    for (firm, kind, city, state), pays in sorted(groups.items()):
        pays.sort()
        q = statistics.quantiles(pays, n=4) if len(pays) >= 4 else [pays[0], statistics.median(pays), pays[-1]]
        out[firm].append({"role": kind, "city": city, "state": state, "n": len(pays),
                          "p25": round(q[0]), "median": round(statistics.median(pays)), "p75": round(q[-1])})
    doc = {
        "_source": "US Department of Labor, OFLC H-1B LCA disclosure data (public domain). "
                   "Certified full-time filings, senior titles excluded, midpoint of each "
                   "filed range; annual base salary only.",
        "_files": [Path(p).name for p in paths],
        "_latestBegin": latest,
        "firms": out,
    }
    target = ROOT / "filings.json"
    json.dump(doc, open(target, "w"), indent=1, sort_keys=True)
    print(f"{seen} filings read, {kept} kept, {sum(len(v) for v in out.values())} groups "
          f"for {len(out)} firms -> {target}", file=sys.stderr)


PATHS = [
    "https://www.dol.gov/media/LCA_Disclosure_Data_FY{fy}_Q{q}.xlsx",
    "https://www.dol.gov/media/LCA_Dislclosure_Data_FY{fy}_Q{q}.xlsx",
    "https://www.dol.gov/sites/dolgov/files/ETA/oflc/pdfs/LCA_Disclosure_Data_FY{fy}_Q{q}.xlsx",
]


def fetch(cache):
    """The four newest quarterly files, downloaded into `cache` as needed."""
    import datetime
    import urllib.request
    cache = Path(cache)
    cache.mkdir(parents=True, exist_ok=True)
    today = datetime.date.today()
    fy = today.year + (1 if today.month >= 10 else 0)   # federal years start in October
    found = []
    for year in range(fy, fy - 3, -1):
        for q in (4, 3, 2, 1):
            if len(found) == 4:
                break
            for template in PATHS:
                url = template.format(fy=year, q=q)
                target = cache / f"LCA_FY{year}_Q{q}.xlsx"
                if target.exists():
                    found.append(target)
                    break
                try:
                    req = urllib.request.Request(url, method="HEAD")
                    urllib.request.urlopen(req, timeout=30).close()
                except Exception:
                    continue
                print(f"downloading {url} …", file=sys.stderr)
                urllib.request.urlretrieve(url, target)
                found.append(target)
                break
    if not found:
        sys.exit("no quarterly files found at dol.gov")
    return [str(p) for p in found]


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    if sys.argv[1] == "--fetch":
        main(fetch(sys.argv[2] if len(sys.argv) > 2 else ROOT / ".local-audit" / "lca"))
    else:
        main(sys.argv[1:])
