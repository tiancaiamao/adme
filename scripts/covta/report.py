#!/usr/bin/env python3
"""Merge TA program coverage (per-image maps + dumps) and write the report.

Layout written by the shims in this directory (see common.sh):
  <out>/maps/<tag>.covmap           rows: "<id> <file>:<line> <name>"
  <out>/raw/<tag>.<uniq>/cov-*.cov  rows: "<id> <count>"

Coverage ids are **image-local** (each instrumented image numbers its own
counters), so the merge key is the source position `<file>:<line> <name>`,
never the id.  Line 0 rows are function entries, line > 0 rows are
statements / match-arm bodies.

Usage: report.py <out-dir> <report.txt> <misses.txt>
Env:   COV_TA_MIN=<n>   optional gate on app/ function coverage (percent)
"""

import collections
import os
import re
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
BUCKETS = ("app", "lib", "test", "vendor-tinyactor", "vendor-pkgs", "other")


def die(msg):
    print(f"report.py: {msg}", file=sys.stderr)
    raise SystemExit(2)


def norm_path(p):
    """Fold the two spellings of one source file into a repo-relative path.

    The compiler records absolute paths, and this repo's identity link is
    `vendor/adme -> ..`, so the same file shows up as both
    `<repo>/app/x.ta` and `<repo>/vendor/adme/app/x.ta`.
    """
    for pre in (f"{REPO}/vendor/adme/", f"{REPO}/"):
        if p.startswith(pre):
            p = p[len(pre):]
            break
    if "/vendor/adme/" in p:
        p = p.split("/vendor/adme/", 1)[1]
    if p.startswith("./"):
        p = p[2:]
    return p


def bucket(path):
    if path.startswith("/"):
        return "other"
    top = path.split("/", 1)[0]
    if top in ("app", "lib", "test"):
        return top
    if top == "vendor":
        rest = path.split("/")[1] if "/" in path else ""
        if rest == "tinyactor":
            return "vendor-tinyactor"
        if rest == "tinyactor-pkgs":
            return "vendor-pkgs"
    return "other"


def parse_map(path):
    rows = {}
    for number, line in enumerate(path.read_text().splitlines(), 1):
        fields = line.split(None, 2)
        if len(fields) != 3:
            die(f"invalid coverage map row {path}:{number}: {line!r}")
        ident = int(fields[0])
        loc, name = fields[1], fields[2]
        file_name, sep, line_text = loc.rpartition(":")
        if not sep or not line_text.isdigit():
            die(f"invalid coverage location {loc!r} in {path}:{number}")
        rows[ident] = (norm_path(file_name), int(line_text), name)
    return rows


def load(out_dir):
    maps = {}
    for map_path in sorted((out_dir / "maps").glob("*.covmap")):
        maps[map_path.stem] = parse_map(map_path)
    if not maps:
        die(f"no instrumented coverage map under {out_dir}/maps — nothing to report")

    # hits[(path, line, name)] = summed count over every image that ran it
    hits = collections.Counter()
    dumped_tags = set()
    n_dumps = 0
    orphans = 0
    for raw_dir in sorted((out_dir / "raw").glob("*")):
        if not raw_dir.is_dir():
            continue
        tag = raw_dir.name.split(".", 1)[0]
        rows = maps.get(tag)
        dump_files = sorted(raw_dir.glob("cov-*.cov"))
        if rows is None:
            orphans += len(dump_files)
            continue
        for dump in dump_files:
            n_dumps += 1
            dumped_tags.add(tag)
            for number, line in enumerate(dump.read_text().splitlines(), 1):
                fields = line.split()
                if len(fields) != 2:
                    die(f"invalid coverage dump row {dump}:{number}: {line!r}")
                ident, count = int(fields[0]), int(fields[1])
                if ident not in rows or count < 0:
                    die(f"invalid coverage entry in {dump}:{number}: {line!r}")
                hits[rows[ident]] += count
    # images that were instrumented but whose run never wrote a dump: every
    # location they map is reported as never-executed (not an error)
    for tag, rows in maps.items():
        if tag not in dumped_tags:
            for loc in rows.values():
                hits.setdefault(loc, 0)
    if orphans:
        print(f"report.py: WARNING {orphans} dump(s) had no matching map "
              f"(image map missing) — ignored", file=sys.stderr)
    return maps, hits, n_dumps, len(dumped_tags), orphans


def aggregate(hits, key_fn):
    agg = collections.defaultdict(lambda: [0, 0, 0, 0])  # fn_hit, fn_all, st_hit, st_all
    for (path, line, _name), count in hits.items():
        a = agg[key_fn(path)]
        idx = 0 if line == 0 else 2
        a[idx + 1] += 1
        if count > 0:
            a[idx] += 1
    return agg


def pct(hit, total):
    return 100.0 * hit / total if total else 0.0


def row_key(row):
    """Repo paths first (app/, lib/, test/), then vendor/ and temp copies."""
    path, line, name = row
    return (0 if bucket(path) in ("app", "lib", "test") else 1, path, line, name)


def main():
    if len(sys.argv) != 4:
        die("usage: report.py <out-dir> <report.txt> <misses.txt>")
    out_dir, report_path, misses_path = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
    maps, hits, n_dumps, n_ran, orphans = load(out_dir)

    lines = []
    add = lines.append
    add("# TA program coverage — scripts/covta/report.py")
    add(f"generated: {time.strftime('%Y-%m-%d %H:%M:%S')}")
    add(f"images: {len(maps)} instrumented image(s), {n_ran} of them ran; "
        f"dumps: {n_dumps}")
    add(f"merged positions: {len(hits)} (key = <file>:<line> <name>; ids are image-local)")
    add("buckets: app/ lib/ test/ = repo TA sources; vendor-* = the locked toolchain (not our code)")
    add("")
    add(f"{'bucket':17s} {'fn hit/all':>14s} {'fn%':>7s}  {'stmt hit/all':>16s} {'stmt%':>7s}")
    bk = aggregate(hits, bucket)
    for name in BUCKETS:
        fh, fa, sh, sa = bk[name]
        if not fa and not sa:
            continue
        add(f"{name:17s} {fh:7d}/{fa:<6d} {pct(fh, fa):6.2f}%  {sh:8d}/{sa:<7d} {pct(sh, sa):6.2f}%")

    pf = aggregate(hits, lambda p: p)
    files = sorted((p for p in pf if bucket(p) in ("app", "lib")),
                   key=lambda p: (pct(pf[p][0], pf[p][1]), pct(pf[p][2], pf[p][3]), p))
    add("")
    add("== per file (app/ + lib/), worst function coverage first ==")
    for p in files:
        fh, fa, sh, sa = pf[p]
        add(f"{p:22s} fn {fh:4d}/{fa:<4d} {pct(fh, fa):6.2f}%   stmt {sh:5d}/{sa:<5d} {pct(sh, sa):6.2f}%")

    # self-check: repo .ta files the run never instrumented at all
    seen = {p for p, _l, _n in hits}
    silent = []
    for top in ("app", "lib", "test"):
        base = REPO / top
        if not base.is_dir():
            continue
        for f in sorted(base.rglob("*.ta")):
            rel = str(f.relative_to(REPO))
            if rel not in seen:
                silent.append(rel)
    add("")
    add(f"== repo .ta files with no coverage rows at all: {len(silent)} ==")
    for rel in silent:
        add(f"  {rel}")
    add("  (lib/*.ta are C-module declarations: no TA code, so no rows — expected)")

    add("")
    add("== per position (HIT/MISS) ==")
    for (path, line, name) in sorted(hits, key=row_key):
        count = hits[(path, line, name)]
        add(f"{'HIT ' if count else 'MISS'} {count:>8d}  {path}:{line} {name}")

    report_path.parent.mkdir(parents=True, exist_ok=True)
    report_path.write_text("\n".join(lines) + "\n")

    misses = [f"{path}:{line} {name}" for (path, line, name), c in sorted(hits.items(), key=lambda kv: row_key(kv[0])) if c == 0]
    misses_path.parent.mkdir(parents=True, exist_ok=True)
    misses_path.write_text("\n".join(misses) + ("\n" if misses else ""))

    # stdout summary (what `make coverage-ta` prints)
    print(f"TA coverage: {len(maps)} image(s) ({n_ran} ran), {n_dumps} dump(s), "
          f"{len(hits)} merged position(s)")
    for name in BUCKETS:
        fh, fa, sh, sa = bk[name]
        if not fa and not sa:
            continue
        print(f"  {name:17s} fn {fh:5d}/{fa:<5d} {pct(fh, fa):6.2f}%   "
              f"stmt {sh:6d}/{sa:<6d} {pct(sh, sa):6.2f}%")
        worst = (f"  worst app/ file: {files[0]} fn "
             f"{pct(pf[files[0]][0], pf[files[0]][1]):.2f}%") if files else ""
    print(worst)
    print(f"  report: {report_path}")
    print(f"  misses: {misses_path} ({len(misses)} line(s))")

    # optional gate: COV_TA_MIN = minimum app/ function coverage percentage
    gate = os.environ.get("COV_TA_MIN", "").strip()
    fh, fa = bk["app"][0], bk["app"][1]
    got = pct(fh, fa)
    if gate:
        try:
            want = float(gate)
        except ValueError:
            die(f"COV_TA_MIN={gate!r} is not a number (percent, e.g. COV_TA_MIN=95)")
        if got < want:
            print(f"GATE FAIL: COV_TA_MIN={want:g}% but app/ function coverage is "
                  f"{got:.2f}% ({fh}/{fa})", file=sys.stderr)
            raise SystemExit(1)
        print(f"GATE PASS: COV_TA_MIN={want:g}% <= app/ function coverage {got:.2f}% ({fh}/{fa})")
    else:
        print(f"gate: COV_TA_MIN unset ⇒ report only (app/ function coverage {got:.2f}%)")


if __name__ == "__main__":
    main()