#!/usr/bin/env bash
# Builds ClipDeck for the Mac App Store: a sandboxed, universal app signed for
# distribution, wrapped in a signed installer package for App Store Connect.
set -euo pipefail

APP_NAME="ClipDeck"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
INFO_TEMPLATE="$ROOT_DIR/script/ClipDeck-Info.plist"
BASE_ENTITLEMENTS="$ROOT_DIR/script/ClipDeck-AppStore.entitlements"
OUTPUT_DIRECTORY="$ROOT_DIR/dist/app-store"
PLIST_BUDDY="/usr/libexec/PlistBuddy"

usage() {
  cat >&2 <<EOF
usage: $0 <Mac App Store provisioning profile>

The signing identities are looked up in your keychain by the profile's team.
If more than one matches, choose by name with:
  CLIPDECK_APP_SIGNING_IDENTITY        "Apple Distribution: Name (TEAMID)"
  CLIPDECK_INSTALLER_SIGNING_IDENTITY  "3rd Party Mac Developer Installer: Name (TEAMID)"
Set both to "-" for a local dry run: an ad-hoc signed app in an unsigned
package, which App Store Connect rejects.
EOF
  exit 2
}

fail() {
  echo "error: $*" >&2
  exit 1
}

plist_value() {
  "$PLIST_BUDDY" -c "Print :$2" "$1" 2>/dev/null
}

[[ $# -eq 1 ]] || usage
PROFILE="$1"
[[ -f "$PROFILE" ]] || fail "provisioning profile not found: $PROFILE"

WORK_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/clipdeck-app-store.XXXXXX")"
trap 'rm -rf "$WORK_DIRECTORY"' EXIT

BUNDLE_IDENTIFIER="$(plist_value "$INFO_TEMPLATE" CFBundleIdentifier)"
VERSION="$(plist_value "$INFO_TEMPLATE" CFBundleShortVersionString)"
BUILD_NUMBER="$(plist_value "$INFO_TEMPLATE" CFBundleVersion)"

# 1. The profile must be a current Mac App Store profile for this app.
DECODED_PROFILE="$WORK_DIRECTORY/profile.plist"
/usr/bin/security cms -D -i "$PROFILE" -o "$DECODED_PROFILE" 2>/dev/null \
  || fail "could not read $PROFILE; download it again from the Apple Developer website"
PROFILE_NAME="$(plist_value "$DECODED_PROFILE" Name || true)"
TEAM_ID="$(plist_value "$DECODED_PROFILE" TeamIdentifier:0 || true)"
APP_ID_PREFIX="$(plist_value "$DECODED_PROFILE" ApplicationIdentifierPrefix:0 || true)"
PROFILE_APP_ID="$(plist_value "$DECODED_PROFILE" Entitlements:com.apple.application-identifier || true)"
APPLICATION_IDENTIFIER="$APP_ID_PREFIX.$BUNDLE_IDENTIFIER"

[[ -n "$TEAM_ID" && -n "$APP_ID_PREFIX" && -n "$PROFILE_APP_ID" ]] \
  || fail "$PROFILE has no team or application identifier"

PLATFORMS="$(plist_value "$DECODED_PROFILE" Platform || true)"
grep -Eq '^[[:space:]]*OSX$' <<<"$PLATFORMS" \
  || fail "\"$PROFILE_NAME\" is not a macOS profile"

# Development profiles list devices; Developer ID profiles cover all devices.
if plist_value "$DECODED_PROFILE" ProvisionedDevices >/dev/null \
  || plist_value "$DECODED_PROFILE" ProvisionsAllDevices >/dev/null; then
  fail "\"$PROFILE_NAME\" is a development or Developer ID profile; create a Mac App Store Connect distribution profile instead"
fi

EXPIRATION="$(/usr/bin/plutil -extract ExpirationDate raw -o - "$DECODED_PROFILE" 2>/dev/null || true)"
[[ -n "$EXPIRATION" && "$EXPIRATION" > "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ]] \
  || fail "\"$PROFILE_NAME\" expired on $EXPIRATION; renew it on the Apple Developer website"

case "$PROFILE_APP_ID" in
  "$APPLICATION_IDENTIFIER" | "$APP_ID_PREFIX.*")
    ;;
  *)
    fail "\"$PROFILE_NAME\" is for $PROFILE_APP_ID, but ClipDeck needs $APPLICATION_IDENTIFIER"
    ;;
esac

# 2. Signing identities: an explicit choice, or the only match for the team.
find_identity() {
  local policy="$1" kinds="$2" description="$3" variable="$4"
  local listing matches count
  listing="$(/usr/bin/security find-identity -v -p "$policy" 2>/dev/null || true)"
  matches="$(sed -nE "s/^ *[0-9]+\) [0-9A-F]{40} \"(($kinds): .* \($TEAM_ID\))\"$/\1/p" <<<"$listing" | sort -u)"
  count="$(grep -c . <<<"$matches" || true)"
  if [[ "$count" -eq 1 ]]; then
    echo "$matches"
    return
  fi
  if [[ "$count" -eq 0 ]]; then
    echo "error: no valid $description certificate for team $TEAM_ID in your keychain." >&2
    echo "       Create one under Certificates on the Apple Developer website and install it." >&2
  else
    echo "error: more than one $description certificate matches team $TEAM_ID:" >&2
    sed 's/^/         /' <<<"$matches" >&2
    echo "       Choose one with $variable." >&2
  fi
  exit 1
}

APP_IDENTITY="${CLIPDECK_APP_SIGNING_IDENTITY:-}"
if [[ -z "$APP_IDENTITY" ]]; then
  APP_IDENTITY="$(find_identity codesigning \
    "Apple Distribution|3rd Party Mac Developer Application" \
    "Apple Distribution" CLIPDECK_APP_SIGNING_IDENTITY)"
fi
INSTALLER_IDENTITY="${CLIPDECK_INSTALLER_SIGNING_IDENTITY:-}"
if [[ -z "$INSTALLER_IDENTITY" ]]; then
  INSTALLER_IDENTITY="$(find_identity basic \
    "3rd Party Mac Developer Installer|Mac Installer Distribution" \
    "Mac Installer Distribution" CLIPDECK_INSTALLER_SIGNING_IDENTITY)"
fi
DRY_RUN=false
if [[ "$APP_IDENTITY" == "-" || "$INSTALLER_IDENTITY" == "-" ]]; then
  DRY_RUN=true
fi

# 3. Distribution entitlements: the sandbox plus the profile's identifiers.
ENTITLEMENTS="$WORK_DIRECTORY/$APP_NAME.entitlements"
/usr/bin/ditto "$BASE_ENTITLEMENTS" "$ENTITLEMENTS"
"$PLIST_BUDDY" -c "Add :com.apple.application-identifier string $APPLICATION_IDENTIFIER" "$ENTITLEMENTS"
"$PLIST_BUDDY" -c "Add :com.apple.developer.team-identifier string $TEAM_ID" "$ENTITLEMENTS"
/usr/bin/plutil -convert xml1 "$ENTITLEMENTS"
/usr/bin/plutil -lint "$ENTITLEMENTS" >/dev/null

# 4. Build, sign, and check the app.
APP_PATH="$WORK_DIRECTORY/$APP_NAME.app"
CLIPDECK_APP_STORE=1 \
CLIPDECK_UNIVERSAL=1 \
CLIPDECK_CODESIGN_IDENTITY="$APP_IDENTITY" \
CLIPDECK_PROVISIONING_PROFILE="$PROFILE" \
CLIPDECK_APP_STORE_ENTITLEMENTS="$ENTITLEMENTS" \
  "$ROOT_DIR/script/package_app.sh" release "$APP_PATH"
"$ROOT_DIR/script/check_app_store_bundle.sh" "$APP_PATH"

SIGNED_ENTITLEMENTS="$WORK_DIRECTORY/signed.entitlements"
/usr/bin/codesign -d --entitlements - --xml "$APP_PATH" >"$SIGNED_ENTITLEMENTS" 2>/dev/null
[[ "$(plist_value "$SIGNED_ENTITLEMENTS" com.apple.application-identifier || true)" == "$APPLICATION_IDENTIFIER" ]] \
  || fail "the signed app is missing com.apple.application-identifier $APPLICATION_IDENTIFIER"
[[ "$(plist_value "$SIGNED_ENTITLEMENTS" com.apple.developer.team-identifier || true)" == "$TEAM_ID" ]] \
  || fail "the signed app is missing com.apple.developer.team-identifier $TEAM_ID"
/usr/bin/cmp -s "$PROFILE" "$APP_PATH/Contents/embedded.provisionprofile" \
  || fail "the provisioning profile was not embedded in the app"

# 5. Wrap it in an installer package and check what the package contains.
STAGED_PACKAGE="$WORK_DIRECTORY/$APP_NAME.pkg"
PRODUCTBUILD_ARGUMENTS=(--component "$APP_PATH" /Applications)
if [[ "$INSTALLER_IDENTITY" != "-" ]]; then
  PRODUCTBUILD_ARGUMENTS+=(--sign "$INSTALLER_IDENTITY")
fi
/usr/bin/productbuild "${PRODUCTBUILD_ARGUMENTS[@]}" "$STAGED_PACKAGE"
if [[ "$INSTALLER_IDENTITY" != "-" ]]; then
  /usr/sbin/pkgutil --check-signature "$STAGED_PACKAGE"
fi

EXPANDED_PACKAGE="$WORK_DIRECTORY/expanded"
/usr/sbin/pkgutil --expand-full "$STAGED_PACKAGE" "$EXPANDED_PACKAGE"
PACKAGED_PROFILE="$(find "$EXPANDED_PACKAGE" -path "*/Payload/$APP_NAME.app/Contents/embedded.provisionprofile" -print)"
[[ -n "$PACKAGED_PROFILE" ]] || fail "the package does not contain the provisioned $APP_NAME.app"

mkdir -p "$OUTPUT_DIRECTORY"
PACKAGE_PATH="$OUTPUT_DIRECTORY/$APP_NAME-$VERSION-$BUILD_NUMBER.pkg"
mv -f "$STAGED_PACKAGE" "$PACKAGE_PATH"

echo
echo "Mac App Store package: $PACKAGE_PATH"
if [[ "$DRY_RUN" == true ]]; then
  echo "Dry run: the app is ad-hoc signed or the package is unsigned, so App Store Connect will reject it."
else
  echo "Upload it with Transporter, then choose build $BUILD_NUMBER for version $VERSION in App Store Connect."
  echo "Every upload needs a higher CFBundleVersion in script/ClipDeck-Info.plist."
fi
