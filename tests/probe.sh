#!/usr/bin/env bash
# tests/probe.sh — HTTP probe against the egress proxy.
#
# Runs INSIDE THE CLIENT CONTAINER (fedora-based, no curl): raw /dev/tcp +
# hand-written HTTP. The test driver (test-proxy-integration.sh) wraps each
# call in a throwaway client on the network.
#
# Usage (the proxy's IP first):
#   <proxy_ip> ready                   one TCP connection to :3128 (exit 0/1)
#   <proxy_ip> get <url> [host]        GET an absolute URI via the proxy
#   <proxy_ip> post <url> <body>       POST with X-Test-Header: keepme-value
#   <proxy_ip> connect <host:port>     CONNECT; then GET / over the tunnel
#
# Output (stdout):
#   STATUS: <status line>
#   HDR:   <response header as it was sent>
#   BODY_BEGIN / BODY_END  (body bytes as base64, one line —
#                           byte-exact; base64 -d gives the body)
#
# PROBE_CONN=FILE talks to FILE instead of the proxy: the request is written
# there and nothing answers. For tests/test-probe.sh, which runs on the host
# without network.
set -u
IP="$1"; MODE="$2"; shift 2
P=3128

exec 3<>"${PROBE_CONN:-/dev/tcp/$IP/$P}" 2>/dev/null || { echo "TCP_CONNECT_FAILED"; exit 1; }

SC="" CL=""
# Read the status line + headers up to the blank line; remember the status
# code and Content-Length.
read_headers() {
  local line
  while IFS= read -r -t 5 line <&3; do
    line="${line%$'\r'}"   # responses use CRLF; read keeps the \r otherwise
    [[ -z "$line" ]] && break
    if [[ "$line" == HTTP/* ]]; then
      echo "STATUS: $line"
      SC="${line#* }"; SC="${SC%% *}"
    else
      echo "HDR: $line"
      case "${line,,}" in
        content-length:*) CL="${line#*: }" ;;
      esac
    fi
  done
}

# Read the body to a file: exactly CL bytes if known, else EOF (256KiB cap).
# timeout in both cases: a half-open connection must never hang the test.
read_body() {
  local f="$1" n=262144
  [[ -n "$CL" ]] && n="$CL"
  timeout 8 head -c "$n" <&3 > "$f" 2>/dev/null || true
}

# Only read the body on success responses (2xx/3xx): the body of a 4xx
# refusal is never needed, and waiting for it would cost timeout time per
# case.
read_body_if_ok() {
  [[ "$SC" == 2* || "$SC" == 3* ]] || return 0
  read_body "$1"
}

body_out() {
  echo "BODY_BEGIN"
  base64 -w0 "$1"
  echo
  echo "BODY_END"
}

host_of() { local hp="${1#http://}"; echo "${hp%%/*}"; }

case "$MODE" in
  ready)
    exit 0
    ;;
  get)
    url="$1"
    host="${2:-$(host_of "$url")}"
    printf 'GET %s HTTP/1.1\r\nHost: %s\r\nProxy-Connection: close\r\n\r\n' \
      "$url" "$host" >&3
    read_headers
    read_body_if_ok /tmp/body.bin
    body_out /tmp/body.bin
    exec 3<&- 3>&-
    ;;
  post)
    url="$1"; body="$2"
    host="$(host_of "$url")"
    {
      printf 'POST %s HTTP/1.1\r\n' "$url"
      printf 'Host: %s\r\n' "$host"
      printf 'X-Test-Header: keepme-value\r\n'
      printf 'Content-Length: %s\r\n' "${#body}"
      printf 'Proxy-Connection: close\r\n\r\n'
      printf '%s' "$body"
    } >&3
    read_headers
    read_body_if_ok /tmp/body.bin
    body_out /tmp/body.bin
    exec 3<&- 3>&-
    ;;
  connect)
    hp="$1"
    printf 'CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n' "$hp" "$hp" >&3
    line=""
    IFS= read -r -t 5 line <&3
    line="${line%$'\r'}"
    echo "STATUS: $line"
    case "$line" in
      HTTP/*[23]*)
        # Tunnel open; drain the rest of the header block (should be empty).
        while IFS= read -r -t 5 line <&3; do
          line="${line%$'\r'}"
          [[ -z "$line" ]] && break
        done
        printf 'GET / HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n' \
          "$hp" >&3
        read_headers
        read_body /tmp/tunnel.bin
        body_out /tmp/tunnel.bin
        ;;
    esac
    exec 3<&- 3>&-
    ;;
esac
