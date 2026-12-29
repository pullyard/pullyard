#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:?Usage: scripts/release.sh <version> [--publish]}"
VERSION="${VERSION#v}"
BUILD_NUMBER="$VERSION"

plutil -replace CFBundleShortVersionString -string "$VERSION" Resources/Info.plist
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" Resources/Info.plist

sed -i '' -E \
    -e "s/(data-version>Version )[0-9][0-9.]*/\1$VERSION/" \
    -e "s/(\"softwareVersion\": \")[^\"]*/\1$VERSION/" \
    -e "s/(\"dateModified\": \")[^\"]*/\1$(date +%F)/" \
    docs/index.html
sed -i '' -E "s/^- Latest version: .*/- Latest version: $VERSION ($(date '+%B %-d, %Y'))./" docs/llms.txt

UNIVERSAL=1 ./scripts/build.sh

APP="build/PullYard.app"
DMG="build/PullYard-$VERSION.dmg"
LATEST="build/PullYard.dmg"
rm -f "$DMG"
./scripts/make_dmg.sh "$APP" "$DMG"
cp "$DMG" "$LATEST"
echo "DMG: $DMG ($(du -h "$DMG" | cut -f1))"
SIG_ASSET=()
if grep -q 'static let publicKey = ""' Sources/PullYard/Features/Update/UpdateSignature.swift; then
    echo "warning: update signing is not set up (swift scripts/update_signing.swift keygen); publishing without $LATEST.sig" >&2
else
    swift scripts/update_signing.swift sign "$LATEST"
    SIG_ASSET=("$LATEST.sig")
fi

LEGACY_DIR="$(mktemp -d)"
trap 'rm -rf "$LEGACY_DIR"' EXIT
LEGACY="build/Shipyard.dmg"
ditto "$APP" "$LEGACY_DIR/Shipyard.app"
rm -f "$LEGACY"
./scripts/make_dmg.sh "$LEGACY_DIR/Shipyard.app" "$LEGACY"
echo "Legacy DMG for Shipyard updater: $LEGACY"

if [ "${2:-}" = "--publish" ]; then
    NOTES="Universal build (Apple Silicon + Intel), macOS 14.5+.

Install: open the DMG and drag **PullYard** to Applications. From now on, updates install right from **PullYard → Check for Updates…**

The app is not notarized. On first launch macOS will block it — open **System Settings → Privacy & Security** and click **Open Anyway** (the DMG has a *How to Install* guide), or run:
\`\`\`
xattr -dr com.apple.quarantine /Applications/PullYard.app
\`\`\`"
    gh release create "v$VERSION" "$DMG" "$LATEST" ${SIG_ASSET[@]+"${SIG_ASSET[@]}"} "$LEGACY" --title "PullYard $VERSION" --notes "$NOTES" --target "$(git rev-parse HEAD)" --prerelease --latest=false
    echo "v$VERSION is published as a pre-release, so no app offers it yet. Next:"
    echo "  1. Wait for the Windows and Linux workflows to attach their builds."
    echo "  2. scripts/sign_release.sh $VERSION"
    echo "  3. scripts/promote_release.sh $VERSION --check"
    echo "  4. scripts/promote_release.sh $VERSION"
fi
