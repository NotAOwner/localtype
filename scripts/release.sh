#!/bin/bash
# Builds, signs (Developer ID + notarization by default, or ad hoc with --adhoc), and publishes the release ZIP on GitHub.
# Usage:
#   SIGN_ID="Developer ID Application: …" NOTARY_PROFILE=localtype scripts/release.sh <version> <notes.md>
#   scripts/release.sh --adhoc <version> <notes.md>
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "release: $*" >&2; exit 1; }

ADHOC=0
if [ "${1:-}" = "--adhoc" ]; then
  ADHOC=1
  shift
fi

VERSION="${1:-}"; NOTES="${2:-}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "give a version like 0.3.10"
[ -f "$NOTES" ] || fail "notes file '$NOTES' not found"
if [ "$ADHOC" -eq 0 ]; then
  [[ "${SIGN_ID:-}" == "Developer ID Application: "* ]] || fail "set SIGN_ID to the full Developer ID Application identity (or pass --adhoc)"
  [[ -n "${NOTARY_PROFILE:-}" ]] || fail "set NOTARY_PROFILE to the notarytool Keychain profile (or pass --adhoc)"
fi
command -v gh >/dev/null || fail "needs the GitHub CLI (gh), logged in"
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
[ "$BRANCH" = "main" ] || [ "$ADHOC" -eq 1 ] || fail "run it on main"
[ -z "$(git status --porcelain)" ] || fail "the working tree has uncommitted changes"
git fetch -q origin
[ "$(git rev-parse HEAD)" = "$(git rev-parse "origin/$BRANCH")" ] || fail "$BRANCH isn't in sync with origin/$BRANCH"
! gh release view "v$VERSION" >/dev/null 2>&1 || fail "v$VERSION already exists"

if [ "$(cat VERSION)" != "$VERSION" ]; then
  echo "$VERSION" > VERSION
  git commit -q -m "Version $VERSION" VERSION
  git push -q origin "$BRANCH"
fi

if [ "$ADHOC" -eq 1 ]; then
  SIGN_ID=- LOCALTYPE_DISTRIBUTION_SIGNING=0 LOCALTYPE_APP_PATH=LocalType.app ./build.sh
  SIG=$(codesign -dv LocalType.app 2>&1)
  [[ "$SIG" == *"Signature=adhoc"* ]] || fail "the build isn't ad hoc signed"
else
  SIGN_ID="$SIGN_ID" LOCALTYPE_DISTRIBUTION_SIGNING=1 LOCALTYPE_APP_PATH=LocalType.app ./build.sh
  SIG=$(codesign -dvv LocalType.app 2>&1)
  [[ "$SIG" == *"Authority=Developer ID Application: "* ]] || fail "the build needs a Developer ID signature"
fi
codesign --verify --deep --strict LocalType.app || fail "the signature doesn't verify"
[ "$(defaults read "$PWD/LocalType.app/Contents/Info" CFBundleShortVersionString)" = "$VERSION" ] || fail "built version mismatch"
for s in "$HOME/" "$(git config user.email || true)"; do
  [ -n "$s" ] && grep -rqaF -- "$s" LocalType.app && fail "LocalType.app contains '$s'; not publishing"
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [ "$ADHOC" -eq 0 ]; then
  ditto -c -k --sequesterRsrc --keepParent LocalType.app "$work/LocalType.zip"
  xcrun notarytool submit "$work/LocalType.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple LocalType.app
  xcrun stapler validate LocalType.app
fi

DIST=.build/dist; mkdir -p "$DIST"
ZIP="$DIST/LocalType-$VERSION.zip"
rm -f "$ZIP" "$ZIP.sha256"
ditto -c -k --sequesterRsrc --keepParent LocalType.app "$ZIP"
SHA=$(shasum -a 256 "$ZIP" | awk '{print $1}')
echo "$SHA  LocalType-$VERSION.zip" > "$ZIP.sha256"

BODY="$work/notes.md"
{
  cat "$NOTES"
  if [ "$ADHOC" -eq 1 ]; then
    printf '\n\nThis release uses ad hoc signing. macOS may ask you to grant Accessibility and Screen Recording again.'
  fi
  printf '\n\nSHA-256 of the zip: `%s`\n' "$SHA"
} > "$BODY"
gh release create "v$VERSION" "$ZIP" "$ZIP.sha256" --target "$(git rev-parse HEAD)" --title "LocalType $VERSION" --notes-file "$BODY"
echo "Published LocalType $VERSION ($SHA)"
