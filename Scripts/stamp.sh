#!/usr/bin/env bash
# Records in an app that is being put together which code it was made from. bundle.sh and dmg.sh run it.
#   Scripts/stamp.sh <app> <when the build started, in seconds since 1970>
# The commit gets a "+" if files were changed since. The branch is left out of a release, which is built from its tag.
set -euo pipefail
cd "$(dirname "$0")/.."
PLIST="$1/Contents/Info.plist"
plutil -insert AMBuilt -integer "$2" "$PLIST"
COMMIT="$(git rev-parse --short=7 HEAD 2>/dev/null)" || exit 0 # a download without its history
TAG="v$(plutil -extract CFBundleShortVersionString raw -o - "$PLIST")"
[ -z "$(git status --porcelain)" ] || COMMIT="$COMMIT+"
plutil -insert AMCommit -string "$COMMIT" "$PLIST"
if [[ "$COMMIT" == *+ ]] || ! git tag --points-at HEAD | grep -qxF "$TAG"; then
  plutil -insert AMBranch -string "$(git branch --show-current)" "$PLIST"
fi
