#!/bin/zsh
# Copies the formula that the release workflow attached to a release (xq.rb) into a checkout of the tap
# freddi-kit/homebrew-xq, and shows the change. It does not commit or push: check the diff, then do that yourself.
#
#   scripts/update-tap.sh 0.5.0 ../homebrew-xq
set -eu

if (( $# != 2 )); then
  echo "usage: scripts/update-tap.sh <version> <checkout of freddi-kit/homebrew-xq>" >&2
  exit 2
fi
VERSION="$1"
TAP="$2"
[[ "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || { echo "not a version: $VERSION" >&2; exit 2; }
[[ -d "$TAP/.git" && -d "$TAP/Formula" ]] || { echo "not a checkout of the tap (no .git or Formula/): $TAP" >&2; exit 2; }

# Download next to the tap's formula, then move it in place, so a failed download leaves the old formula alone
NEW="$TAP/Formula/.xq.rb.new"
gh release download "v$VERSION" --repo freddi-kit/xq --pattern xq.rb --output "$NEW" --clobber
grep -qF "version \"$VERSION\"" "$NEW" || { rm -f "$NEW"; echo "the downloaded xq.rb is not for $VERSION" >&2; exit 1; }
ruby -c "$NEW" > /dev/null
mv -f "$NEW" "$TAP/Formula/xq.rb"
git -C "$TAP" --no-pager diff --stat
git -C "$TAP" --no-pager diff
echo "Updated $TAP/Formula/xq.rb to $VERSION. Commit and push it when the diff looks right."
