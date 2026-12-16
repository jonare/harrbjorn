#!/bin/sh
# harrbjorn sandbox init step: pre-seed $HOME with Claude Code's and pi's
# interactive state, then exec the requested command.
#
# This runs INSIDE the container, not on the host. The agent-HOME bind
# mount is agent-controlled between runs: a previous agent run can plant
# symlinks in it (e.g. $HOME/.claude -> /work/...). A host-side seeder would
# follow them and write wherever the link points. Inside the container the
# same writes can only reach mounts the agent already fully controls
# (/work, $HOME), so no host file is ever touched through a planted link.
set -u

python3 - <<'PYEOF' || echo "warn: failed to pre-seed agent HOME; first-run wizard will appear." >&2
import json, os, shutil, sys

# HOME is set by harrbjorn (-e HOME=/home/agent); the model arrives as
# SBX_MODEL_* env vars (from the host's env/.env).
home = os.environ.get("HOME", "/home/agent")

cj = os.path.join(home, ".claude.json")
try:
    with open(cj) as f: d = json.load(f)
except (FileNotFoundError, ValueError):
    d = {}
d["hasCompletedOnboarding"] = True
d.setdefault("projects", {}).setdefault("/work", {})["hasTrustDialogAccepted"] = True
tmp = cj + ".tmp"
with open(tmp, "w") as f: json.dump(d, f, indent=2)
os.replace(tmp, cj)
os.chmod(cj, 0o600)

ss = os.path.join(home, ".claude", "settings.json")
os.makedirs(os.path.dirname(ss), exist_ok=True)
try:
    with open(ss) as f: s = json.load(f)
except (FileNotFoundError, ValueError):
    s = {"theme": "dark"}
# The sandbox IS the permission boundary: the container's claude runs with
# bypassPermissions by default (user-level settings — the only place that
# mode is honored), so no --dangerously-skip-permissions flag is needed.
# Existing keys are merged, never replaced.
s.setdefault("skipDangerousModePermissionPrompt", True)
s.setdefault("permissions", {}).setdefault("defaultMode", "bypassPermissions")
with open(ss, "w") as f: json.dump(s, f, indent=2)

# ------------------------------------------------------------- pi (harness)
# pi's model: an OpenAI-compatible endpoint (vLLM, llama.cpp, ...) declared
# in $HOME/.pi/agent/models.json from SBX_MODEL_*. pi sends the key as
# `Authorization: Bearer`, which is what vLLM's --api-key checks.
#
# The key is referenced by env interpolation ("${SBX_MODEL_API_KEY}") and is
# never written to disk as a literal. pi needs some key to offer the model,
# so a server without one gets a dummy.
base_url = os.environ.get("SBX_MODEL_BASE_URL", "")
model = os.environ.get("SBX_MODEL", "")
if base_url and not model:
    print(f"warn: SBX_MODEL_BASE_URL set but no SBX_MODEL; pi gets no "
          f"endpoint config (set SBX_MODEL in env/.env)", file=sys.stderr)
if base_url and model:
    provider_id = "harrbjorn"
    # Omit the limits and pi assumes 128k/16k on its own.
    entry = {
        "name": "harrbjorn model server",
        "baseUrl": base_url,
        "api": "openai-completions",
        "apiKey": "${SBX_MODEL_API_KEY}" if os.environ.get("SBX_MODEL_API_KEY") else "none",
        "models": [{"id": model}],
    }
    m = os.environ.get("SBX_MODEL_CONTEXT_WINDOW", "")
    if m.isdigit():
        entry["models"][0]["contextWindow"] = int(m)
    m = os.environ.get("SBX_MODEL_MAX_TOKENS", "")
    if m.isdigit():
        entry["models"][0]["maxTokens"] = int(m)
    # SBX_MODEL_REASONING_EFFORT is the pi thinking level a reasoning model
    # starts at; pi sends it as reasoning_effort. pi offers xhigh and max
    # only when the model maps them, so the level maps to itself. For a
    # reasoning model pi would send the system prompt as role developer,
    # which a server's chat template may not know: keep it system.
    effort = os.environ.get("SBX_MODEL_REASONING_EFFORT", "")
    if effort and effort not in ("minimal", "low", "medium", "high", "xhigh", "max"):
        print(f"warn: SBX_MODEL_REASONING_EFFORT={effort} is not minimal, low, medium, "
              f"high, xhigh or max; pi sends no reasoning_effort.", file=sys.stderr)
        effort = ""
    if effort:
        entry["models"][0].update(reasoning=True, thinkingLevelMap={effort: effort},
                                  compat={"supportsDeveloperRole": False})

    pj = os.path.join(home, ".pi", "agent", "models.json")
    os.makedirs(os.path.dirname(pj), exist_ok=True)
    try:
        with open(pj) as f: p = json.load(f)
    except (FileNotFoundError, ValueError):
        p = {}
    # Re-derive the harrbjorn entry from env on every run (the host config is
    # the source of truth and may change between runs); keep any other
    # providers the agent or user added.
    p.setdefault("providers", {})[provider_id] = entry
    tmp = pj + ".tmp"
    with open(tmp, "w") as f: json.dump(p, f, indent=2)
    os.replace(tmp, pj)

    ps = os.path.join(home, ".pi", "agent", "settings.json")
    try:
        with open(ps) as f: psd = json.load(f)
    except (FileNotFoundError, ValueError):
        psd = {}
    # Start every run on the host-configured model (SBX_MODEL); a /model
    # choice made mid-session may be overwritten on the next run by design. Other keys are merged, never replaced.
    psd["defaultProvider"] = provider_id
    psd["defaultModel"] = model
    if effort:
        if not isinstance(psd.get("modelThinkingLevels"), dict):
            psd["modelThinkingLevels"] = {}
        psd["modelThinkingLevels"][f"{provider_id}/{model}"] = effort
    # SBX_MODEL_COMPACTION_RESERVE is pi's compaction.reserveTokens: it caps
    # the compaction summary (0.8x, the turn prefix 0.5x), and a reasoning
    # model's thinking counts against that cap.
    reserve = os.environ.get("SBX_MODEL_COMPACTION_RESERVE", "")
    if reserve.isdigit():
        if not isinstance(psd.get("compaction"), dict):
            psd["compaction"] = {}
        psd["compaction"]["reserveTokens"] = int(reserve)
    with open(ps, "w") as f: json.dump(psd, f, indent=2)

# ------------------------------------------------------- pi extensions
# The image bakes operator-chosen extension packages (Dockerfile
# PI_EXTENSIONS) into a read-only store at /usr/local/share/pi/agent/npm.
# The container FS is read-only and /home/agent a bind mount, so that store
# never appears at runtime: seed it into $HOME/.pi/agent/npm here.
#
# The image is the source of truth for baked packages, and agent HOME is
# agent-controlled between runs: every run REPLACES each baked package
# wholesale (modified files restored, extra files gone, a symlink swapped in
# for the package replaced by the real directory) and forces the baked
# specifier into the store's package.json and the baked package-lock.json
# — otherwise pi's `npm install` against the store could resolve a baked
# package to something else. The agent's own packages are kept.
# SBX_PI_BAKED_STORE overrides the baked store's path (tests only).
def clear(dst):
    if os.path.islink(dst) or os.path.isfile(dst):
        os.unlink(dst)
    elif os.path.isdir(dst):
        shutil.rmtree(dst)

def replace_tree(src, dst):
    clear(dst)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copytree(src, dst, symlinks=True)

ext = os.environ.get("SBX_PI_BAKED_STORE", "/usr/local/share/pi/agent/npm")
ext_nm = os.path.join(ext, "node_modules")
if os.path.isdir(ext_nm) and os.listdir(ext_nm):
    with open(os.path.join(ext, "package.json")) as f:
        ext_baked = json.load(f)
    store = os.path.join(home, ".pi", "agent", "npm")
    store_nm = os.path.join(store, "node_modules")
    os.makedirs(store_nm, exist_ok=True)
    spj = os.path.join(store, "package.json")
    try:
        with open(spj) as f: sp = json.load(f)
    except (FileNotFoundError, ValueError):
        sp = {"name": "pi-extensions", "private": True}
    if not isinstance(sp.get("dependencies"), dict):
        sp["dependencies"] = {}
    sp["dependencies"].update(ext_baked.get("dependencies", {}))
    tmp = spj + ".tmp"
    with open(tmp, "w") as f: json.dump(sp, f, indent=2)
    os.replace(tmp, spj)
    for entry in sorted(os.listdir(ext_nm)):
        if entry.startswith("."):
            continue
        src = os.path.join(ext_nm, entry)
        if not os.path.isdir(src):
            continue
        if entry.startswith("@"):
            # A scope dir holds several packages: replace each one, keep
            # the agent's own packages in the same scope.
            scope_dst = os.path.join(store_nm, entry)
            if os.path.islink(scope_dst) or os.path.isfile(scope_dst):
                os.unlink(scope_dst)
            for sub in sorted(os.listdir(src)):
                if os.path.isdir(os.path.join(src, sub)):
                    replace_tree(os.path.join(src, sub), os.path.join(scope_dst, sub))
        else:
            replace_tree(src, os.path.join(store_nm, entry))
    baked_lock = os.path.join(ext, "package-lock.json")
    if os.path.exists(baked_lock):
        lock = os.path.join(store, "package-lock.json")
        if os.path.islink(lock):
            os.unlink(lock)
        shutil.copy(baked_lock, lock)
    ps = os.path.join(home, ".pi", "agent", "settings.json")
    try:
        with open(ps) as f: psd = json.load(f)
    except (FileNotFoundError, ValueError):
        psd = {}
    pkgs = psd.setdefault("packages", [])
    for name in ext_baked.get("dependencies", {}):
        spec = "npm:" + name
        if spec not in pkgs:
            pkgs.append(spec)
    with open(ps, "w") as f: json.dump(psd, f, indent=2)

# ---------------------------------------------------- pi system prompt
# A SYSTEM.md in the image's pi directory (put there by a layer:
# SBX_CODE_EXTEND_IMAGE / SBX_SECURITY_EXTEND_IMAGE) replaces pi's system
# prompt. pi reads it only from $HOME/.pi/agent, which is agent-controlled
# between runs, so every run installs the image's copy afresh: whatever is
# in its place (an edited copy, a symlink, a directory) is removed first,
# never followed.
# Without one in the image, $HOME is left as it is.
# SBX_PI_BAKED_DIR overrides the image's pi directory (tests only).
baked_dir = os.environ.get("SBX_PI_BAKED_DIR", "/usr/local/share/pi/agent")
prompt = os.path.join(baked_dir, "SYSTEM.md")
if os.path.isfile(prompt):
    dst = os.path.join(home, ".pi", "agent", "SYSTEM.md")
    clear(dst)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copyfile(prompt, dst)

# ------------------------------------- pi extensions (code) and skills
# An extensions or skills directory in the image's pi directory (from a
# layer) is listed in pi's settings ("extensions", "skills") at every run.
# pi loads them where they are, in the read-only image, so the agent cannot
# change them; it can only drop the entry, until the next run. The agent's
# own entries are kept.
for key in ("extensions", "skills"):
    res_dir = os.path.join(baked_dir, key)
    if not os.path.isdir(res_dir):
        continue
    ps = os.path.join(home, ".pi", "agent", "settings.json")
    os.makedirs(os.path.dirname(ps), exist_ok=True)
    try:
        with open(ps) as f: psd = json.load(f)
    except (FileNotFoundError, ValueError):
        psd = {}
    if not isinstance(psd.get(key), list):
        psd[key] = []
    if res_dir not in psd[key]:
        psd[key].append(res_dir)
    with open(ps, "w") as f: json.dump(psd, f, indent=2)

# ------------------------------------------- pi-subagents custom agents
# pi-subagents discovers user agents only in $HOME/.pi/agent/agents/
# (recursively), which is agent-controlled between runs. An agents
# directory in the image's pi directory is installed afresh at every run in
# a subdirectory of its own, image/: whatever is in its place is removed
# first, never followed. The agent's own agents next to it are kept.
# Without agents in the image, a copy from an earlier run is removed.
agents_src = os.path.join(baked_dir, "agents")
agents_dst = os.path.join(home, ".pi", "agent", "agents", "image")
if os.path.isdir(agents_src):
    replace_tree(agents_src, agents_dst)
else:
    clear(agents_dst)

# ------------------------------------------------- pi-subagents config
# pi-subagents reads its config (e.g. timeoutMs, the run deadline that is 30
# minutes by default) only from $HOME/.pi/agent/extensions/subagent/
# config.json, which is agent-controlled between runs. A
# subagent-config.json in the image's pi directory (from a layer) is merged
# into it at every run: the image's keys win, the agent's other keys are
# kept. Whatever is in its place that is not a regular file (a symlink, a
# directory) is replaced, never followed. Without one in the image, HOME's
# is left as it is.
sa_src = os.path.join(baked_dir, "subagent-config.json")
if os.path.isfile(sa_src):
    try:
        with open(sa_src) as f: sa_baked = json.load(f)
    except ValueError:
        sa_baked = None
    if not isinstance(sa_baked, dict):
        print(f"warn: {sa_src} is not a JSON object; pi-subagents config left as it is.",
              file=sys.stderr)
    else:
        sa_dir = os.path.join(home, ".pi", "agent", "extensions", "subagent")
        if os.path.islink(sa_dir) or (os.path.exists(sa_dir) and not os.path.isdir(sa_dir)):
            clear(sa_dir)
        os.makedirs(sa_dir, exist_ok=True)
        sa_dst = os.path.join(sa_dir, "config.json")
        sa = {}
        if os.path.isfile(sa_dst) and not os.path.islink(sa_dst):
            try:
                with open(sa_dst) as f: sa = json.load(f)
            except ValueError:
                pass
        else:
            clear(sa_dst)
        if not isinstance(sa, dict):
            sa = {}
        sa.update(sa_baked)
        tmp = sa_dst + ".tmp"
        clear(tmp)
        with open(tmp, "w") as f: json.dump(sa, f, indent=2)
        os.replace(tmp, sa_dst)

# ------------------------------------------------------ pi terminal UI
# pi's fullscreen TUI (its default) captures the mouse and copies a
# selection with wl-copy or OSC 52. The sandbox has no display for wl-copy,
# and OSC 52 works only where the terminal allows it (many do not, and the
# README advises turning it off), so copying mostly does nothing. Regular
# mode leaves selection and scrollback to the terminal. A mode chosen in pi
# (/settings) is kept.
ps = os.path.join(home, ".pi", "agent", "settings.json")
os.makedirs(os.path.dirname(ps), exist_ok=True)
try:
    with open(ps) as f: psd = json.load(f)
except (FileNotFoundError, ValueError):
    psd = {}
psd.setdefault("tuiMode", "regular")
with open(ps, "w") as f: json.dump(psd, f, indent=2)
PYEOF

# ------------------------------------------------ CA bundle (--ca-cert, -p)
# Two sources of CAs to trust on top of the system store:
#  - SBX_EXTRA_CA_PEM: the host's --ca-cert / SBX_CA_CERTS (validated there),
#    e.g. the root of a TLS-inspecting middlebox
#  - with -p, the external proxy's CA: when it is Burp Suite, every CONNECT
#    through it fails TLS verification unless Burp's self-signed CA is
#    trusted. Burp serves it at http://<proxy>/cert (DER; PEM accepted too).
#    The fetch bypasses the proxy env (--noproxy): the endpoint is served by
#    the listener itself, and sending it through the proxy would loop. Any
#    failure (no answer, not a certificate) is a silent skip: a non-Burp
#    external proxy needs no CA, and harrbjorn already proved the port
#    answers (fail-closed).
# The rootfs is read-only, so they are installed as a combined bundle
# (system store + CAs) in $HOME, fresh on every run — the file lives in
# agent-controlled storage and is never trusted stale — and every tool's CA
# variable points at it.
sys_bundle="${SBX_SYSTEM_CA_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}"
bundle="$HOME/.sbx-ca-bundle.pem"
extra="$(mktemp /tmp/sbx-ca-extra.XXXXXX 2>/dev/null || true)"
ca_msgs=""
if [ -n "$extra" ] && [ -n "${SBX_EXTRA_CA_PEM:-}" ]; then
    printf '%s\n' "$SBX_EXTRA_CA_PEM" >> "$extra"
    ca_msgs=">> extra CA installed ($(grep -c -- '-----BEGIN CERTIFICATE-----' "$extra") certificate(s) from the host)"
fi
if [ -n "$extra" ] && [ -n "${SBX_EXTERNAL_PROXY:-}" ]; then
    derfile="$(mktemp /tmp/sbx-ca.XXXXXX 2>/dev/null || true)"
    pemfile="$(mktemp /tmp/sbx-cacert.XXXXXX 2>/dev/null || true)"
    if [ -n "$derfile" ] && [ -n "$pemfile" ] && curl -fsS --noproxy '*' --max-time 10 \
        -o "$derfile" "${SBX_EXTERNAL_PROXY%/}/cert" 2>/dev/null \
       && { openssl x509 -inform DER -in "$derfile" -out "$pemfile" 2>/dev/null \
            || openssl x509 -inform PEM -in "$derfile" -out "$pemfile" 2>/dev/null; } \
       && cat "$pemfile" >> "$extra"; then
        ca_msgs="${ca_msgs:+$ca_msgs
}>> Burp CA installed from ${SBX_EXTERNAL_PROXY%/}/cert"
    fi
    rm -f "${derfile:-}" "${pemfile:-}"
fi
if [ -n "$ca_msgs" ] && cat "$sys_bundle" "$extra" > "$bundle" 2>/dev/null; then
    chmod 0600 "$bundle"
    export SSL_CERT_FILE="$bundle" REQUESTS_CA_BUNDLE="$bundle" NODE_EXTRA_CA_CERTS="$bundle" \
           CURL_CA_BUNDLE="$bundle" GIT_SSL_CAINFO="$bundle"
    printf '%s (SSL_CERT_FILE=%s)\n' "$ca_msgs" "$bundle" >&2
fi
# Chromium (Playwright) ignores those variables: on Linux it trusts the NSS
# store in $HOME/.pki/nssdb. The same CAs go in there, one entry each under
# harrbjorn's own nicknames (harrbjorn-ca-N). The store outlives the run in
# agent-controlled storage, so they are replaced on every run, and removed
# when the run has none; the agent's own entries are kept.
nssdir="$HOME/.pki/nssdb"
if command -v certutil >/dev/null 2>&1; then
    if [ -f "$nssdir/cert9.db" ]; then
        for nick in $(certutil -L -d "sql:$nssdir" 2>/dev/null \
                      | sed -n 's/^\(harrbjorn-ca-[0-9][0-9]*\)[[:space:]].*/\1/p'); do
            certutil -D -d "sql:$nssdir" -n "$nick" 2>/dev/null
        done
    fi
    if [ -n "$extra" ] && [ -s "$extra" ] && nsstmp="$(mktemp -d /tmp/sbx-nss.XXXXXX 2>/dev/null)"; then
        awk -v d="$nsstmp" '/-----BEGIN CERTIFICATE-----/ { n++; f = d "/" n ".pem" }
                            f { print > f }
                            /-----END CERTIFICATE-----/ { close(f); f = "" }' "$extra"
        mkdir -p "$nssdir"
        [ -f "$nssdir/cert9.db" ] || certutil -N -d "sql:$nssdir" --empty-password 2>/dev/null
        i=1
        while [ -f "$nsstmp/$i.pem" ]; do
            certutil -A -d "sql:$nssdir" -n "harrbjorn-ca-$i" -t "C,," -i "$nsstmp/$i.pem" 2>/dev/null \
              || echo "warn: CA $i not added to Chromium's NSS store ($nssdir)" >&2
            i=$((i + 1))
        done
        rm -rf "$nsstmp"
    fi
fi
rm -f "${extra:-}"

if [ "$#" -gt 0 ]; then
    exec "$@"
fi
exec bash
