#!/usr/bin/env bash
# Prints the CHANGELOG.md section for one version, from the commits since the tag before it.
#
#   .github/scripts/changelog-section.sh 0.11.1            # v0.11.0..HEAD, dated today
#   .github/scripts/changelog-section.sh 0.11.0 v0.10.3 v0.11.0   # between two tags, dated as the second
#
# main is one commit per change (pull requests are squash-merged), and their first lines say what
# changed for the person who uses it, so the section is those lines, sorted by kind. Read it over
# before it goes in: it is the release's notes too (Release.yml takes them from CHANGELOG.md, and
# refuses to release a version that has no section).
set -euo pipefail
version=${1:?usage: changelog-section.sh <version> [<from-tag> [<to-ref>]]}
to=${3:-HEAD}
from=${2:-$(git describe --tags --abbrev=0 --match 'v*' "$to^" 2>/dev/null || git describe --tags --abbrev=0 --match 'v*')}
repo=https://github.com/GroupTherapyOrg/SpaceStation.jl
if [ "$to" = HEAD ]; then day=$(date +%Y-%m-%d); else day=$(git log -1 --format=%cs "$to"); fi

printf '## [%s](%s/compare/%s...v%s) (%s)\n' "$version" "$repo" "$from" "$version" "$day"
section() { # section <title> <prefix pattern>
    lines=$(git log --reverse --format='%s' "$from..$to" | grep -E "^($2)(\([^)]*\))?!?: " | grep -v -E '^chore(\([^)]*\))?: release' || true)
    [ -n "$lines" ] || return 0
    printf '\n### %s\n\n' "$1"
    printf '%s\n' "$lines" | sed -E -e 's/^[a-z]+(\([^)]*\))?!?: //' \
        -e "s|\(#([0-9]+)\)\$|([#\1]($repo/pull/\1))|" -e 's/^/* /'
}
section "Features" "feat"
section "Bug Fixes" "fix"
section "Performance" "perf"
section "Documentation" "docs"
