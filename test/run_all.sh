#!/bin/sh
# test/run_all.sh — the delivery suite runner (task B3: groups + known-red
# baseline). Normally you do not call this directly: `make test` runs every
# group, `make test_<group>` runs one — no env-var knowledge needed.
#
# Usage:
#   sh test/run_all.sh                # all groups (same as `make test`)
#   sh test/run_all.sh ta golden      # only the named groups
#
# Groups are an EXCLUSIVE partition (every case runs exactly once):
#   ta      test/*_test.ta minus the golden one
#   golden  test/screen_test.ta (compares against test/golden/*.txt)
#   tty     the ten real-pty scripts (readiness handshake: test/lib/pty_drive.py)
#   replay  test/replay/*.jsonl (plain mode)
#   bench   bench-1mb.jsonl --bench + test/bench_10mb.sh
#
# Known-red baseline (test/known_red.txt) — an AUDITABLE list of case ids that
# are known to fail today, so `make test` can be a release gate without
# pretending the reds are green. Every case is still run with the SAME pass
# criterion (nothing is skipped, no assertion is relaxed):
#   PASS        -> counted
#   known red   -> run, reported as "KNOWN-RED <id>", not a failure
#   NEW RED     -> run, reported as "FAIL", rc=1 and named in the summary
# A baseline entry that passes this run is called out as INFO (probably fixed:
# delete the line). The summary always prints "known red N / new red M".
#
# Override the tinyactor CLI with TINYACTOR=/path/to/tinyactor (both shapes
# work: the CLI path or the toolchain tree root).
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT" || exit 1

TINYACTOR="${TINYACTOR:-$HOME/project/tinyactor/tinyactor}"
if [ ! -x "$TINYACTOR" ]; then
    echo "error: tinyactor not found or not executable: $TINYACTOR" >&2
    echo "hint:  TINYACTOR=/path/to/tinyactor sh test/run_all.sh $*" >&2
    exit 2
fi

ALL_GROUPS="ta golden tty replay bench"
if [ "$#" -eq 0 ]; then
    SELECTED="$ALL_GROUPS"
else
    SELECTED="$*"
fi
for g in $SELECTED; do
    ok=0
    for k in $ALL_GROUPS; do
        [ "$g" = "$k" ] && ok=1
    done
    if [ "$ok" -eq 0 ]; then
        echo "error: unknown group '$g' (known: $ALL_GROUPS)" >&2
        exit 2
    fi
done
selected() { for g in $SELECTED; do [ "$g" = "$1" ] && return 0; done; return 1; }

KNOWN_RED_FILE=test/known_red.txt
KNOWN="$(awk '{ sub(/#.*/, ""); gsub(/^[ \t]+|[ \t]+$/, ""); if ($0 != "") print }' "$KNOWN_RED_FILE" 2>/dev/null)"
is_known() { printf '%s\n' "$KNOWN" | grep -qxF "$1"; }

RESULTS=""
record() { RESULTS="$RESULTS$1 $2
"; }

# ---- case runners --------------------------------------------------------
# .ta: exit 0 AND a bare PASS line (tinyactor harness convention: FAIL detail
# lines never hide behind a zero exit).
case_ta() { # $1 = path, $2 = case id
    out=$("$TINYACTOR" run "$1" 2>&1)
    st=$?
    printf '%s\n' "$out"
    if [ "$st" -ne 0 ]; then
        echo "FAIL $2 (exit $st)"
        record red "$2"
    elif ! printf '%s\n' "$out" | grep -q '^PASS$'; then
        echo "FAIL $2 (no PASS line)"
        record red "$2"
    else
        record pass "$2"
    fi
}

# .sh: exit 0 = PASS. Exit 77 = "an unverified part of this script could not
# run" (no pty etc.) and is reported as FAIL on purpose: an unverified part
# must never look green.
case_sh() { # $1 = script, $2 = case id
    if sh "$1"; then
        record pass "$2"
    else
        st=$?
        if [ "$st" -eq 77 ]; then
            echo "FAIL $2 (SKIP: unverified part did not run — see above)"
        else
            echo "FAIL $2 (exit $st)"
        fi
        record red "$2"
    fi
}

# ---- ta: every test/*_test.ta except the golden one ----------------------
if selected ta; then
    echo "== group ta: tinyactor unit tests (test/*_test.ta)"
    for t in test/*_test.ta; do
        [ -f "$t" ] || continue
        if [ "$t" = "test/screen_test.ta" ]; then
            continue    # golden group
        fi
        echo "== $t"
        case_ta "$t" "ta:$t"
    done
fi

# ---- golden: screen structure goldens (test/golden/*.txt) ----------------
if selected golden; then
    echo "== group golden: Screen goldens vs test/golden/*.txt"
    echo "== test/screen_test.ta"
    case_ta test/screen_test.ta "golden:test/screen_test.ta"
fi

# ---- tty: real-pty scripts (readiness handshake, no fixed sleeps) --------
if selected tty; then
    echo "== group tty: real-pty scripts"
    for s in tty_frame.sh tty_frame_full.sh tty_tab_frame.sh \
             frame_bytes_oracle.sh tty_u_after_open.sh term_restore.sh \
             tty_b4_pan.sh tty_m1_win.sh tty_m1_t1b.sh tty_m1_sel.sh \
             tty_m1_exec.sh tty_m1_pipe.sh; do
        echo "== test/$s"
        case_sh "test/$s" "tty:test/$s"
    done
fi

# ---- replay: record/replay fixtures in plain mode ------------------------
if selected replay; then
    echo "== group replay: fixtures (plain)"
    for f in test/replay/*.jsonl; do
        [ -f "$f" ] || continue
        echo "== $f"
        if ./scripts/adme --virtual --replay "$f"; then
            record pass "replay:$f"
        else
            echo "FAIL replay:$f (exit $?)"
            record red "replay:$f"
        fi
    done
fi

# ---- bench: the perf entries --------------------------------------------
if selected bench; then
    echo "== group bench"
    echo "== bench-1mb.jsonl --bench"
    if ./scripts/adme --virtual --replay test/replay/bench-1mb.jsonl --bench; then
        record pass "bench:bench-1mb.jsonl --bench"
    else
        echo "FAIL bench:bench-1mb.jsonl --bench"
        record red "bench:bench-1mb.jsonl --bench"
    fi
    echo "== test/bench_10mb.sh"
    case_sh test/bench_10mb.sh "bench:test/bench_10mb.sh"
fi

# ---- summary: known red / new red ---------------------------------------
n_pass=0
n_known=0
n_new=0
n_case=0
known_list=""
new_list=""
while read -r st id; do
    [ -n "${id:-}" ] || continue
    n_case=$((n_case + 1))
    if [ "$st" = "pass" ]; then
        n_pass=$((n_pass + 1))
        if is_known "$id"; then
            echo "INFO $id PASSED but is listed in $KNOWN_RED_FILE — delete that line"
        fi
    elif is_known "$id"; then
        n_known=$((n_known + 1))
        echo "KNOWN-RED $id ($KNOWN_RED_FILE)"
        known_list="$known_list$id
"
    else
        n_new=$((n_new + 1))
        new_list="$new_list$id
"
    fi
done <<EOF
$RESULTS
EOF

not_run=""
if [ -n "$KNOWN" ]; then
    while IFS= read -r k; do
        [ -n "$k" ] || continue
        if ! printf '%s\n' "$RESULTS" | grep -q " $k\$"; then
            not_run="$not_run$k
"
        fi
    done <<EOF
$KNOWN
EOF
fi

echo
if [ "$n_case" -eq 0 ]; then
    echo "error: no cases were run (groups: $SELECTED)" >&2
    exit 2
fi
echo "== summary: $n_case cases — PASS $n_pass, known red $n_known, new red $n_new"
echo "== baseline ($KNOWN_RED_FILE): known red $n_known / new red $n_new"
[ -n "$known_list" ] && printf '   known red: %s\n' "$(printf '%s' "$known_list" | tr '\n' ' ')"
if [ "$n_new" -gt 0 ]; then
    echo "   NEW RED (must be fixed or added to $KNOWN_RED_FILE with a reason):"
    printf '     %s\n' "$(printf '%s' "$new_list" | tr '\n' ' ')"
fi
[ -n "$not_run" ] && printf '   INFO baseline entries not run in this invocation: %s\n' "$(printf '%s' "$not_run" | tr '\n' ' ')"

if [ "$n_new" -gt 0 ]; then
    echo
    echo "SUITE RED: $n_new new failure(s) beyond the known-red baseline"
    exit 1
fi
echo
echo "ALL TESTS PASS except the $n_known known red(s) in $KNOWN_RED_FILE ($n_case cases)"
exit 0