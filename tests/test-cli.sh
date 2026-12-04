#!/usr/bin/env bash
# tests/test-cli.sh — the CLI's surface: harrbjorn's subcommands and the
# usecases' contract, the help text and completion.
#
# The options sbx_parse_args accepts are the source of truth: each one must
# be in the help text, in completion and in README's flag table.
# Run: bash tests/test-cli.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$T_REPO/tests/main-harness.sh"

HB_CLI="$T_REPO/harrbjorn"

# ------------------------------------------------------------- subcommands
for a in "" help -h --help; do
  out="$(bash "$HB_CLI" $a 2>&1)"; rc=$?
  assert_eq    "harrbjorn ${a:-(none)}: exit 0"      0 "$rc"
  assert_match "harrbjorn ${a:-(none)}: lists the usecases" 'harrbjorn code.*'$'\n''.*harrbjorn security' "$out"
done
out="$(bash "$HB_CLI" bogus 2>&1)"; rc=$?
assert_ne    "harrbjorn bogus: refused"              0 "$rc"
assert_match "harrbjorn bogus: says so"              'unknown subcommand: bogus' "$out"

# A symlink in PATH is how README installs it: the repo is found through it.
mkdir -p "$T_TMP/linkbin"; ln -s "$HB_CLI" "$T_TMP/linkbin/harrbjorn"
out="$("$T_TMP/linkbin/harrbjorn" code -h 2>&1)"; rc=$?
assert_eq    "symlinked harrbjorn: exit 0"           0 "$rc"
assert_match "symlinked harrbjorn: the help text"    'usage: harrbjorn code' "$out"

# ------------------------------------------------------- the usecases' contract
# Through the CLI (a copy in the harness repo, fake podman): each usecase's
# image, names and presets. SBX_PIDS for security is a preset only: the
# environment and .env win over it.
cp "$HB_CLI" "$HR/harrbjorn"
run_cli() {
  rm -rf "$PLOG" "$PLOG".env-* "$PLOG".secret-* "$PLOG.config"
  : > "$PLOG"
  MAIN_ERR="$(cd "$HH/proj" && HOME="$HH" PATH="$HB:$PATH" PODMAN="$HB/podman" FAKE_PODMAN_LOG="$PLOG" \
    SBX_RUNTIME=crun "$HR/harrbjorn" "$@" 2>&1 >"$T_TMP/main.out")"
  MAIN_RC=$?
  MAIN_OUT="$(cat "$T_TMP/main.out")"
}
pentest_run() { run_args "$1" 'sbx-pentest-[0-9]+-[0-9]+'; }

run_cli code true
sandbox_run SR
assert_eq    "code: exit 0"                          0 "$MAIN_RC"
assert_tail  "code: the code image"                  SR harrbjorn/code:latest true
assert_opt   "code: pids 1024"                       SR --pids-limit 1024
run_cli security true
pentest_run SR
assert_eq    "security: exit 0"                      0 "$MAIN_RC"
assert_tail  "security: the pentest image"           SR harrbjorn/pentest:latest true
assert_opt   "security: pids 2048 (scanners fork many threads)" SR --pids-limit 2048
assert_opt   "security: its own sessions"            SR -v "$HR/\.sandbox/agent-home/pentest/.*:/home/agent:z"
SBX_PIDS=512 run_cli security true
pentest_run SR
assert_opt   "security: the environment wins over the preset" SR --pids-limit 512
echo SBX_PIDS=4096 > "$HR/.env"
run_cli security true
pentest_run SR
assert_opt   "security: .env wins over the preset"   SR --pids-limit 4096
cp "$T_REPO/.env.example" "$HR/.env"
run_cli security true
pentest_run SR
assert_opt   "security: .env.example keeps the preset" SR --pids-limit 2048
rm -f "$HR/.env"
# A .git the agent creates in the host's files: code warns, security
# renames it (sbx_new_git).
FAKE_PODMAN_SANDBOX_DO="mkdir -p '$HH/proj/new/.git'" run_cli code --work rw true
assert_match "code: a new .git is a warning"         "warn: git: the agent created .git entries" "$MAIN_ERR"
if [[ -d "$HH/proj/new/.git" ]]; then ok "code: a new .git is kept"; else bad "code: a new .git is kept" "gone"; fi
rm -rf "$HH/proj/new"
FAKE_PODMAN_SANDBOX_DO="mkdir -p '$HH/proj/new/.git'" run_cli security --work rw true
assert_match "security: a new .git is renamed"       '>> git: .*renamed' "$MAIN_ERR"
if compgen -G "$HH/proj/new/.git.harrbjorn-pentest-*" >/dev/null && [[ ! -e "$HH/proj/new/.git" ]]; then ok "security: git no longer finds it"; else bad "security: git no longer finds it" "$(ls -a "$HH/proj/new")"; fi
rm -rf "$HH/proj/new"
# Each usecase extends its own image: SBX_SECURITY_EXTEND_IMAGE the pentest
# image (security), SBX_CODE_EXTEND_IMAGE the code image; neither reaches
# the other.
LY="$T_TMP/layer"; mkdir -p "$LY"; printf 'ARG BASE\nFROM ${BASE}\n' > "$LY/Dockerfile"
SBX_SECURITY_EXTEND_IMAGE="$LY" run_cli security true
pentest_run SR
find_call B build -t 'harrbjorn/pentest-extended:latest'
assert_opt   "security: its layer on the pentest image" B --build-arg 'BASE=harrbjorn/pentest:latest'
assert_tail  "security: runs its layer"              SR harrbjorn/pentest-extended:latest true
SBX_SECURITY_EXTEND_IMAGE="$LY" run_cli code true
sandbox_run SR
assert_tail  "code: not the security layer"          SR harrbjorn/code:latest true
SBX_CODE_EXTEND_IMAGE="$LY" run_cli security true
pentest_run SR
assert_tail  "security: not the code layer"          SR harrbjorn/pentest:latest true
# Each usecase can have its own model in .env: SBX_CODE_MODEL_* for code,
# SBX_SECURITY_MODEL_* for security; neither reaches the other.
cat > "$HR/.env" <<'ENV'
SBX_CODE_MODEL_BASE_URL=https://llm-code.example.net/v1
SBX_CODE_MODEL=coder
SBX_SECURITY_MODEL_BASE_URL=https://llm-sec.example.net/v1
SBX_SECURITY_MODEL=pentester
ENV
FAKE_PODMAN_ENV_KEYS=SBX_MODEL run_cli code true
assert_eq    "code: its own model"                   coder "$(cat "$PLOG.env-SBX_MODEL" 2>/dev/null)"
FAKE_PODMAN_ENV_KEYS=SBX_MODEL run_cli security true
assert_eq    "security: its own model"               pentester "$(cat "$PLOG.env-SBX_MODEL" 2>/dev/null)"
# The same server with another model, as README shows it: the shared
# values repeated by reference.
cat > "$HR/.env" <<'ENV'
SBX_MODEL_BASE_URL=https://llm.example.net/v1
SBX_MODEL_API_KEY=sk-shared
SBX_MODEL=coder
SBX_SECURITY_MODEL_BASE_URL=$SBX_MODEL_BASE_URL
SBX_SECURITY_MODEL_API_KEY=$SBX_MODEL_API_KEY
SBX_SECURITY_MODEL=pentester
ENV
FAKE_PODMAN_ENV_KEYS="SBX_MODEL SBX_MODEL_BASE_URL SBX_MODEL_API_KEY" run_cli security true
assert_eq    "security, same server: its model"      pentester "$(cat "$PLOG.env-SBX_MODEL" 2>/dev/null)"
assert_eq    "security, same server: the shared URL" https://llm.example.net/v1 "$(cat "$PLOG.env-SBX_MODEL_BASE_URL" 2>/dev/null)"
assert_eq    "security, same server: the shared key" sk-shared "$(cat "$PLOG.env-SBX_MODEL_API_KEY" 2>/dev/null)"
rm -f "$HR/.env"

# ---------------------------------------------------------------- help text
# opts — the options sbx_parse_args accepts, one per line (--resume=ID as
# --resume, -h|--help as two).
opts() {
  sed -n '/^sbx_parse_args() {/,/^  esac/p' "$T_REPO/lib/main.sh" \
    | grep -oE '^ +(-[a-z]|--[a-z-]+)(\|(-[a-z]|--[a-z-]+))*(=\*)?\)' \
    | tr -d ' )' | sed 's/=\*$//' | tr '|' '\n' | sort -u
}
assert_match "the parser's options are found"        '--net' "$(opts)"
for u in code security; do
  out="$(bash "$HB_CLI" "$u" -h 2>&1)"; rc=$?
  assert_eq       "$u -h: exit 0"                    0 "$rc"
  assert_match    "$u -h: usage line"                "^usage: harrbjorn $u " "$out"
  assert_no_match "$u -h: no code leaks"             'set -euo|sbx_main|\$\{' "$out"
  assert_le="$(wc -l <<< "$out")"
  if (( assert_le <= 40 )); then ok "$u -h: short ($assert_le lines)"; else bad "$u -h: short" "$assert_le lines"; fi
  while IFS= read -r f; do
    assert_match  "$u -h names $f"                   "(^|[[ ,])$f([][ =,]|$)" "$out"
  done < <(opts)
  for e in @all host:PORT @name @path; do
    assert_match  "$u -h names --net $e"             "$e" "$out"
  done
  for m in overlay ro rw rw+git none; do
    assert_match  "$u -h names --work $m"            "(^|[^a-z+])${m//+/\\+}([^a-z+]|$)" "$out"
  done
  assert_match    "$u -h: examples"                  "harrbjorn $u .*"$'\n'".*harrbjorn $u " "$out"
done
out="$(bash "$HB_CLI" code --bogus 2>&1)"; rc=$?
assert_ne    "code --bogus: refused"                 0 "$rc"
assert_match "code --bogus: points at the help"      'unknown option: --bogus.*'$'\n''.*harrbjorn code -h' "$out"

# Every option is in README's flag table (-h/--help aside).
readme_flags="$(sed -n '/^| Flag | Effect |$/,/^$/p' "$T_REPO/README.md")"
while IFS= read -r f; do
  [[ "$f" == -h || "$f" == --help ]] && continue
  if grep -qE "^\| \`$f[] =[\`]" <<< "$readme_flags"; then ok "README's flag table has $f"
  else bad "README's flag table has $f" "no row for $f"; fi
done < <(opts)

# ---------------------------------------------------------------- completion
comp="$(bash "$HB_CLI" completion)"
assert_match "completion: the subcommands"           '"code security help completion"' "$comp"
while IFS= read -r f; do
  assert_match "completion has $f"                   "(^|[\" ])$f( |\")" "$comp"
done < <(opts)

# ------------------------------------------------------------ removed things
# Open egress is --net @all; the CLI never sets SBX_OPEN_NETWORK. The
# removed flags (-a/-f/-H, --overlay, --git-rw, --no-default-allowlist)
# appear nowhere a user reads.
assert_no_match "harrbjorn does not set SBX_OPEN_NETWORK" 'SBX_OPEN_NETWORK' "$(grep -v '^ *#' "$HB_CLI")"
removed='(--overlay|--git-rw|--no-default-allowlist)([^-a-z]|$)|harrbjorn (code|security)[^'$'\n'']* -[afH] |\[-[afH] |`-[afH]`|allowlist\.[a-z]+\.default'
for u in code security; do
  assert_no_match "$u -h: no removed flags"          "$removed" "$(bash "$HB_CLI" "$u" -h 2>&1)"
done
for f in harrbjorn README.md .env.example; do
  assert_no_match "$f: no removed flags"             "$removed" "$(cat "$T_REPO/$f")"
done
# Renamed settings: the old names appear nowhere a user reads.
for f in README.md .env.example CLAUDE.md; do
  assert_no_match "$f: no old setting names"         'SBX_EXTEND_(CODE|SECURITY)_IMAGE' "$(cat "$T_REPO/$f")"
done

t_summary
