#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."

KEYCHAIN_SERVICE=${PULLYARD_TF_SERVICE:-PULLYARD_TF}
apple_id=$(security find-generic-password -s "$KEYCHAIN_SERVICE" 2>/dev/null | sed -nE 's/^ *"acct"<blob>="(.*)"$/\1/p' || true)
client_id="${PULLYARD_GITHUB_CLIENT_ID:-$(cat ../.github-oauth-client-id 2>/dev/null || true)}"

cur=$(grep -m1 -E '^    CURRENT_PROJECT_VERSION: "[0-9]+"$' project.yml | grep -oE '"[0-9]+"' | tr -d '"')
next=$((cur + 1))
sed -i '' -E "s/^(    CURRENT_PROJECT_VERSION: )\"$cur\"$/\1\"$next\"/" project.yml
echo "Build number: $cur -> $next"

mkdir -p build
xcodegen generate >/dev/null
rm -rf build/PullYardMobile.xcarchive build/upload build/upload-xcode
xcodebuild -project PullYardMobile.xcodeproj -scheme PullYardMobile -configuration Release \
    -destination 'generic/platform=iOS' -archivePath build/PullYardMobile.xcarchive \
    -derivedDataPath build/dd-archive PY_GITHUB_CLIENT_ID="$client_id" archive > build/archive.log 2>&1 \
    || { grep -E 'error:' build/archive.log | head -20; echo "ARCHIVE FAILED (build/archive.log)"; exit 1; }

xcodebuild -exportArchive -archivePath build/PullYardMobile.xcarchive \
    -exportOptionsPlist scripts/ExportOptions-Export.plist -exportPath build/upload \
    > build/export.log 2>&1 \
    || { grep -iE 'error' build/export.log; echo "EXPORT FAILED (build/export.log)"; exit 1; }

ipa=$(ls build/upload/*.ipa | head -1)
uploaded=false
if [[ "$apple_id" == *@* ]] && TF_PW=$(security find-generic-password -s "$KEYCHAIN_SERVICE" -w 2>/dev/null); then
    export TF_PW
    if xcrun altool --upload-app -f "$ipa" -t ios -u "$apple_id" -p @env:TF_PW > build/upload.log 2>&1; then
        uploaded=true
    else
        grep -iE 'error' build/upload.log | head -3
        echo "altool upload failed — falling back to the Xcode account"
    fi
    unset TF_PW
fi
if ! $uploaded; then
    xcodebuild -exportArchive -archivePath build/PullYardMobile.xcarchive \
        -exportOptionsPlist scripts/ExportOptions-Upload.plist -exportPath build/upload-xcode \
        -allowProvisioningUpdates > build/upload.log 2>&1 \
        || { grep -iE 'error' build/upload.log; echo "UPLOAD FAILED (build/upload.log)"; exit 1; }
fi
echo "Uploaded build $next — appears in TestFlight after processing (~5-15 min)."
