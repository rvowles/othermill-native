#!/bin/bash
# Builds Othermill.app for macOS.
#
#   ./make-app.sh                                   signed ad hoc, for this Mac
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" ./make-app.sh
#   SIGN_IDENTITY=... NOTARY_PROFILE=profile ./make-app.sh    also notarized
set -euo pipefail
cd "$(dirname "$0")"

(cd app && flutter build macos --release)

APP="Othermill.app"
rm -rf "$APP"
ditto "app/build/macos/Build/Products/Release/$APP" "$APP"

if [[ -n "${SIGN_IDENTITY:-}" && "$SIGN_IDENTITY" != "-" ]]; then
    sign() { codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$@"; }
    # From the inside out: the app's signature covers its frameworks.
    find "$APP/Contents/Frameworks" -depth 1 -print0 | while IFS= read -r -d '' item; do sign "$item"; done
    sign --entitlements app/macos/Runner/Release.entitlements "$APP"
    if [[ -n "${NOTARY_PROFILE:-}" ]]; then
        STAGE="$(mktemp -d)"
        trap 'rm -rf "$STAGE"' EXIT
        ditto -c -k --keepParent "$APP" "$STAGE/Othermill.zip"
        xcrun notarytool submit "$STAGE/Othermill.zip" --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$APP"
    fi
fi
codesign --verify --deep --strict "$APP"
echo "Built $APP"
