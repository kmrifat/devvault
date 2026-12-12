#!/usr/bin/env bash
# Checks that a desktop build has the team package, or doesn't (P8-18).
#
#   tool/release/check_team.sh with|without <build folder or .app>
#
# The package's entry point carries a marker string that ends up in the
# compiled Dart code.
set -euo pipefail

want="${1:?with or without}"
build="${2:?build folder}"
marker='devvault-team-build'

if [[ ! -e "$build" ]]; then
  echo "$build isn't there." >&2
  exit 1
fi
if LC_ALL=C grep -rqa -- "$marker" "$build"; then found=with; else found=without; fi
if [[ "$found" != "$want" ]]; then
  echo "::error::$build is built $found the team package, but should be $want it." >&2
  exit 1
fi
echo "$build is built $want the team package."
