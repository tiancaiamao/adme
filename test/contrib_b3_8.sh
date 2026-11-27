#!/bin/sh
# test/contrib_b3_8.sh — B3-8 contrib scripts with fake CLI/ai/pbcopy shims.
#
# The shims are REAL command-line programs on PATH: the scripts under test are
# called with NO arguments (env inherited from this shell), exactly like a
# `[keys.normal] run = ...` binding. Assertions compare BYTES (cmp), the
# requested 9p paths, the `ai send --id` arguments and the captured clipboard —
# not just the exit status.
#
# Cases:
#   1. ai-send: focus row with an EMPTY path ("0  1 1") -> wid 0, selection sent
#   2. ai-send: focus row with a path containing SPACES and a dirty mark -> wid 7
#   3. ai-send: focus row NOT first, empty path -> wid 2
#   4. adme-copy: no args, selection bytes (incl. trailing newline) -> clipboard
#   5. adme-copy: explicit --sock/--cli -> same bytes, sock exported to the CLI
#   6. adme-copy: empty selection -> clear error, clipboard untouched
set -u
cd "$(dirname "$0")/.." || exit 1

fail=0
ok() { printf 'PASS %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; fail=1; }
check() { if [ "$1" -eq 0 ]; then ok "$2"; else bad "$2"; fi; }

bash -n contrib/adme-ai-send && ok 'bash -n contrib/adme-ai-send' || bad 'bash -n contrib/adme-ai-send'
bash -n contrib/adme-copy && ok 'bash -n contrib/adme-copy' || bad 'bash -n contrib/adme-copy'

d=$(mktemp -d /tmp/adme-b3-8-contrib.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
mkdir -p "$d/bin" "$d/home/.adme/bindings"

# ---- fake adme CLI: serves /index + /<wid>/xdata, logs every path ----------
cat > "$d/bin/adme" <<'SH'
#!/bin/sh
printf '%s\n' "${ADME_9P_PATH:-UNSET}" >> "$ADME_TEST_ENVLOG"
printf '%s\n' "$*" >> "$ADME_TEST_CALLS"
if [ "$1" = "-9p" ] && [ "$2" = "read" ]; then
  case "$3" in
    /index) cat "$ADME_TEST_INDEX" ;;
    /[0-9]*/xdata)
      wid=${3#/}; wid=${wid%/xdata}
      if [ -f "$ADME_TEST_XDATA.$wid" ]; then cat "$ADME_TEST_XDATA.$wid"
      else cat "$ADME_TEST_XDATA"; fi ;;
    *) exit 1 ;;
  esac
elif [ "$1" = "-9p" ] && [ "$2" = "write" ]; then
  msg=$(cat)
  printf '%s %s\n' "$*" "$msg" >> "$ADME_TEST_CTL"
else
  exit 1
fi
SH
chmod +x "$d/bin/adme"

# ---- fake ai: capture argv + stdin bytes ----------------------------------
cat > "$d/bin/ai" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$ADME_TEST_AI_ARGS"
n=$(wc -l < "$ADME_TEST_AI_ARGS" | tr -d ' ')
cat > "$ADME_TEST_SENT.$n"
printf 'reply\n'
SH
chmod +x "$d/bin/ai"

# ---- fake pbcopy: capture stdin bytes verbatim -----------------------------
cat > "$d/bin/pbcopy" <<'SH'
#!/bin/sh
cat > "$ADME_TEST_CLIP"
SH
chmod +x "$d/bin/pbcopy"

export PATH="$d/bin:$PATH"
export HOME="$d/home"
export ADME_TEST_ENVLOG="$d/envlog" ADME_TEST_CALLS="$d/calls" ADME_TEST_CTL="$d/ctl"
export ADME_TEST_AI_ARGS="$d/ai_args" ADME_TEST_SENT="$d/sent"
export ADME_TEST_CLIP="$d/clip" ADME_TEST_INDEX="$d/index" ADME_TEST_XDATA="$d/xdata"

# binding keyed by the flattened socket path (tmp_fake.sock)
printf '{"ai_id":"A1","ai_name":"Bot"}\n' > "$HOME/.adme/bindings/tmp_fake.sock"
SOCK=/tmp/fake.sock
export ADME_9P_PATH="$SOCK" ADME_CLI_CMD="$d/bin/adme"

# ---- 1: empty-path focus row (the SPC a i bug) -----------------------------
printf '0  1 1\n1 +output 0 0\n' > "$d/index"
printf 'selection from empty-path window\n' > "$d/xdata"
out=$(sh contrib/adme-ai-send 2>&1)
check $? '1: ai-send with empty-path focus row exits 0'
printf 'PASS 1: stderr=%s\n' "$out"
grep -qxF -- '-9p read /0/xdata' "$d/calls" \
  && ok '1: ai-send read /0/xdata (focus wid from the empty-path row)' \
  || bad "1: wrong xdata path: $(cat "$d/calls")"
cmp -s "$d/sent.1" "$d/xdata" \
  && ok '1: ai received the exact selection bytes' \
  || bad '1: selection bytes sent to ai differ'
grep -q -- '--id A1' "$d/ai_args" && ok '1: ai send used the bound id' || bad '1: ai args missing --id A1'
grep -q 'Sent to AI: Bot' "$d/ctl" && ok '1: status written to /ctl' || bad '1: /ctl status missing'

# ---- 2: focus row with spaces in the path + dirty mark --------------------
: > "$d/calls"; : > "$d/ctl"
printf '1 my file.txt  1 0\n7 my other file.txt  1 1\n' > "$d/index"
printf 'spaced path selection\n' > "$d/xdata.7"
out=$(sh contrib/adme-ai-send 2>&1)
check $? '2: ai-send with spaced-path focus row exits 0'
grep -qxF -- '-9p read /7/xdata' "$d/calls" \
  && ok '2: ai-send read /7/xdata (path with spaces + dirty)' \
  || bad "2: wrong xdata path: $(cat "$d/calls")"
cmp -s "$d/sent.2" "$d/xdata.7" && ok '2: spaced-path selection bytes exact' || bad '2: spaced-path selection differs'

# ---- 3: focus row is not the first row ------------------------------------
: > "$d/calls"
printf '1 first.txt 0 0\n2  1 1\n' > "$d/index"
printf 'second row focus\n' > "$d/xdata.2"
out=$(sh contrib/adme-ai-send 2>&1)
check $? '3: ai-send with non-first focus row exits 0'
grep -qxF -- '-9p read /2/xdata' "$d/calls" \
  && ok '3: ai-send read /2/xdata' \
  || bad "3: wrong xdata path: $(cat "$d/calls")"
cmp -s "$d/sent.3" "$d/xdata.2" && ok '3: non-first-row selection bytes exact' || bad '3: non-first-row selection differs'

# ---- 4: adme-copy with no args, byte-exact clipboard ----------------------
: > "$d/calls"
printf '1 file 0 0\n0  1 1\n' > "$d/index"
printf 'caf\303\251 line\n\nTAIL' > "$d/xdata.0"
out=$(sh contrib/adme-copy 2>&1)
check $? '4: adme-copy with no args exits 0'
cmp -s "$d/clip" "$d/xdata.0" \
  && ok '4: clipboard bytes equal xdata (UTF-8 / blank line / no trailing NL)' \
  || bad "4: clipboard differs: $(od -An -tx1 "$d/clip" | tr -d '\n')"
grep -qxF -- '-9p read /0/xdata' "$d/calls" && ok '4: read the focus window xdata' || bad '4: no focus xdata read'

# ---- 5: adme-copy explicit flags ------------------------------------------
: > "$d/calls"; : > "$d/envlog"
printf 'abc\n' > "$d/xdata.0"
out=$(sh contrib/adme-copy --sock /other/path.sock --cli "$d/bin/adme" 2>&1)
check $? '5: adme-copy with explicit flags exits 0'
cmp -s "$d/clip" "$d/xdata.0" && ok '5: explicit-flag clipboard bytes exact' || bad '5: explicit-flag clipboard differs'
grep -qxF '/other/path.sock' "$d/envlog" && ok '5: --sock exported to the CLI env' || bad '5: --sock not exported'

# ---- 6: adme-copy empty selection -----------------------------------------
: > "$d/xdata.0"
printf 'SENTINEL' > "$d/clip"
out=$(sh contrib/adme-copy 2>&1)
[ $? -ne 0 ] && ok '6: empty selection is an error' || bad '6: empty selection exited 0'
printf '%s\n' "$out" | grep -q 'no text selected' \
  && ok '6: empty selection has a clear message' \
  || bad "6: unclear error: $out"
[ "$(cat "$d/clip")" = SENTINEL ] && ok '6: clipboard untouched on empty selection' || bad '6: clipboard was overwritten'

if [ "$fail" -eq 0 ]; then
  echo "ALL PASS: test/contrib_b3_8.sh"
else
  echo "FAILURES: test/contrib_b3_8.sh"
  exit 1
fi