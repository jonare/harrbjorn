#!/usr/bin/env bash
# tests/test-image-tools.sh — tools the agents expect in the code image.
#
# pi uses rg and fd from PATH (fd also as Debian's fdfind) and otherwise
# downloads them from GitHub releases on first use. With them in the image
# the session need not open GitHub for that (without --net only the model
# is reachable). The rest are what agents reach for in bash: the rootfs is
# read-only and the agent runs without root, so it cannot apt-get them
# during a session. Debian names fd fdfind; the model types fd, so the image
# links it. ssh is left out: it ignores HTTP_PROXY and the sandbox has no
# other way out, so it would only offer the agent a dead end.
# tests/test-cli-integration.sh checks the built images' PATH.
# Run: bash tests/test-image-tools.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

dockerfile="$(<"$T_REPO/code/Dockerfile")"
apt="$(sed -n '/apt-get install/,/rm -rf \/var\/lib\/apt\/lists/p' <<< "$dockerfile")"
for pkg in ripgrep fd-find jq procps tree xxd tmux strace poppler-utils; do
  assert_match "code/Dockerfile installs $pkg" "(^|[[:space:]])$pkg([[:space:]]|\\\\|$)" "$apt"
done
assert_match "code/Dockerfile links fd to fdfind" 'ln -s /usr/bin/fdfind /usr/local/bin/fd([[:space:]]|\\|$)' "$dockerfile"
assert_no_match "code/Dockerfile does not install openssh-client" "(^|[[:space:]])openssh-client([[:space:]]|\\\\|$)" "$apt"

# A headless browser for pages whose content JS builds (SPAs): Playwright
# with its own Chromium headless shell. The browser is baked at build time
# to a fixed path outside HOME (the rootfs is read-only, HOME is a bind
# mount), and NODE_PATH lets a script in /work require('playwright') from
# the global modules. certutil (libnss3-tools): Chromium trusts the NSS
# store, not SSL_CERT_FILE, so sbx-init.sh puts the extra CAs there.
# pentest builds FROM code, so both images get it.
assert_match "code/Dockerfile installs playwright" 'npm install -g [^\\]*playwright@' "$dockerfile"
assert_match "code/Dockerfile installs Chromium's headless shell with its deps" \
  'playwright install --with-deps --only-shell chromium([[:space:]]|\\|$)' "$dockerfile"
assert_match "code/Dockerfile bakes the browser outside HOME" \
  '(^|[[:space:]])PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright([[:space:]]|\\|$)' "$dockerfile"
assert_match "code/Dockerfile puts the global modules on NODE_PATH" \
  '(^|[[:space:]])NODE_PATH=/usr/local/lib/node_modules([[:space:]]|\\|$)' "$dockerfile"
assert_match "code/Dockerfile installs certutil" "(^|[[:space:]])libnss3-tools([[:space:]]|\\\\|$)" "$dockerfile"

# git on mounted checkouts: keep-id gives the files another uid/gid than the
# index has, so with the default core.checkStat every git status re-hashes
# the tree, and under /ro it cannot save the result. The image's system
# config compares only mtime, size and mode, and under /ro git status skips
# the untracked walk.
assert_match "code/Dockerfile sets core.checkStat minimal" \
  'git config --system core\.checkStat minimal([[:space:]]|\\|$)' "$dockerfile"
assert_match "code/Dockerfile includes a config for repos under /ro" \
  'git config --system includeIf\.gitdir:/ro/\.path /etc/gitconfig-ro([[:space:]]|\\|$)' "$dockerfile"
assert_match "code/Dockerfile skips untracked files under /ro" \
  'git config --file /etc/gitconfig-ro status\.showUntrackedFiles no([[:space:]]|\\|$)' "$dockerfile"

t_summary
