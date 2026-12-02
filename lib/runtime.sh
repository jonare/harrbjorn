# lib/runtime.sh — the OCI runtime, the containers' limits, the images and
# extra CAs. Sourced by lib/sandbox.sh.

# --------------------------------------------------------------- runtime
# sbx_check_runtime RUNTIME — fail with a message unless the OCI runtime
# RUNTIME (SBX_RUNTIME) is usable: krun (default — microVM via KVM, own
# kernel), runsc (gVisor) or crun (plain container, explicit opt-in only).
# It runs every session container: sandbox, proxy, relay, probes and the
# overlay helper. Never a silent downgrade to crun: with krun the boundary
# is the guest kernel against a capless, seccomp-filtered VMM process, and a
# quiet fallback would drop it without saying so.
sbx_check_runtime() {
  case "$1" in
    krun)
      if ! command -v krun >/dev/null 2>&1; then
        echo "error: SBX_RUNTIME=krun but the krun OCI runtime is not installed (Fedora: dnf install crun-krun)." >&2
        return 1
      fi
      if [[ ! -c /dev/kvm || ! -r /dev/kvm || ! -w /dev/kvm ]]; then
        echo "error: SBX_RUNTIME=krun but /dev/kvm is not accessible (KVM required — check virtualization support, or set SBX_RUNTIME=crun)." >&2
        return 1
      fi
      ;;
    runsc)
      if ! command -v runsc >/dev/null 2>&1; then
        echo "error: SBX_RUNTIME=runsc but the runsc (gVisor) runtime is not installed." >&2
        return 1
      fi
      ;;
    crun)
      if ! command -v crun >/dev/null 2>&1; then
        echo "error: SBX_RUNTIME=crun but crun is not installed." >&2
        return 1
      fi
      ;;
    *)
      echo "error: invalid SBX_RUNTIME '$1' (must be krun, runsc or crun)." >&2
      return 1
      ;;
  esac
}

# sbx_nofile_limit HARD — nofile limit for the session containers: 65536,
# capped at the host's hard limit HARD (`ulimit -Hn`). Rootless podman
# cannot raise it, and setrlimit then fails at container start (krun and
# crun alike).
sbx_nofile_limit() {
  if [[ "$1" == unlimited ]] || (( $1 > 65536 )); then echo 65536; else echo "$1"; fi
}

# sbx_nofile_args RUNTIME NOFILE — the `podman run` arguments for the
# nofile limit NOFILE under RUNTIME, NUL-separated. --ulimit sets the
# container process; under krun that is the VMM on the host (with its
# virtio-fs fds) only: krun drops the OCI rlimits on the way into the
# guest, whose processes would start with the kernel default 1024/4096
# (EMFILE in node). libkrun's guest init sets them from KRUN_RLIMITS
# (RESOURCE=CUR:MAX, 7 = RLIMIT_NOFILE).
sbx_nofile_args() {
  printf '%s\0' --ulimit "nofile=$2:$2"
  if [[ "$1" == krun ]]; then printf '%s\0' -e "KRUN_RLIMITS=7=$2:$2"; fi
}

# ---------------------------------------------------------------- images
image_exists() { $PODMAN image inspect "$1" >/dev/null 2>&1; }

# sbx_build_image IMAGE CONTEXT REBUILD [CA_FILE] — build IMAGE from the
# build context CONTEXT (a directory in the repo) when it is missing, or
# always with REBUILD=1. CA_FILE (extra CAs) reaches the build as the build
# secret sbx_ca (RUN --mount=type=secret in the Dockerfiles' HTTPS steps):
# trusted for the fetches only, never written to a layer.
sbx_build_image() {
  local img="$1" ctx="$2" rebuild="$3" ca="${4:-}" secret=()
  [[ -n "$ca" ]] && secret=(--secret "id=sbx_ca,src=$ca")
  if [[ "$rebuild" -eq 1 ]] || ! image_exists "$img"; then
    echo ">> building $img"
    $PODMAN build ${secret[@]+"${secret[@]}"} -t "$img" "$SCRIPT_DIR/$ctx"
  fi
}

# sbx_build_layer IMAGE BASE DIR [CA_FILE] — build IMAGE from DIR's
# Dockerfile on top of the image BASE (--build-arg BASE: the Dockerfile
# starts with `ARG BASE` and `FROM ${BASE}`). Always, not only when missing:
# the layer cache keeps an unchanged layer cheap, and a changed DIR or a
# rebuilt BASE is never stale. CA_FILE as for sbx_build_image.
sbx_build_layer() {
  local img="$1" base="$2" dir="$3" ca="${4:-}" secret=()
  [[ -n "$ca" ]] && secret=(--secret "id=sbx_ca,src=$ca")
  echo ">> building $img from $dir"
  $PODMAN build ${secret[@]+"${secret[@]}"} --build-arg "BASE=$base" -t "$img" "$dir"
}

# ------------------------------------------------- extra CAs (--ca-cert)
# sbx_ca_pem FILE... — print every certificate in FILEs as PEM blocks: PEM
# files (one certificate or a bundle, text around them is dropped) or a
# single DER certificate. Fails with a message on an unreadable file or one
# without a certificate. For networks whose TLS-inspecting middlebox
# re-signs HTTPS with its own CA.
sbx_ca_pem() {
  local f out
  for f in "$@"; do
    if [[ ! -f "$f" || ! -r "$f" ]]; then
      echo "error: --ca-cert/SBX_CA_CERTS: not readable: $f" >&2
      return 1
    fi
    out="$(openssl crl2pkcs7 -nocrl -certfile "$f" 2>/dev/null | openssl pkcs7 -print_certs 2>/dev/null \
           | sed -n '/^-----BEGIN CERTIFICATE-----$/,/^-----END CERTIFICATE-----$/p')"
    [[ -n "$out" ]] || out="$(openssl x509 -inform DER -in "$f" -outform PEM 2>/dev/null)"
    if [[ -z "$out" ]]; then
      echo "error: --ca-cert/SBX_CA_CERTS: no certificate in $f (PEM or DER expected)" >&2
      return 1
    fi
    printf '%s\n' "$out"
  done
}
