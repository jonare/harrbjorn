# harrbjorn code-agent sandbox: dev environment + agent CLIs (Claude Code,
# pi) for autonomous code agents. Intended to run with:
# --read-only --cap-drop ALL --security-opt no-new-privileges,
# non-privileged user 1000, tmpfs /tmp /var/tmp, /home/agent a per-session
# bind mount (sbx_sandbox_args in lib/main.sh).
# Base image pinned by digest; re-pin when the node line moves.
FROM node:22-bookworm-slim@sha256:efd0ab5780c2d9ab1f0f869571a00d5edb17793bff4cce4a2792e3eb0ffc7562

# Extra CAs (harrbjorn --ca-cert / SBX_CA_CERTS, e.g. behind a TLS-
# inspecting middlebox) arrive as the build secret sbx_ca: the HTTPS steps
# below trust it for their fetches only; it is never written to a layer.
# Without the secret the mount is empty and the steps run unchanged.
# The rootfs is read-only at runtime and the agent has no root, so what
# agents reach for in bash is installed here (tests/test-image-tools.sh).
# Debian names fd fdfind; the model types fd, hence the link. No ssh: it
# ignores HTTP_PROXY and the sandbox has no other way out (git uses HTTPS).
RUN --mount=type=secret,id=sbx_ca \
    apt-get update \
 && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        build-essential \
        make \
        g++ \
        gcc \
        python3 \
        python3-venv \
        python3-pip \
        python3-dev \
        openssl \
        ripgrep \
        fd-find \
        jq \
        procps \
        tree \
        xxd \
        tmux \
        strace \
        poppler-utils \
        file \
        vim \
        less \
        tar \
        unzip \
        zip \
        locales \
 && rm -rf /var/lib/apt/lists/* \
 && ln -s /usr/bin/fdfind /usr/local/bin/fd \
 && if [ -s /run/secrets/sbx_ca ]; then export NODE_EXTRA_CA_CERTS=/run/secrets/sbx_ca; fi \
 && npm install -g @anthropic-ai/claude-code@2.1.296 \
 && npm install -g --ignore-scripts @earendil-works/pi-coding-agent@1.3.0

# Pi extensions baked into the image: a space-separated list of pi package
# sources (npm:..., git:github.com/..., or plain npm package names). They are
# installed at build time straight into /usr/local/share/pi/agent/npm via
# PI_CODING_AGENT_DIR (no throwaway HOME + relocate: a cross-directory
# rename on this stack intermittently fails with ENOENT). The container
# filesystem is read-only at runtime, so that store stays pristine;
# /home/agent is a bind mount and the baked store never reaches the agent
# home directly — sbx-init.sh copies it into $HOME/.pi/agent/npm on each run,
# merging into any store the agent already has (the image is the source of
# truth: extensions the agent removed are re-seeded on the next run, like the
# model config). To add an extension, append it here and rebuild.
# Each source pinned to an exact version (tests/test-image-pins.sh): the
# packages install as root with lifecycle scripts and run with the agent's
# rights. Bump deliberately.
ARG PI_EXTENSIONS=npm:pi-subagents@0.90.0
RUN --mount=type=secret,id=sbx_ca \
    if [ -s /run/secrets/sbx_ca ]; then \
      cat /etc/ssl/certs/ca-certificates.crt /run/secrets/sbx_ca > /tmp/sbx-ca.pem \
      && export NODE_EXTRA_CA_CERTS=/run/secrets/sbx_ca GIT_SSL_CAINFO=/tmp/sbx-ca.pem; \
    fi \
 && for src in $PI_EXTENSIONS; do PI_CODING_AGENT_DIR=/usr/local/share/pi/agent pi install "$src"; done \
 && rm -rf /root/.npm /root/.pi /tmp/sbx-ca.pem

# Headless browser for pages whose content JS builds (SPAs): Playwright and
# the Chromium headless shell of its own version (a distro chromium drifts
# from the build Playwright is made for). The browser is baked here, outside
# HOME: the rootfs is read-only at runtime and HOME is a bind mount, so it
# cannot be downloaded in a session. NODE_PATH lets a script in /work
# require('playwright') from the global modules. Chromium ignores
# SSL_CERT_FILE and trusts the NSS store in HOME, so sbx-init.sh puts the
# extra CAs there with certutil (libnss3-tools). Playwright runs Chromium
# with --no-sandbox: its sandbox needs user namespaces, which the sandbox
# does not grant; the container is the boundary.
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright \
    NODE_PATH=/usr/local/lib/node_modules
RUN --mount=type=secret,id=sbx_ca \
    if [ -s /run/secrets/sbx_ca ]; then export NODE_EXTRA_CA_CERTS=/run/secrets/sbx_ca; fi \
 && apt-get update \
 && apt-get install -y --no-install-recommends libnss3-tools \
 && npm install -g playwright@1.65.2 \
 && playwright install --with-deps --only-shell chromium \
 && rm -rf /var/lib/apt/lists/* /root/.npm

# The base image ships only the POSIX/C locale (LC_CTYPE=POSIX, single-byte),
# which mis-handles the multi-byte UTF-8 a Norwegian keyboard emits for
# å/ø/æ in interactive mode. Generate a Norwegian UTF-8 locale plus a neutral
# en_US.UTF-8 fallback, and default to Norwegian. SBX_LOCALE overrides it
# (sbx_load_config in lib/main.sh); it must be one of the locales generated here.
RUN printf 'nb_NO.UTF-8 UTF-8\nen_US.UTF-8 UTF-8\n' >> /etc/locale.gen \
 && locale-gen

ENV LANG=nb_NO.UTF-8

# git on the host's checkouts. keep-id gives every mounted file the agent's
# uid/gid (1000), while the index has the host's: with git's default
# core.checkStat every tracked file looks changed, and git status / git
# diff re-hash the whole tree. In a read-only mount (/ro) git cannot write
# the refreshed index, so every call starts over — 85 s per git status in a
# 93k-file repo under krun, against 0.4 s on the host. checkStat=minimal
# compares only mtime, size and mode. Under /ro git status also skips the
# walk for untracked files (20 s there; -unormal still shows them): the
# untracked cache cannot be written there either.
RUN git config --system core.checkStat minimal \
 && git config --system includeIf.gitdir:/ro/.path /etc/gitconfig-ro \
 && git config --file /etc/gitconfig-ro status.showUntrackedFiles no

# node:slim already provides uid 1000 (the 'node' user); rename it so the
# sandbox user has a stable name regardless of the base image's choice.
RUN usermod -l agent -d /home/agent -m node

# Init step: pre-seeds $HOME with Claude Code and pi state before exec'ing
# the command (see sbx-init.sh). Seeding happens inside the container, never
# the host: between runs the agent owns the agent-HOME bind mount and can
# plant symlinks in it, which a host-side seeder would follow.
COPY sbx-init.sh /usr/local/bin/sbx-init.sh
RUN chmod 755 /usr/local/bin/sbx-init.sh

WORKDIR /work
USER agent
ENTRYPOINT ["/usr/local/bin/sbx-init.sh"]
CMD ["bash"]
