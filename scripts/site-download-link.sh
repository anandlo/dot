#!/usr/bin/env bash
#
# Point the site's Download links at this version's disk image.
#
# index.html names one release's DMG. When the page loads it asks the GitHub API
# for the newest disk image and links to that instead, so the named file is what
# a visitor gets only when that request fails, and it has to be a file that
# exists. Run this once the release for VERSION is public, then commit
# index.html. It refuses while the disk image cannot be downloaded, so the site
# never links to a release that is still being built.
set -euo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/config.sh
. "$PROJECT_DIR/scripts/config.sh"

VERSION="$MARKETING_VERSION"
SITE="$PROJECT_DIR/index.html"
LINK_PATTERN='releases/download/v[^/"]*/Dot-[^/"]*-arm64\.dmg'
NEW_LINK="releases/download/v$VERSION/Dot-$VERSION-arm64.dmg"
DMG_URL="https://github.com/anandlo/dot/$NEW_LINK"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# The version is put into a URL and a sed replacement, so it may only hold the
# characters release.sh allows in an artifact name.
case "$VERSION" in
  *[!0-9A-Za-z.-]*) fail "VERSION contains a character that cannot appear in an artifact name: $VERSION" ;;
esac

# How many times a file holds a match; grep's flags pick regex or literal.
count() { { grep -o "$1" "$2" "$3" || true; } | wc -l | tr -d ' '; }

BEFORE="$(count -E "$LINK_PATTERN" "$SITE")"
# One Download link in the nav and one under the hero.
[ "$BEFORE" = 2 ] || fail "index.html should link a release disk image twice (nav and hero), found $BEFORE"
NEW_FIELD="\"softwareVersion\":\"$VERSION\""
if [ "$(count -F "$NEW_LINK" "$SITE")" = "$BEFORE" ] && [ "$(count -F "$NEW_FIELD" "$SITE")" = 1 ]; then
  log "index.html already downloads Dot $VERSION"
  exit 0
fi

curl --fail --silent --show-error --head --location --max-time 30 --output /dev/null "$DMG_URL" \
  || fail "$DMG_URL cannot be downloaded: publish the release for $VERSION first"

UPDATED="$(mktemp)"
trap 'rm -f "$UPDATED"' EXIT
sed -E \
  -e "s#$LINK_PATTERN#$NEW_LINK#g" \
  -e "s#\"softwareVersion\":\"[^\"]*\"#\"softwareVersion\":\"$VERSION\"#" \
  "$SITE" > "$UPDATED"

[ "$(count -F "$NEW_LINK" "$UPDATED")" = "$BEFORE" ] \
  || fail "rewriting the links left one that does not name $VERSION"
[ "$(count -F "$NEW_FIELD" "$UPDATED")" = 1 ] \
  || fail "index.html needs exactly one softwareVersion field to set to $VERSION"
# Written in place rather than moved, so index.html keeps its mode.
cat "$UPDATED" > "$SITE"

log "index.html now downloads Dot $VERSION"
log "Commit it: git commit -m \"site: download Dot $VERSION\" index.html"
