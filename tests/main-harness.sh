#!/usr/bin/env bash
# tests/main-harness.sh — hermetic harness for unit tests of sbx_main.
#
# Source after tests/lib.sh. Builds, under $T_TMP:
#   repo/   copy of lib/ (*.sh, *.py) + net/ sets (SCRIPT_DIR; .sandbox/ lands here)
#   home/   fake $HOME;  home/proj = default workdir
#   bin/    fake podman, crun and resolvectl first in PATH
# and provides run_main ARGS... which runs sbx_main (code usecase, crun,
# fake podman; the caller's env passes through) in a subshell. With
# MAIN_RUNTIME=krun (or runsc) it runs under that runtime instead, with the
# runtime check (sbx_check_runtime: binary, /dev/kvm) skipped. With
# MAIN_USECASE=pentest MAIN_COMMAND=security MAIN_CONTEXT=pentest
# MAIN_IMAGE=harrbjorn/pentest:latest it runs the security usecase. Exit status
# in $MAIN_RC, stderr in $MAIN_ERR, stdout in $MAIN_OUT. The podman calls
# are logged to $PLOG (tests/fake-podman), read with the helpers of
# tests/podman-log.sh. Name lookups (_sbx_resolve) never hit DNS: they
# return $FAKE_RESOLVE (space-separated addresses), empty by default. The
# external-proxy canary (sbx_burp_chained) is logged as the call
# `burp-chained PROXY EXTERNAL` and answers $FAKE_BURP_CHAINED_RC (0).
# sbx_term_restore (a no-op here: no terminal) is logged as the call
# `term-restore`, so its place among the podman calls can be checked.
#
# sandbox_run ARR, proxy_run ARR, relay_run ARR: fill ARR with the
# session's `podman run` of the sandbox, the proxy or the relay.

HR="$T_TMP/repo"; HH="$T_TMP/home"; HB="$T_TMP/bin"; PLOG="$T_TMP/podman.log"
mkdir -p "$HR/lib" "$HH/proj" "$HB"
cp "$T_REPO"/lib/*.sh "$T_REPO"/lib/*.py "$HR/lib/"
cp -r "$T_REPO/net" "$HR/"
cp "$T_REPO/tests/fake-podman" "$HB/podman"
printf '#!/bin/sh\nexit 0\n' > "$HB/crun"
printf '#!/bin/sh\necho %s\n' "'[{\"currentServer\":{\"addressString\":\"192.0.2.53\"},\"servers\":[]}]'" > "$HB/resolvectl"
chmod +x "$HB/podman" "$HB/crun" "$HB/resolvectl"
source "$T_REPO/tests/podman-log.sh"

# shellcheck disable=SC2034  # MAIN_ERR/MAIN_RC/MAIN_OUT are read by the sourcing tests
run_main() {
  rm -rf "$PLOG" "$PLOG".env-* "$PLOG".secret-* "$PLOG.config" "$PLOG.scope" "$PLOG.scope-mode"
  : > "$PLOG"
  MAIN_ERR="$(
    cd "$HH/proj" &&
    HOME="$HH" PATH="$HB:$PATH" PODMAN="$HB/podman" FAKE_PODMAN_LOG="$PLOG" \
    SBX_RUNTIME="${MAIN_RUNTIME:-crun}" SBX_USECASE="${MAIN_USECASE:-code}" \
    SBX_IMAGE="${MAIN_IMAGE:-harrbjorn/code:latest}" SBX_COMMAND="${MAIN_COMMAND:-${SBX_COMMAND:-code}}" \
    SBX_CONTEXT="${MAIN_CONTEXT:-code}" \
    bash -c '
      source "$1/lib/sandbox.sh"
      [[ "$SBX_RUNTIME" == crun ]] || sbx_check_runtime() { :; }
      sbx_usage() { exit "${1:-0}"; }
      sbx_tcp_probe() { return "${FAKE_TCP_PROBE_RC:-0}"; }
      sbx_http_probe() { return 0; }
      _sbx_resolve() { [[ -z "${FAKE_RESOLVE:-}" ]] || printf "%s\n" $FAKE_RESOLVE; }
      sbx_burp_chained() { printf "%s\0" 3 burp-chained "$@" >> "$FAKE_PODMAN_LOG"; return "${FAKE_BURP_CHAINED_RC:-0}"; }
      sbx_term_restore() { printf "%s\0" 1 term-restore >> "$FAKE_PODMAN_LOG"; }
      shift; sbx_main "$@"
    ' _ "$HR" "$@" 2>&1 >"$T_TMP/main.out"
  )"
  MAIN_RC=$?
  MAIN_OUT="$(cat "$T_TMP/main.out")"
}

sandbox_run() { run_args "$1" 'sbx-(code|pentest)-[0-9]+-[0-9]+'; }
proxy_run()   { run_args "$1" 'sbx-code-[0-9]+-[0-9]+-proxy'; }
relay_run()   { run_args "$1" 'sbx-code-[0-9]+-[0-9]+-relay'; }
