#!/usr/bin/env bash
# Builds, signs (Developer ID), notarizes, staples, packages (.dmg), generates
# Sparkle's appcast.xml, and publishes a GitHub Release for Stacks (macOS).
#
# Usage:
#   ./scripts/release.sh <version> [build-number] [--skip-publish]
#
# Example:
#   ./scripts/release.sh 1.0.0
#   ./scripts/release.sh 1.0.1 4 --skip-publish

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

REPO="aaronarich/stacks"
SCHEME="Stacks"
PROJECT="Stacks.xcodeproj"
PBXPROJ="$PROJECT/project.pbxproj"
EXPORT_OPTIONS="Config/ExportOptions.plist"
NOTARY_PROFILE="${NOTARY_PROFILE:-StacksNotary}"
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-ed25519}"

usage() {
    echo "Usage: $0 <version> [build-number] [--skip-publish]" >&2
    exit 1
}

[[ $# -ge 1 ]] || usage

VERSION=""
BUILD_NUMBER=""
SKIP_PUBLISH=0

for arg in "$@"; do
    case "$arg" in
        --skip-publish)
            SKIP_PUBLISH=1
            ;;
        -h|--help)
            usage
            ;;
        *)
            if [[ -z "$VERSION" ]]; then
                VERSION="$arg"
            elif [[ -z "$BUILD_NUMBER" ]]; then
                BUILD_NUMBER="$arg"
            else
                usage
            fi
            ;;
    esac
done

[[ -n "$VERSION" ]] || usage

if [[ -z "$BUILD_NUMBER" ]]; then
    CURRENT_BUILD="$(grep -m1 'CURRENT_PROJECT_VERSION = ' "$PBXPROJ" | sed -E 's/.*= ([0-9]+);/\1/')"
    BUILD_NUMBER="$((CURRENT_BUILD + 1))"
fi

# Locate Sparkle's CLI tools from Xcode's resolved Swift packages.
GENERATE_APPCAST="$(find "$HOME/Library/Developer/Xcode/DerivedData" -path "*/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast" -type f 2>/dev/null | head -n 1 || true)"
if [[ -z "$GENERATE_APPCAST" ]]; then
    echo "Error: Sparkle's generate_appcast tool not found in DerivedData." >&2
    echo "Run: xcodebuild -resolvePackageDependencies -project $PROJECT -scheme $SCHEME" >&2
    exit 1
fi
SPARKLE_BIN_DIR="$(dirname "$GENERATE_APPCAST")"
GENERATE_KEYS="$SPARKLE_BIN_DIR/generate_keys"
SIGN_UPDATE="$SPARKLE_BIN_DIR/sign_update"

# Verify the Sparkle EdDSA signing key is present in this Mac's Keychain and matches Info.plist.
# Without it, generate_appcast silently emits an unsigned appcast.xml that Sparkle rejects.
INFO_PLIST="Config/Info.plist"
EXPECTED_ED_KEY="$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$INFO_PLIST" 2>/dev/null || true)"
if [[ -z "$EXPECTED_ED_KEY" ]]; then
    echo "Error: SUPublicEDKey is missing from $INFO_PLIST." >&2
    exit 1
fi
KEYCHAIN_ED_KEY="$("$GENERATE_KEYS" -p --account "$SPARKLE_ACCOUNT" 2>/dev/null || true)"
if [[ -z "$KEYCHAIN_ED_KEY" ]]; then
    echo "Error: Sparkle EdDSA private key (account '$SPARKLE_ACCOUNT') not found in login Keychain." >&2
    echo "Transfer it from a Mac that has it: generate_keys -x key.txt, then generate_keys -f key.txt here." >&2
    exit 1
fi
if [[ "$KEYCHAIN_ED_KEY" != "$EXPECTED_ED_KEY" ]]; then
    echo "Error: Keychain Sparkle EdDSA public key does not match SUPublicEDKey in $INFO_PLIST." >&2
    echo "  Keychain:   $KEYCHAIN_ED_KEY" >&2
    echo "  Info.plist: $EXPECTED_ED_KEY" >&2
    exit 1
fi

# Note if no local Developer ID cert is installed; Xcode automatic cloud signing still handles export.
if ! security find-identity -v -p codesigning | grep -q "Developer ID Application"; then
    echo "Note: No local 'Developer ID Application' cert in Keychain; relying on Xcode cloud-managed signing."
fi

# Verify notarytool keychain profile exists.
if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    echo "Error: notarytool keychain profile '$NOTARY_PROFILE' is not configured." >&2
    echo "Run once:" >&2
    echo "  xcrun notarytool store-credentials \"$NOTARY_PROFILE\" --apple-id <your-apple-id> --team-id <your-team-id> --password <app-specific-password>" >&2
    exit 1
fi

if [[ "$SKIP_PUBLISH" -eq 0 ]]; then
    if ! gh auth status >/dev/null 2>&1; then
        echo "Error: GitHub CLI (gh) is not authenticated. Run 'gh auth login'." >&2
        exit 1
    fi
fi

TAG="v${VERSION}"
DIST_DIR="$ROOT_DIR/build/release/$TAG"
ARCHIVE_PATH="$DIST_DIR/Stacks.xcarchive"
EXPORT_DIR="$DIST_DIR/export"
# Stage DMG outside iCloud-synced Desktop so fileprovider/FinderInfo xattrs don't enter the image.
DMG_STAGING="$(mktemp -d /tmp/stacks-dmg-staging.XXXXXX)"
trap 'rm -rf "$DMG_STAGING"' EXIT
DMG_PATH="$DIST_DIR/Stacks-${VERSION}.dmg"
APPCAST_DIR="$DIST_DIR/appcast"

rm -rf "$DIST_DIR"
mkdir -p "$EXPORT_DIR" "$APPCAST_DIR"

echo "==> Bumping version to $VERSION (build $BUILD_NUMBER)"
sed -i '' -E "s/MARKETING_VERSION = [^;]+;/MARKETING_VERSION = ${VERSION};/g" "$PBXPROJ"
sed -i '' -E "s/CURRENT_PROJECT_VERSION = [^;]+;/CURRENT_PROJECT_VERSION = ${BUILD_NUMBER};/g" "$PBXPROJ"

echo "==> Archiving Stacks (macOS Release)..."
xcodebuild archive \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -destination "generic/platform=macOS" \
    -configuration Release \
    -archivePath "$ARCHIVE_PATH" \
    -allowProvisioningUpdates

echo "==> Exporting Developer ID app..."
xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportPath "$EXPORT_DIR" \
    -exportOptionsPlist "$EXPORT_OPTIONS" \
    -allowProvisioningUpdates

APP_PATH="$EXPORT_DIR/Stacks.app"
if [[ ! -d "$APP_PATH" ]]; then
    echo "Error: Exported app not found at $APP_PATH" >&2
    exit 1
fi

echo "==> Creating $DMG_PATH..."
ditto --norsrc "$APP_PATH" "$DMG_STAGING/Stacks.app"
ln -s /Applications "$DMG_STAGING/Applications"
codesign --verify --deep --strict "$DMG_STAGING/Stacks.app"
hdiutil create \
    -volname "Stacks" \
    -srcfolder "$DMG_STAGING" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

echo "==> Submitting to Apple notarization service..."
xcrun notarytool submit "$DMG_PATH" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait

echo "==> Stapling notarization ticket..."
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"

echo "==> Generating signed Sparkle appcast.xml..."
cp "$DMG_PATH" "$APPCAST_DIR/"
"$GENERATE_APPCAST" \
    --account "$SPARKLE_ACCOUNT" \
    --download-url-prefix "https://github.com/${REPO}/releases/download/${TAG}/" \
    "$APPCAST_DIR"

APPCAST_PATH="$APPCAST_DIR/appcast.xml"
if [[ ! -f "$APPCAST_PATH" ]]; then
    echo "Error: appcast.xml was not generated." >&2
    exit 1
fi

ED_SIGNATURE="$(sed -nE 's/.*sparkle:edSignature="([^"]+)".*/\1/p' "$APPCAST_PATH" | head -n 1)"
if [[ -z "$ED_SIGNATURE" ]]; then
    echo "Error: appcast.xml is missing sparkle:edSignature; refusing to publish an unsigned update." >&2
    exit 1
fi
"$SIGN_UPDATE" --account "$SPARKLE_ACCOUNT" --verify "$DMG_PATH" "$ED_SIGNATURE"

echo ""
echo "Release artifacts ready:"
echo "  DMG:     $DMG_PATH"
echo "  Appcast: $APPCAST_PATH"

if [[ "$SKIP_PUBLISH" -eq 1 ]]; then
    echo ""
    echo "Skipped GitHub Release (--skip-publish)."
    exit 0
fi

echo "==> Tagging and publishing GitHub Release $TAG..."
git add "$PBXPROJ"
if ! git diff --cached --quiet; then
    git commit -m "Release $TAG (build $BUILD_NUMBER)"
fi
git tag -a "$TAG" -m "Stacks $VERSION"
git push origin HEAD
git push origin "$TAG"

gh release create "$TAG" \
    "$DMG_PATH" \
    "$APPCAST_PATH" \
    --repo "$REPO" \
    --title "Stacks $VERSION" \
    --generate-notes

echo ""
echo "Published https://github.com/${REPO}/releases/tag/${TAG}"
