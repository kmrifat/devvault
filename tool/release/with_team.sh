#!/usr/bin/env bash
# Adds the private team package to this checkout, for an official build
# (P8-18, ADR-0008 §12). The public app builds without it.
#
# packages/devvault_team must already hold a checkout of
# binary-castle/devvault-team at the commit in tool/release/team_ref: in CI,
# release.yml checks it out with a read-only deploy key. This script adds it
# to the workspace through pubspec_overrides.yaml, so neither pubspec.yaml
# nor pubspec.lock changes. Both paths are git-ignored.
#
# Build with:  flutter build <os> --release -t packages/devvault_team/lib/main.dart
#
# DEVVAULT_TEAM_ANY_REF=1 skips the check of the commit, for working on the
# package itself.
set -euo pipefail
cd "$(dirname "$0")/../.."

package=packages/devvault_team
if [[ ! -f "$package/lib/main.dart" ]]; then
  echo "$package isn't there. Check out binary-castle/devvault-team into it." >&2
  exit 1
fi

if [[ "${DEVVAULT_TEAM_ANY_REF:-}" != 1 ]]; then
  want="$(grep -v '^#' tool/release/team_ref | tr -d '[:space:]')"
  if [[ "$want" == none ]]; then
    echo "tool/release/team_ref is none: releases are the public app." >&2
    exit 1
  fi
  have="$(git -C "$package" rev-parse HEAD)"
  if [[ "$want" != "$have" ]]; then
    echo "$package is at $have, but tool/release/team_ref names $want." >&2
    exit 1
  fi
fi

# The public workspace list, plus the package.
members="$(awk '/^workspace:/{on=1;next} on&&/^  - /{print;next} on{exit}' pubspec.yaml)"
if [[ -z "$members" ]]; then
  echo "No workspace members found in pubspec.yaml." >&2
  exit 1
fi
{
  echo "# Written by tool/release/with_team.sh. Not committed."
  echo "workspace:"
  echo "$members"
  echo "  - $package"
} > pubspec_overrides.yaml

# Fails if the package brings a dependency the public lockfile doesn't have:
# what official builds depend on stays visible in this repository.
flutter pub get --enforce-lockfile
git diff --exit-code -- pubspec.yaml pubspec.lock
echo "Added $package. Build with -t $package/lib/main.dart"
