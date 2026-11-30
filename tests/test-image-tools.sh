#!/usr/bin/env bash
# tests/test-image-tools.sh — tools the agents expect in the code image.
#
# pi uses rg and fd from PATH (fd also as Debian's fdfind) and otherwise
# downloads them from GitHub releases on first use. With them in the image
# the session need not open GitHub for that (without --net only the model
# is reachable).
# Run: bash tests/test-image-tools.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

apt="$(sed -n '/apt-get install/,/rm -rf \/var\/lib\/apt\/lists/p' "$T_REPO/code/Dockerfile")"
for pkg in ripgrep fd-find; do
  assert_match "code/Dockerfile installs $pkg" "(^|[[:space:]])$pkg([[:space:]]|\\\\|$)" "$apt"
done

t_summary
