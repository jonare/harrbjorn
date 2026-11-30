#!/usr/bin/env bash
# tests/test-ca.sh — extra CA certificates (--ca-cert / SBX_CA_CERTS) for
# networks with a TLS-inspecting middlebox.
#
#  - sbx_ca_pem: reads PEM (one or more in a bundle, with text around them)
#    and DER, writes only the certificate blocks; fails on a missing file,
#    a directory and a file without a certificate
#  - the Dockerfiles: every RUN step that fetches over HTTPS (npm, pi
#    install, wget, curl) mounts the build secret sbx_ca and uses it
# The certificates are generated in a temp dir. Run: bash tests/test-ca.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$T_REPO/lib/sandbox.sh"
set +e

mkca() { # name -> $T_TMP/name.pem (self-signed test CA)
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -keyout "$T_TMP/$1.key" -out "$T_TMP/$1.pem" -days 2 -subj "/CN=$1" \
    -addext basicConstraints=critical,CA:TRUE 2>/dev/null
}
mkca ca-a; mkca ca-b
ncert() { grep -c -- '-----BEGIN CERTIFICATE-----' <<< "$1"; }
fp() { openssl x509 -noout -fingerprint -sha256 <<< "$1" 2>/dev/null; }

out="$(sbx_ca_pem "$T_TMP/ca-a.pem")"
assert_eq "PEM: one certificate"             1 "$(ncert "$out")"
assert_eq "PEM: the same certificate"        "$(fp "$(cat "$T_TMP/ca-a.pem")")" "$(fp "$out")"

cat "$T_TMP/ca-a.pem" "$T_TMP/ca-b.pem" > "$T_TMP/bundle.pem"
assert_eq "bundle: both certificates"        2 "$(ncert "$(sbx_ca_pem "$T_TMP/bundle.pem")")"
assert_eq "two files: both"                  2 "$(ncert "$(sbx_ca_pem "$T_TMP/ca-a.pem" "$T_TMP/ca-b.pem")")"

openssl x509 -in "$T_TMP/ca-a.pem" -text > "$T_TMP/text.pem"
out="$(sbx_ca_pem "$T_TMP/text.pem")"
assert_eq       "surrounding text: one certificate" 1 "$(ncert "$out")"
assert_no_match "surrounding text: blocks only"     'Issuer|Subject' "$out"

openssl x509 -in "$T_TMP/ca-a.pem" -outform DER -out "$T_TMP/ca-a.der"
out="$(sbx_ca_pem "$T_TMP/ca-a.der")"
assert_eq "DER: converted to PEM"            "$(fp "$(cat "$T_TMP/ca-a.pem")")" "$(fp "$out")"

echo garbage > "$T_TMP/junk.pem"
assert_fails "a file without a certificate fails" sbx_ca_pem "$T_TMP/junk.pem"
assert_match "message: no certificate"       'no certificate' "$T_ERR"
assert_fails "a missing file fails"          sbx_ca_pem "$T_TMP/nope.pem"
assert_match "message: not readable"         'not readable' "$T_ERR"
assert_fails "a directory fails"             sbx_ca_pem "$T_TMP"
assert_fails "one bad of two fails"          sbx_ca_pem "$T_TMP/ca-a.pem" "$T_TMP/junk.pem"

# ------------------------------------------------------- the Dockerfiles
# RUN instructions (with continuation lines) that fetch over HTTPS.
runs() { awk '/^RUN /{r=$0; while (r ~ /\\$/ && (getline l) > 0) r = r "\n" l; print r; printf "\0"}' "$1"; }
for df in code/Dockerfile pentest/Dockerfile proxy/Dockerfile relay/Dockerfile; do
  while IFS= read -r -d '' r; do
    [[ "$r" =~ (npm\ install|pi\ install|wget\ |curl\ ) ]] || continue
    what="$(head -1 <<< "$r" | cut -c1-50)"
    assert_match "$df: HTTPS step mounts sbx_ca ($what)" '^RUN --mount=type=secret,id=sbx_ca' "$r"
    assert_match "$df: HTTPS step uses sbx_ca ($what)"   '/run/secrets/sbx_ca' "$r"
  done < <(runs "$T_REPO/$df")
done

t_summary
