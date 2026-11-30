#!/usr/bin/env bash
# tests/run-unit.sh — run every unit test: tests/test-*.sh except
# *-integration.sh, and the Python tests (tests/test_*.py). No podman, no
# network.
# Run: bash tests/run-unit.sh
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
failed=()
for t in tests/test-*.sh; do
  [[ "$t" == *-integration.sh ]] && continue
  echo "=== $t"
  bash "$t" || failed+=("$t")
done
echo "=== tests/test_*.py"
python3 -m unittest discover -s tests -p 'test_*.py' || failed+=("tests/test_*.py")
echo
if (( ${#failed[@]} )); then
  echo "FAILED: ${failed[*]}"
  exit 1
fi
echo "all unit tests passed"
