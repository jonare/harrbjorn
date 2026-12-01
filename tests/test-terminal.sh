#!/usr/bin/env bash
# tests/test-terminal.sh — what harrbjorn writes to the terminal after the
# sandbox: the terminal state the sandbox's output left behind is reset and
# queued input is dropped (sbx_term_restore), and agent-chosen names in the
# overlay report and the /out listing reach the terminal without control
# characters, whatever the host's git config and locale.
# Run: bash tests/test-terminal.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

C1=$'\xc2\x9b'   # U+009B (CSI in its 8-bit form), UTF-8 encoded
# assert_no_bytes LABEL NEEDLE HAYSTACK — byte-wise, independent of locale.
assert_no_bytes() {
  if [[ "$3" == *"$2"* ]]; then bad "$1" "$(printf '%q' "$3")"; else ok "$1"; fi
}

# ------------------------------------------------ names in the overlay report
L="$T_TMP/lower"; M="$T_TMP/merged"; P="$T_TMP/changes.patch"
mkdir -p "$L"; echo a > "$L/README"; cp -a "$L" "$M"
echo x > "$M/notes${C1}1m.txt"
mkdir -p "$M/.vscode"; echo '{}' > "$M/.vscode/t${C1}1m.json"
bash "$T_REPO/lib/overlay-diff.sh" "$L" "$M" "$P"
source "$T_REPO/lib/sandbox.sh"
set +e

# git's own quoting is not relied on: with core.quotePath=false it prints
# such names raw.
rep="$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.quotePath GIT_CONFIG_VALUE_0=false \
       sbx_overlay_report "$P" /w 2>&1)"
assert_no_bytes "report: no raw C1 with core.quotePath=false"  "$C1" "$rep"
assert_match    "report: the stat line is still there"         'notes\?1m\.txt' "$rep"
rep="$(export LC_ALL=C; sbx_overlay_report "$P" /w 2>&1)"
assert_no_bytes "report: no raw C1 under LC_ALL=C"              "$C1" "$rep"
assert_match    "report: the C1 name flagged visibly"           '! \.vscode/t\?1m\.json' "$rep"

# sbx_visible works in C; the caller's locale is back afterwards.
assert_eq "visible: the caller's locale is kept" 1 \
  "$(export LC_ALL=C.UTF-8; sbx_visible x >/dev/null; s=$'\u00e6'; echo "${#s}")"

# ----------------------------------------------------------- the /out listing
O="$T_TMP/out"; mkdir -p "$O"; echo x > "$O/r${C1}1m.txt"; echo x > "$O/plain.txt"
lst="$(export LC_ALL=C; sbx_out_finish "$O" 2>&1)"
assert_no_bytes "out: no raw C1 under LC_ALL=C"                 "$C1" "$lst"
assert_match    "out: the C1 name listed visibly"               'r\?1m\.txt' "$lst"
lst="$(sbx_out_finish "$O" 2>&1)"
assert_no_bytes "out: no raw C1 in the default locale"          "$C1" "$lst"
assert_match    "out: plain names unchanged"                    'plain\.txt' "$lst"
assert_no_match "out: no raw escape"                            $'\e' \
  "$(d="$T_TMP/o2"; mkdir -p "$d"; echo x > "$d/e"$'\e'"[1m"; sbx_out_finish "$d" 2>&1)"

# ------------------------------------------------------------ sbx_term_restore
# pty_run CMD... — run CMD in a pseudo-terminal and print what it wrote. Once
# it has printed "ready", a line is typed into the terminal: input still
# queued when the next program reads.
pty_run() {
  python3 -I -c '
import os, pty, select, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[1], sys.argv[1:])
out, sent = b"", False
while True:
    r, _, _ = select.select([fd], [], [], 5)
    if not r:
        break
    try:
        b = os.read(fd, 4096)
    except OSError:
        break
    if not b:
        break
    out += b
    if not sent and b"ready" in out:
        os.write(fd, b"typed-ahead\n"); sent = True
os.waitpid(pid, 0)
sys.stdout.buffer.write(out)
' "$@"
}
# In the terminal: queued input before, sbx_term_restore, then what a
# reader (the shell, after harrbjorn) gets.
out="$(pty_run bash -c '
  source "$1/lib/sandbox.sh"; set +e
  printf ready; sleep 0.3
  sbx_term_restore
  IFS= read -r -t 0.5 x; printf "got:[%s]" "$x"' _ "$T_REPO")"
assert_match "restore: queued input is dropped"          'got:\[\]' "$out"
if [[ "$out" == *$'\e7\e[?1049l\e[!p'* ]]; then ok "restore: alternate screen left, soft reset (DECSTR)"
else bad "restore: alternate screen left, soft reset (DECSTR)" "$(printf '%q' "$out")"; fi
if [[ "$out" == *$'\e]777;container;pop;;\a'* ]]; then ok "restore: container context cleared"
else bad "restore: container context cleared" "$(printf '%q' "$out")"; fi
# The same reader without sbx_term_restore gets the queued line.
out="$(pty_run bash -c 'printf ready; sleep 0.3; IFS= read -r -t 0.5 x; printf "got:[%s]" "$x"')"
assert_match "restore: (without it, the input is queued)" 'got:\[typed-ahead\]' "$out"
# Not a terminal: writes nothing.
out="$(bash -c 'source "$1/lib/sandbox.sh"; sbx_term_restore' _ "$T_REPO" </dev/null 2>&1)"
assert_eq    "restore: nothing without a terminal"        "" "$out"

t_summary
