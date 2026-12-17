#!/usr/bin/env bash
# tests/test-scope.sh — the agent's read-only scope file (lib/scope.sh,
# lib/scope.py) and the exclude-host / exclude-path directives of --net set
# files (lib/net.sh): collecting, validation, generation, the read-only
# mount of /etc/harrbjorn/scope.json (with the fake podman; the real mount
# needs podman, see test-cli-integration.sh) and fail-closed.
# Run: bash tests/test-scope.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$T_REPO/tests/main-harness.sh"

# Field FIELD of the JSON in $1, as compact JSON.
jf() { python3 -I -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))[sys.argv[2]], separators=(",",":")))' "$1" "$2"; }

SETS="$T_TMP/pentest"; mkdir -p "$SETS"        # outside the workdir
setf() { printf '%b' "$2" > "$SETS/$1"; echo "$SETS/$1"; }
sec() { MAIN_USECASE=pentest MAIN_COMMAND=security MAIN_CONTEXT=pentest MAIN_IMAGE=harrbjorn/pentest:latest run_main "$@"; }
SF="$PLOG.scope"

# ---------------------------------------------- directives in a set file
F="$(setf scope 'www.test.example.com  # target\n*.example.net\n# comment\nexclude-host *Partner*\nexclude-host login.example.com\nexclude-host *partner*\nexclude-path /api/tracking/collect\nexclude-path */client-log/**   # logs\n')"
sec --net "@$F" true
assert_eq "set file: exit 0" 0 "$MAIN_RC"
assert_eq "set file: version"          1 "$(jf "$SF" version)"
assert_eq "set file: hosts (directives are not hosts)" '["www.test.example.com","*.example.net"]' "$(jf "$SF" hosts)"
assert_eq "set file: excluded_hosts lowercased, deduplicated" '["*partner*","login.example.com"]' "$(jf "$SF" excluded_hosts)"
assert_eq "set file: excluded_paths"   '["/api/tracking/collect","*/client-log/**"]' "$(jf "$SF" excluded_paths)"
assert_eq "set file: only the contracted keys" '["excluded_hosts","excluded_paths","hosts","version"]' "$(python3 -I -c 'import json,sys; print(json.dumps(sorted(json.load(open(sys.argv[1]))),separators=(",",":")))' "$SF")"
assert_eq "file is read-only on the host" 444 "$(cat "$PLOG.scope-mode")"
sandbox_run SR
assert_opt "mounted read-only at the contracted path" SR -v '.*/scope-[a-z]+-[0-9]+-[0-9]+\.json:/etc/harrbjorn/scope\.json:ro,z'
assert_match "start line" '>> scope: 2 hosts, 2 excluded host patterns, 2 excluded paths \(from @' "$MAIN_OUT"
assert_eq "scope file removed after the session" "" "$(ls "$HR"/.sandbox/scope-*.json 2>/dev/null)"
# Directives open nothing: the proxy's allowlist has the hosts only.
AL="$(cat "$PLOG.config/allowlist.txt")"
assert_match    "allowlist has the hosts" 'www.test.example.com' "$AL"
assert_no_match "allowlist has no directive text" 'exclude|partner|client-log|collect' "$AL"
assert_no_match "acl has no directive text" 'partner|collect' "$(cat "$PLOG.config/acl.yaml")"

# Union over an included set.
mkdir -p "$HH/.config/harrbjorn/net"
printf 'exclude-host *sso*\nexclude-path /admin/**\nexclude-host *partner*\nsso.example.org\n' > "$HH/.config/harrbjorn/net/inc"
F="$(setf outer "exclude-host login.example.com\nexclude-path /x\n@inc\n")"
sec --net "@$F" true
assert_eq "include: excluded_hosts are the union" '["login.example.com","*sso*","*partner*"]' "$(jf "$SF" excluded_hosts)"
assert_eq "include: excluded_paths are the union" '["/x","/admin/**"]' "$(jf "$SF" excluded_paths)"
assert_eq "include: the included set's hosts" '["sso.example.org"]' "$(jf "$SF" hosts)"

# ------------------------------------------------------- without directives
sec --net 'www.test.example.com' true
assert_eq "no directives: exit 0" 0 "$MAIN_RC"
assert_eq "no directives: hosts"  '["www.test.example.com"]' "$(jf "$SF" hosts)"
assert_eq "no directives: excluded_hosts empty" '[]' "$(jf "$SF" excluded_hosts)"
assert_eq "no directives: excluded_paths empty" '[]' "$(jf "$SF" excluded_paths)"
assert_match "no directives: the counts are still logged" '>> scope: 1 hosts, 0 excluded host patterns, 0 excluded paths \(from command line\)' "$MAIN_OUT"
sec true
assert_eq "no --net: the file is still made, empty" '[]' "$(jf "$SF" hosts)"

# --------------------------- what counts as a target (and what does not)
sec --net '@npm,@github,example.org,host:8081' true
assert_eq "tooling sets and the model are not hosts; host ports are" '["example.org","host.containers.internal:8081"]' "$(jf "$SF" hosts)"
printf 'in-scope.example.org\n@npm\n' > "$SETS/scope2"
sec --net "@$SETS/scope2" true
assert_match "a scope file's own entries are hosts" 'in-scope.example.org' "$(jf "$SF" hosts)"
sec --net @all true
assert_eq "@all names no targets" '[]' "$(jf "$SF" hosts)"
assert_match "@all: warns that the scope file restricts nothing" 'restricts nothing' "$MAIN_ERR"

# ------------------------------------------------------------ invalid
rm -f "$SF"
bad() { # label file-content message-regex
  local f; f="$(setf bad "$2")"
  sec --net "@$f" true
  assert_ne    "$1: refused" 0 "$MAIN_RC"
  assert_match "$1: message with file and line" "bad:${4:-1}: $3" "$MAIN_ERR"
  assert_no_call "$1: nothing started" run
}
bad "empty host glob"        'exclude-host\n'                  'exclude-host needs a host glob'
bad "host glob with space"   'exclude-host a b\n'              'exclude-host needs a host glob'
bad "host glob with slash"   'a.example.com\nexclude-host a/b\n' 'exclude-host needs a host glob' 2
bad "path glob not / or *"   'exclude-path relative\n'         'exclude-path needs a path glob'
bad "path glob with space"   'exclude-path /a b\n'             'exclude-path needs a path glob'
bad "empty path glob"        'exclude-path\n'                  'exclude-path needs a path glob'
bad "unknown directive"      'x.example.com\nexclude-hots *x*\n' "unknown directive 'exclude-hots'" 2
bad "unknown directive"      'allow-all yes\n'                 "unknown directive 'allow-all'"
for d in 'exclude-host *x*' 'exclude-path /x'; do
  sec --net "$d" true
  assert_ne    "directive on the command line ($d): refused" 0 "$MAIN_RC"
  assert_match "directive on the command line: message" 'set files only' "$MAIN_ERR"
done

# A set file inside the workdir is still refused (directives included).
printf 'exclude-host *x*\n' > "$HH/proj/scope"
sec --net "@$HH/proj/scope" true
assert_ne    "set file with directives in the workdir: refused" 0 "$MAIN_RC"
assert_match "set file in the workdir: message" 'lies inside the workdir' "$MAIN_ERR"
ln -sf "$HH/proj/scope" "$SETS/link"
sec --net "@$SETS/link" true
assert_ne "symlink into the workdir: refused" 0 "$MAIN_RC"

# ----------------------------------------------------- the flag is gone
sec --net www.test.example.com --scope-meta "$SETS/scope" true
assert_ne    "--scope-meta is an unknown option" 0 "$MAIN_RC"

# ------------------------------------------------------------- code
F="$(setf codeset 'www.test.example.com\n')"
run_main --net "@$F" true
assert_eq "code: a set file without directives works" 0 "$MAIN_RC"
sandbox_run SR
assert_no_arg "code: no scope mount" SR 'scope'
F="$(setf codedir 'www.test.example.com\nexclude-host *x*\n')"
run_main --net "@$F" true
assert_ne    "code: directives are refused" 0 "$MAIN_RC"
assert_match "code: message" "for 'harrbjorn security' only" "$MAIN_ERR"

# ---------------------------------------------------------- fail-closed
cp "$HR/lib/scope.py" "$T_TMP/scope.py.orig"
echo 'raise SystemExit(1)' > "$HR/lib/scope.py"
sec --net www.test.example.com true
cp "$T_TMP/scope.py.orig" "$HR/lib/scope.py"
assert_ne "generation fails: no session" 0 "$MAIN_RC"
assert_no_call "generation fails: nothing started" run
LIBS="source '$HR/lib/sandbox.sh'; SBX_COMMAND=security"
out="$(bash -c "$LIBS; SCOPE_FILE=''; sbx_scope_check" 2>&1)"; rc=$?
assert_ne    "security without a scope file: arguments refused" 0 "$rc"
assert_match "security without a scope file: message" 'refusing to start' "$out"
out="$(bash -c "$LIBS; SCOPE_FILE=''; SCOPE_JSON='{}'; S=x; sbx_scope_write() { return 1; }; sbx_write_scope" 2>&1)"; rc=$?
assert_ne    "the file cannot be written: abort" 0 "$rc"
assert_match "the file cannot be written: message" 'refusing to start' "$out"
out="$(bash -c "source '$HR/lib/sandbox.sh'; SBX_COMMAND=code; SCOPE_FILE=''; sbx_scope_check" 2>&1)"; rc=$?
assert_eq "code needs no scope file" 0 "$rc"

# ------------------------------------------------------ generator unit
G() { python3 -I "$T_REPO/lib/scope.py" generate "$@"; }
assert_eq "hosts lowercased and deduplicated" '["a.example.com"]' \
  "$(G 0 0 A.Example.com a.example.com | python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["hosts"],separators=(",",":")))')"
assert_match "usage on bad call" 'usage' "$(python3 -I "$T_REPO/lib/scope.py" 2>&1)"

t_summary
