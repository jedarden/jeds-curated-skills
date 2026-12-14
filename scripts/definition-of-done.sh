#!/usr/bin/env bash
#
# definition-of-done.sh - The repo's single verification entry point
#
# Runs the three suites the pre-commit hook runs. Exists so a clean extraction
# of a commit (and NEEDLE's close gate, which re-runs only known commands) can
# verify this shell repository with one command.
#
# Usage: scripts/definition-of-done.sh [--fast]
#   --fast is accepted for callers that pass it; no suite is skipped.
#
# Exit codes: 0 all suites passed, 1 a suite failed, 2 bad usage.

set -euo pipefail

if (( $# > 1 )) || [[ $# -eq 1 && "$1" != "--fast" ]]; then
  echo "usage: ${0##*/} [--fast]" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

for suite in validate-skills test-root-scripts test-script-fixtures; do
  bash "$root/scripts/$suite.sh" || {
    echo "definition-of-done: scripts/$suite.sh failed" >&2
    exit 1
  }
done
