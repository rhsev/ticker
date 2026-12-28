#!/bin/bash
# Builds the release archive for Apple Silicon: signed with Developer ID, notarized,
# ticket stapled. Publishes nothing. For local builds use build-app.sh.
#
#   bash release.sh          needs a clean tree with HEAD tagged v<version>
#   bash release.sh --test   skips that check, writes Ticker-v<version>-test.zip
#
# The version comes from Info.plist. Environment:
#   SIGN_IDENTITY    default "Developer ID Application"
#   NOTARY_PROFILE   keychain profile for notarytool, default "rhsev"
set -euo pipefail
cd "$(dirname "$0")"

IDENTITY="${SIGN_IDENTITY:-Developer ID Application}"
PROFILE="${NOTARY_PROFILE:-rhsev}"
VERSION=$(plutil -extract CFBundleShortVersionString raw Info.plist)
BUILD=$(plutil -extract CFBundleVersion raw Info.plist)

fail() { echo "release: $*" >&2; exit 1; }

[ "$VERSION" = "$BUILD" ] || fail "Info.plist has two versions: $VERSION and $BUILD"

SUFFIX=""
case "${1:-}" in
    --test) SUFFIX="-test" ;;
    "")
        [ -z "$(git status --porcelain)" ] || fail "working tree is not clean"
        git tag --points-at HEAD | grep -qx "v$VERSION" || fail "HEAD is not tagged v$VERSION"
        ;;
    *) fail "usage: release.sh [--test]" ;;
esac

ZIP="$PWD/Ticker-v$VERSION$SUFFIX.zip"

# Work in a temporary directory, so LaunchServices does not pick up a second
# bundle that claims the milan:// and ref:// schemes.
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/Ticker.app"

echo "→ building $VERSION"
swift build -c release --arch arm64 > "$WORK/build.log" 2>&1 \
    || { cat "$WORK/build.log" >&2; fail "build failed"; }

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --arch arm64 --show-bin-path)/ticker" "$APP/Contents/MacOS/ticker"
cp Info.plist "$APP/Contents/Info.plist"
cp icons/ticker.icns "$APP/Contents/Resources/ticker.icns"
xattr -cr "$APP"

echo "→ signing"
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"

echo "→ notarizing"
ditto -c -k --keepParent "$APP" "$WORK/submit.zip"
xcrun notarytool submit "$WORK/submit.zip" --keychain-profile "$PROFILE" \
    --wait --output-format json > "$WORK/notary.json" \
    || { cat "$WORK/notary.json" >&2; fail "notarization failed"; }
STATUS=$(plutil -extract status raw "$WORK/notary.json")
ID=$(plutil -extract id raw "$WORK/notary.json")
if [ "$STATUS" != "Accepted" ]; then
    xcrun notarytool log "$ID" --keychain-profile "$PROFILE" >&2 || true
    fail "notarization ended with $STATUS"
fi
xcrun stapler staple -q "$APP"

rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

# Check what is in the archive, not what was put into it.
echo "→ checking the archive"
mkdir "$WORK/check"
ditto -x -k "$ZIP" "$WORK/check"
OUT="$WORK/check/Ticker.app"
[ "$(plutil -extract CFBundleShortVersionString raw "$OUT/Contents/Info.plist")" = "$VERSION" ] \
    || fail "archive has the wrong version"
[ "$(lipo -archs "$OUT/Contents/MacOS/ticker")" = "arm64" ] || fail "archive is not arm64"
codesign --verify --strict "$OUT"
xcrun stapler validate -q "$OUT"
spctl --assess --type execute "$OUT"

echo "→ $ZIP"
echo "  notarization $ID"
echo "  sha256 $(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
