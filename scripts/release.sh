#!/bin/bash
# Makes a release of immac: builds it, has Apple notarize it, packs immac.dmg and signs the update feed.
#
#   scripts/release.sh 1.1             makes everything in build/release and publishes nothing
#   scripts/release.sh 1.1 --publish   also puts it on GitHub Releases, where the site and the updater find it
#   scripts/release.sh 1.1 --replace   puts it in place of the 1.1 that is on GitHub Releases already
#   scripts/release.sh 1.1 --local     only tries the packing, signed for this Mac and without Apple
#
# Write what is new in release-notes/1.1.md first. The updater shows it.
# Needs Xcode signed in to the developer account, and the update key in the keychain (generate_keys --account immac).
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-}"
MODE="${2:-}"
REPO="itsyourstruly/Immac"
OUT="build/release"
ARCHIVE="$OUT/immac.xcarchive"
DERIVED="build/derived"
NOTES="release-notes/$VERSION.md"

fail() { echo "error: $*" >&2; exit 1; }

[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || fail "give a version, such as 1.1"
[[ "$MODE" == "" || "$MODE" == "--publish" || "$MODE" == "--replace" || "$MODE" == "--local" ]] || fail "unknown option $MODE"
[[ -f "$NOTES" ]] || fail "write $NOTES first"
if [[ "$MODE" != "--local" ]]; then
    # Xcode changes xcuserdata all the time, and it isn't part of the app
    [[ -z "$(git status --porcelain -- . ':!*xcuserdata*')" ]] || fail "commit your changes first, so the release matches the code"
fi
if [[ "$MODE" == "--publish" || "$MODE" == "--replace" ]]; then
    git fetch --quiet origin main
    [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || fail "push to main first"
    if gh release view "v$VERSION" --repo "$REPO" >/dev/null 2>&1; then
        [[ "$MODE" == "--replace" ]] || fail "v$VERSION is already released"
    else
        [[ "$MODE" == "--publish" ]] || fail "v$VERSION isn't released yet"
    fi
fi

if [[ "$(xcode-select -p)" == *CommandLineTools* ]]; then
    export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
fi

# The updater compares this number, so it has to grow with every release
BUILD="$(git rev-list --count HEAD)"

rm -rf "$OUT"
mkdir -p "$OUT/feed" "$OUT/disk"

echo "Building immac $VERSION ($BUILD)"
xcodebuild archive -quiet -project immac.xcodeproj -scheme immac -configuration Release \
    -destination "generic/platform=macOS" -derivedDataPath "$DERIVED" -archivePath "$ARCHIVE" \
    -allowProvisioningUpdates MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD"

export_options() {
    cat > "$OUT/export.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>method</key><string>$1</string>
    <key>destination</key><string>$2</string>
    <key>signingStyle</key><string>automatic</string>
</dict></plist>
PLIST
}

if [[ "$MODE" == "--local" ]]; then
    export_options debugging export
    xcodebuild -exportArchive -quiet -archivePath "$ARCHIVE" -exportPath "$OUT/app" -exportOptionsPlist "$OUT/export.plist"
else
    echo "Sending it to Apple to be notarized"
    export_options developer-id upload
    xcodebuild -exportArchive -quiet -archivePath "$ARCHIVE" -exportPath "$OUT/upload" \
        -exportOptionsPlist "$OUT/export.plist" -allowProvisioningUpdates
    # Fails until Apple is done, which mostly takes a few minutes
    for attempt in $(seq 1 60); do
        if xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$OUT/app" >"$OUT/notarize.log" 2>&1; then break; fi
        [[ "$attempt" -lt 60 ]] || { tail -5 "$OUT/notarize.log" >&2; fail "Apple didn't notarize it within 30 minutes, see $OUT/notarize.log"; }
        sleep 30
    done
    xcrun stapler validate "$OUT/app/immac.app"
    spctl --assess --type execute --verbose "$OUT/app/immac.app"
fi
codesign --verify --deep --strict "$OUT/app/immac.app"

echo "Packing immac.dmg"
ditto "$OUT/app/immac.app" "$OUT/disk/immac.app"
ln -s /Applications "$OUT/disk/Applications"
hdiutil create -quiet -volname immac -srcfolder "$OUT/disk" -fs APFS -format ULFO "$OUT/feed/immac.dmg"

cp "$NOTES" "$OUT/feed/immac.md"
"$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast" --account immac \
    --download-url-prefix "https://github.com/$REPO/releases/download/v$VERSION/" \
    --link "https://itsyourstruly.github.io/Immac/" --embed-release-notes "$OUT/feed"
grep -q "sparkle:edSignature" "$OUT/feed/appcast.xml" || fail "the update isn't signed"

if [[ "$MODE" == "--publish" ]]; then
    gh release create "v$VERSION" --repo "$REPO" --target "$(git rev-parse HEAD)" --title "immac $VERSION" \
        --notes-file "$NOTES" "$OUT/feed/immac.dmg" "$OUT/feed/appcast.xml"
elif [[ "$MODE" == "--replace" ]]; then
    # The feed goes last, because it describes the download. The tag stays on the first commit of this version.
    gh release upload "v$VERSION" --repo "$REPO" --clobber "$OUT/feed/immac.dmg"
    gh release upload "v$VERSION" --repo "$REPO" --clobber "$OUT/feed/appcast.xml"
    gh release edit "v$VERSION" --repo "$REPO" --notes-file "$NOTES"
else
    echo "Done, nothing published: $OUT/feed/immac.dmg and $OUT/feed/appcast.xml"
fi
