#!/usr/bin/env bash
# tests/test-net.sh — --net: resolving net sets and entries (sbx_resolve_net).
#
# --net LIST (repeatable, comma-separated) gives the session's net
# capabilities:
#  - hostname, *.domain, IP, IP:port, [IPv6]:port → allowlist entries
#  - host:PORT → hostport via host.containers.internal (not an entry)
#  - @name → set from ~/.config/harrbjorn/net/<name>, else net/<name> in
#    the repo; set files can include other @names
#  - @path (contains /) → set from a file; no set file may be in the workdir
#  - @all → open egress; can only be combined with host:PORT, and only on
#    the command line (not in a set file)
# Run: bash tests/test-net.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$T_REPO/lib/sandbox.sh"
set +e

WD="$T_TMP/wd"; mkdir -p "$WD"
export HOME="$T_TMP/home"; mkdir -p "$HOME"
# net ITEM... — resolve; result in R_ENTRIES / R_PORTS / R_OPEN / R_SETS, stderr in T_ERR
net() {
  local out
  out="$( (
    local E=() P=() O=0 S=()
    sbx_resolve_net "$WD" E P O S "$@" || exit 1
    printf 'E %s\n' ${E[@]+"${E[@]}"}
    printf 'P %s\n' ${P[@]+"${P[@]}"}
    printf 'O %s\n' "$O"
    printf 'S %s\n' ${S[@]+"${S[@]}"}
  ) 2>"$T_TMP/err")"; R_RC=$?
  T_ERR="$(cat "$T_TMP/err")"
  R_ENTRIES="$(sed -n 's/^E //p' <<< "$out" | grep -v '^$' | LC_ALL=C sort | tr '\n' ' ')"
  R_PORTS="$(sed -n 's/^P //p' <<< "$out" | grep -v '^$' | tr '\n' ' ')"
  R_OPEN="$(sed -n 's/^O //p' <<< "$out")"
  R_SETS="$(sed -n 's/^S //p' <<< "$out")"
}

# --------------------------------------------------------------- entries
net
assert_eq "no --net: exit 0"                    0 "$R_RC"
assert_eq "no --net: no entries"                "" "$R_ENTRIES"
assert_eq "no --net: closed"                    0 "$R_OPEN"

net example.com
assert_eq "hostname"                            "example.com " "$R_ENTRIES"
net 'b.example, a.example' c.example
assert_eq "comma, space and repeated --net"     "a.example b.example c.example " "$R_ENTRIES"
net 'a.example,,b.example,'
assert_eq "empty entries are ignored"           "a.example b.example " "$R_ENTRIES"
net '*.example.org,10.0.0.5:8080,[fd00::1]:443,192.0.2.7'
assert_eq "wildcard, IP:port, [IPv6]:port, IP"  "*.example.org 10.0.0.5:8080 192.0.2.7 [fd00::1]:443 " "$R_ENTRIES"
net target.example.com:8080
assert_eq "name:port passes through (the port is not enforced; the policy warns)" "target.example.com:8080 " "$R_ENTRIES"

net '*'
assert_ne    "'*' is rejected"                  0 "$R_RC"
assert_match "'*': message points to @all"      '@all' "$T_ERR"

# ------------------------------------------------------------- host:PORT
net host:8080 host:9443,example.com
assert_eq "host:PORT is a hostport"             "8080 9443 " "$R_PORTS"
assert_eq "host:PORT is not an entry"           "example.com " "$R_ENTRIES"
for bad in host:0 host:70000 host:x host:; do
  net "$bad"
  assert_ne "$bad is rejected"                  0 "$R_RC"
done

# ------------------------------------------------------------------ @all
net @all
assert_eq "@all: open"                          1 "$R_OPEN"
net @all,host:8080
assert_eq "@all + host:PORT: exit 0"            0 "$R_RC"
assert_eq "@all + host:PORT: hostport included" "8080 " "$R_PORTS"
for other in @npm example.com 10.0.0.5:80; do
  net @all "$other"
  assert_ne    "@all + $other is rejected"      0 "$R_RC"
  assert_match "@all + $other: message"         '@all.*host:PORT' "$T_ERR"
done

# ------------------------------------------------------- sets in the repo
net @npm
assert_eq    "@npm"                             "registry.npmjs.org " "$R_ENTRIES"
assert_match "@npm: the set is logged with its file" "@npm .*net/npm" "$R_SETS"
net @anthropic
assert_match "@anthropic: the API host"         '(^| )api\.anthropic\.com ' "$R_ENTRIES"
assert_match "@anthropic: login"                '(^| )claude\.ai ' "$R_ENTRIES"
net @dev
for h in github.com registry.npmjs.org pypi.org files.pythonhosted.org repo1.maven.org deb.debian.org; do
  assert_match "@dev has $h"                    "(^| )${h//./\\.} " "$R_ENTRIES"
done
assert_no_match "@dev has no Anthropic (the model is implicit)" 'anthropic|claude' "$R_ENTRIES"
# GitHub redirects release downloads (github.com/.../releases/download) to
# its own CDN hosts; without them e.g. pi's download of fd fails.
net @github
for h in release-assets.githubusercontent.com objects.githubusercontent.com; do
  assert_match "@github has $h (release downloads)" "(^| )${h//./\\.} " "$R_ENTRIES"
done
for f in "$T_REPO"/net/*; do
  if grep -qE '^[[:space:]]*(\*|@all)[[:space:]]*$' "$f"; then bad "$(basename "$f"): no '*'/@all" "found"; else ok "$(basename "$f"): no '*'/@all"; fi
done

net @nope
assert_ne    "unknown set is rejected"          0 "$R_RC"
assert_match "unknown set: message"             "@nope" "$T_ERR"
for bad in @ @.. @-x '@a b'; do
  net "$bad"
  assert_ne "invalid set name '$bad' is rejected" 0 "$R_RC"
done

# ---------------------------------------------------- the user's own sets
UD="$HOME/.config/harrbjorn/net"; mkdir -p "$UD"
printf '# mine\nmine.example  # comment\n@npm\nhost:7000\n' > "$UD/mine"
net @mine
assert_eq "user set: entries and included set"   "mine.example registry.npmjs.org " "$R_ENTRIES"
assert_eq "user set: host:PORT in a set file"    "7000 " "$R_PORTS"
printf 'own-npm.example\n' > "$UD/npm"
net @npm
assert_eq "user set overrides the repo's"        "own-npm.example " "$R_ENTRIES"
rm "$UD/npm"

# -------------------------------------------------------------- @path
printf 'scope.example\n@pypi\n' > "$T_TMP/scope"
net "@$T_TMP/scope"
assert_eq    "@path: file as a set"             "files.pythonhosted.org pypi.org scope.example " "$R_ENTRIES"
( cd "$T_TMP" && net @./scope; [[ "$R_ENTRIES" == "files.pythonhosted.org pypi.org scope.example " ]] ) \
  && ok "@./path: relative to cwd" || bad "@./path: relative to cwd" "failed"
net "@$T_TMP/missing"
assert_ne    "@path: missing file is rejected"  0 "$R_RC"

printf 'x.example\n' > "$WD/scope"
net "@$WD/scope"
assert_ne    "@path in workdir is rejected"     0 "$R_RC"
assert_match "@path in workdir: message"        'workdir' "$T_ERR"
ln -s "$WD/scope" "$T_TMP/scope-link"
net "@$T_TMP/scope-link"
assert_ne    "@path: symlink into workdir is rejected" 0 "$R_RC"
printf '@inwd\n' > "$T_TMP/outer"; mkdir -p "$WD/.cfg"; printf 'y.example\n' > "$WD/.cfg/inwd"
rm -rf "$UD"; ln -s "$WD/.cfg" "$UD"
net @inwd
assert_ne    "user set inside workdir is rejected" 0 "$R_RC"
rm "$UD"; mkdir -p "$UD"

printf '@all\n' > "$T_TMP/open"
net "@$T_TMP/open"
assert_ne    "@all in a set file is rejected"   0 "$R_RC"
printf '@%s\n' "$T_TMP/scope" > "$T_TMP/pathinc"
net "@$T_TMP/pathinc"
assert_ne    "@path in a set file is rejected"  0 "$R_RC"
printf '*\n' > "$T_TMP/star"
net "@$T_TMP/star"
assert_ne    "'*' in a set file is rejected"    0 "$R_RC"

printf 'a.example\n@cyc-b\n' > "$UD/cyc-a"; printf 'b.example\n@cyc-a\n' > "$UD/cyc-b"
net @cyc-a
assert_eq "circular include stops"              "a.example b.example " "$R_ENTRIES"

t_summary
