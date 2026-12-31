#!/usr/bin/env python3
# Splits data/calls.json.gz into slim per-month files the static dashboard reads.
# Run after generate-json.R, from the repo root:  python3 data/split-calls.py
import json, gzip, os, glob
from collections import defaultdict

DATA = "data"
KEEP = ['Campaign','Username','Profile ID','Account Manager(VIP) / Black List','VIP Category','Type','Value','Email Ban',
        "Agent's Gender",'Agent','Date of Call','Time of Call','Month of Call','Response','Attitude','Reason',
        'Promo Code Credited','Comments','Agent 2nd attempt','Response 2nd attempt','Attitude 2nd attempt','Reason 2nd attempt','Exclusion Reason']

def main():
    src = os.path.join(DATA, "calls.json.gz")
    with gzip.open(src) as fh:
        rows = json.load(fh)
    calls_dir = os.path.join(DATA, "calls")
    os.makedirs(calls_dir, exist_ok=True)
    for f in glob.glob(os.path.join(calls_dir, "*.json.gz")):
        os.remove(f)  # clear stale months
    by_month = defaultdict(list)
    for r in rows:
        by_month[r["Month of Call"]].append({k: r.get(k, "") for k in KEEP})
    months = sorted(by_month)
    midx = {m: i for i, m in enumerate(months)}
    for m in months:
        with gzip.open(os.path.join(calls_dir, m + ".json.gz"), "wb", compresslevel=9) as fh:
            fh.write(json.dumps(by_month[m], ensure_ascii=False, separators=(",", ":")).encode())
    with open(os.path.join(DATA, "calls-index.json"), "w") as fh:
        json.dump({"months": months, "counts": {m: len(by_month[m]) for m in months}, "latest": months[-1]}, fh)
    cust = defaultdict(set)
    for m in months:
        for r in by_month[m]:
            cust[r["Profile ID"]].add(midx[m])
    with gzip.open(os.path.join(DATA, "customer-months.json.gz"), "wb", compresslevel=9) as fh:
        fh.write(json.dumps({p: sorted(s) for p, s in cust.items()}, separators=(",", ":")).encode())
    print(f"split-calls: {len(months)} months, latest {months[-1]} ({len(by_month[months[-1]])} rows), {len(cust)} customers")

if __name__ == "__main__":
    main()
