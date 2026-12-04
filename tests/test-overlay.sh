#!/usr/bin/env bash
# tests/test-overlay.sh — --work overlay: the patch made after the session
# (lib/overlay-diff.sh) and the summary on the host (sbx_overlay_report).
#
# In production overlay-diff.sh runs in a network-less helper container with
# the workdir (lower) and the overlay view (merged) mounted; here it runs on
# the host against two plain directories. MERGED is agent-controlled: nothing
# from it may configure git, and .git must never be in the patch.
# Run: bash tests/test-overlay.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

L="$T_TMP/lower"; M="$T_TMP/merged"; P="$T_TMP/changes.patch"
mkdir -p "$L/.git" "$L/src" "$L/gone"
echo ref        > "$L/.git/HEAD"
echo keep       > "$L/src/keep.txt"
echo old        > "$L/src/mod.txt"
echo bye        > "$L/gone/x.txt"
echo 'build/'   > "$L/.gitignore"
echo tracked    > "$L/ignored-later.txt"
cp -a "$L" "$M"

# The agent's changes:
echo new        > "$M/src/mod.txt"
echo added      > "$M/src/with space.txt"
rm -r "$M/gone"
printf '\x00\x01bin' > "$M/blob.bin"
printf '#!/bin/sh\n' > "$M/run.sh"; chmod +x "$M/run.sh"
ln -s src/keep.txt "$M/link"
echo 'export X=1' > "$M/.envrc"
mkdir -p "$M/build";  echo out > "$M/build/artifact"          # ignored
echo changed    > "$M/ignored-later.txt"
printf 'build/\nignored-later.txt\n' > "$M/.gitignore"         # ignore a tracked file
echo planted    > "$M/.git/HEAD"                               # .git never included
mkdir -p "$M/.git/hooks"; printf '#!/bin/sh\n' > "$M/.git/hooks/pre-commit"
MARK="$T_TMP/fsmonitor-ran"
printf '[core]\n\tfsmonitor = "touch %s"\n' "$MARK" > "$M/.git/config"

gen() { bash "$T_REPO/lib/overlay-diff.sh" "$L" "$M" "$P"; }
assert_ok "patch is made" gen
pf="$(cat "$P" 2>/dev/null)"

files="$(git apply --numstat "$P" 2>/dev/null | cut -f3)"
assert_match    "changed file included"           '(^|'$'\n'')src/mod\.txt($|'$'\n'')' "$files"
assert_match    "new file with a space included"  'src/with space\.txt' "$files"
assert_match    "deleted file included"           'gone/x\.txt' "$files"
assert_match    "binary file included"            'blob\.bin' "$files"
assert_match    "symlink included"                '(^|'$'\n'')link($|'$'\n'')' "$files"
assert_no_match "nothing from .git"               '(^|/)\.git/' "$files"
assert_no_match "ignored file not included"       'build/artifact' "$files"
assert_match    "tracked file stays tracked even if merged ignores it" 'ignored-later\.txt' "$files"
assert_match    "binary as a git binary patch"    'GIT binary patch' "$pf"
if [[ -e "$MARK" ]]; then bad "merged/.git/config is not run" "fsmonitor ran"; else ok "merged/.git/config is not run"; fi

# Round trip: the patch on a copy of lower gives merged (minus .git, ignored).
A="$T_TMP/apply"; cp -a "$L" "$A"
assert_ok "git apply on a copy of lower" git -C "$A" apply "$P"
assert_eq "round trip gives merged" "" "$(diff -r --no-dereference -x .git -x build "$A" "$M" 2>&1)"

# Nested repositories, also without a commit (git add would fail on them:
# "does not have a commit checked out"): left out, the rest still in the
# patch. In lower (the user's own) and in merged (the agent's).
rm -rf "$M"; cp -a "$L" "$M"
mkdir -p "$L/old/.git" "$M/old/.git" "$M/new/.git" "$M/new/deep/.git"
echo 'ref: refs/heads/main' | tee "$L/old/.git/HEAD" "$M/old/.git/HEAD" "$M/new/.git/HEAD" "$M/new/deep/.git/HEAD" >/dev/null
mkdir -p "$M"/{old,new,new/deep}/.git/{objects,refs}
echo in-repo > "$M/new/file.txt"
echo outside > "$M/src/mod.txt"
rm -f "$P"
assert_ok "nested repos without a commit: patch is made" gen
files="$(git apply --numstat "$P" 2>/dev/null | cut -f3)"
assert_match    "nested repos: the rest is in the patch" 'src/mod\.txt' "$files"
assert_no_match "nested repos: left out"                 '(^|'$'\n'')(old|new)/' "$files"
rm -rf "$L/old"

# No changes: empty patch.
rm -rf "$M"; cp -a "$L" "$M"
assert_ok "no changes: runs" gen
assert_eq "no changes: empty patch" 0 "$(stat -c %s "$P")"

# ----------------------------------------------------- summary on the host
# Files that run on the host (direnv, make, npm, IDE, agent config ...),
# executable files and symlinks are flagged for review.
rm -rf "$M"; cp -a "$L" "$M"
echo 'export X=1' > "$M/.envrc"
mkdir -p "$M/.vscode"; echo '{}' > "$M/.vscode/tasks.json"
echo '{}' > "$M/sub-package.json"                                # not package.json
mkdir -p "$M/web"; echo '{}' > "$M/web/package.json"
printf '#!/bin/sh\n' > "$M/run.sh"; chmod +x "$M/run.sh"
ln -s /etc/passwd "$M/link"
echo plain > "$M/notes.txt"
# An agent-chosen file name with terminal sequences (here: erase the line
# above) must not be able to hide a flag in the report.
mkdir -p "$M/.vscode"; printf '{}' > "$M/.vscode/x"$'\e'"[1A"$'\e'"[2K.json"
gen
source "$T_REPO/lib/sandbox.sh"
set +e
rep="$(sbx_overlay_report "$P" /some/workdir 2>&1)"
assert_match    "report: .envrc flagged"          '! \.envrc' "$rep"
assert_match    "report: .vscode flagged"         '! \.vscode/tasks\.json' "$rep"
assert_match    "report: package.json in a subdirectory flagged" '! web/package\.json' "$rep"
assert_no_match "report: sub-package.json not flagged" '! sub-package\.json' "$rep"
assert_match    "report: executable file flagged" '! run\.sh \(executable\)' "$rep"
assert_match    "report: symlink flagged"         '! link \(symlink\)' "$rep"
assert_no_match "report: plain file not flagged"  '! notes\.txt' "$rep"
assert_match    "report: stat"                    'notes\.txt' "$rep"
assert_no_match "report: no raw escape characters" $'\e' "$rep"
assert_match    "report: the escape name flagged visibly" '! \.vscode/x\?\[1A\?\[2K\.json' "$rep"
assert_match    "report: read command, control characters shown" "read: +less -\+R $P" "$rep"
assert_match    "report: apply command"           "git -C /some/workdir apply $P" "$rep"

t_summary
