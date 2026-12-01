#!/usr/bin/env bash
set -euo pipefail

CONFIGURATION="${1:-}"
DESTINATION="${2:-}"
APP_NAME="ClipDeck"
CODESIGN_IDENTITY="${CLIPDECK_CODESIGN_IDENTITY:--}"
APP_STORE_BUILD="${CLIPDECK_APP_STORE:-0}"
# Apple silicon and Intel slices in one binary.
UNIVERSAL_BUILD="${CLIPDECK_UNIVERSAL:-0}"
# App Store builds only: embedded as Contents/embedded.provisionprofile.
PROVISIONING_PROFILE="${CLIPDECK_PROVISIONING_PROFILE:-}"
# App Store builds only: replaces script/ClipDeck-AppStore.entitlements, for
# example with the team and application identifiers added for distribution.
ENTITLEMENTS_OVERRIDE="${CLIPDECK_APP_STORE_ENTITLEMENTS:-}"

if [[ "$CONFIGURATION" != "debug" && "$CONFIGURATION" != "release" ]]; then
  echo "usage: $0 <debug|release> <destination/ClipDeck.app>" >&2
  exit 2
fi

if [[ "$APP_STORE_BUILD" != "0" && "$APP_STORE_BUILD" != "1" ]]; then
  echo "CLIPDECK_APP_STORE must be 0 or 1" >&2
  exit 2
fi

if [[ "$UNIVERSAL_BUILD" != "0" && "$UNIVERSAL_BUILD" != "1" ]]; then
  echo "CLIPDECK_UNIVERSAL must be 0 or 1" >&2
  exit 2
fi

if [[ "$APP_STORE_BUILD" != "1" && ( -n "$PROVISIONING_PROFILE" || -n "$ENTITLEMENTS_OVERRIDE" ) ]]; then
  echo "CLIPDECK_PROVISIONING_PROFILE and CLIPDECK_APP_STORE_ENTITLEMENTS need CLIPDECK_APP_STORE=1" >&2
  exit 2
fi

# Resolves a caller-relative file path before this script changes directory.
absolute_file() {
  if [[ ! -f "$1" ]]; then
    echo "missing file: $1" >&2
    exit 1
  fi
  echo "$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
}

if [[ -n "$PROVISIONING_PROFILE" ]]; then
  PROVISIONING_PROFILE="$(absolute_file "$PROVISIONING_PROFILE")"
fi
if [[ -n "$ENTITLEMENTS_OVERRIDE" ]]; then
  ENTITLEMENTS_OVERRIDE="$(absolute_file "$ENTITLEMENTS_OVERRIDE")"
fi

if [[ -z "$DESTINATION" || "$(basename "$DESTINATION")" != "$APP_NAME.app" ]]; then
  echo "destination must end in /$APP_NAME.app" >&2
  exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
INFO_TEMPLATE="$ROOT_DIR/script/ClipDeck-Info.plist"
PRIVACY_MANIFEST="$ROOT_DIR/script/PrivacyInfo.xcprivacy"
APP_STORE_ENTITLEMENTS="${ENTITLEMENTS_OVERRIDE:-$ROOT_DIR/script/ClipDeck-AppStore.entitlements}"
ICON_GENERATOR="$ROOT_DIR/script/generate_app_icon.swift"
REQUESTED_PARENT="$(dirname "$DESTINATION")"
mkdir -p "$REQUESTED_PARENT"
DESTINATION_PARENT="$(cd "$REQUESTED_PARENT" && pwd -P)"
DESTINATION="$DESTINATION_PARENT/$APP_NAME.app"
STAGING_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/clipdeck-package.XXXXXX")"
DELIVERY_ROOT=""
REPLACED_DESTINATION=false
INSTALL_COMPLETE=false

cleanup() {
  set +e
  if [[ -n "$DELIVERY_ROOT" && "$INSTALL_COMPLETE" != true ]]; then
    if [[ -d "$DELIVERY_ROOT/previous.app" ]]; then
      if [[ -e "$DESTINATION" ]]; then
        mv "$DESTINATION" "$DELIVERY_ROOT/failed.app"
      fi
      mv "$DELIVERY_ROOT/previous.app" "$DESTINATION"
    elif [[ "$REPLACED_DESTINATION" == true && -e "$DESTINATION" ]]; then
      mv "$DESTINATION" "$DELIVERY_ROOT/failed.app"
    fi
  fi
  rm -rf "$STAGING_ROOT"
  if [[ -n "$DELIVERY_ROOT" ]]; then
    rm -rf "$DELIVERY_ROOT"
  fi
}
trap cleanup EXIT

cd "$ROOT_DIR"
SWIFT_BUILD_ARGUMENTS=(-c "$CONFIGURATION")
if [[ "$UNIVERSAL_BUILD" == "1" ]]; then
  SWIFT_BUILD_ARGUMENTS+=(--arch arm64 --arch x86_64)
fi
if [[ "$APP_STORE_BUILD" == "1" ]]; then
  if [[ ! -f "$APP_STORE_ENTITLEMENTS" ]]; then
    echo "missing App Store entitlements: $APP_STORE_ENTITLEMENTS" >&2
    exit 1
  fi
  /usr/bin/plutil -lint "$APP_STORE_ENTITLEMENTS" >/dev/null
  SWIFT_BUILD_ARGUMENTS+=(-Xswiftc -DAPP_STORE)
fi
swift build "${SWIFT_BUILD_ARGUMENTS[@]}" --product "$APP_NAME"
BUILD_DIRECTORY="$(swift build "${SWIFT_BUILD_ARGUMENTS[@]}" --show-bin-path)"
BUILD_BINARY="$BUILD_DIRECTORY/$APP_NAME"
RESOURCE_BUNDLE="$BUILD_DIRECTORY/${APP_NAME}_${APP_NAME}.bundle"

if [[ "$UNIVERSAL_BUILD" == "1" ]]; then
  BUILT_ARCHITECTURES="$(/usr/bin/lipo -archs "$BUILD_BINARY")"
  if [[ " $BUILT_ARCHITECTURES " != *" arm64 "* || " $BUILT_ARCHITECTURES " != *" x86_64 "* ]]; then
    echo "expected an arm64 + x86_64 binary, got: $BUILT_ARCHITECTURES" >&2
    exit 1
  fi
fi

if [[ ! -d "$RESOURCE_BUNDLE" ]]; then
  echo "missing SwiftPM resource bundle: $RESOURCE_BUNDLE" >&2
  exit 1
fi

STAGED_APP="$STAGING_ROOT/$APP_NAME.app"
STAGED_CONTENTS="$STAGED_APP/Contents"
STAGED_MACOS="$STAGED_CONTENTS/MacOS"
STAGED_RESOURCES="$STAGED_CONTENTS/Resources"
ICONSET="$STAGING_ROOT/AppIcon.iconset"

mkdir -p "$STAGED_MACOS" "$STAGED_RESOURCES"
/usr/bin/ditto "$BUILD_BINARY" "$STAGED_MACOS/$APP_NAME"
chmod +x "$STAGED_MACOS/$APP_NAME"
/usr/bin/ditto "$INFO_TEMPLATE" "$STAGED_CONTENTS/Info.plist"
STAGED_RESOURCE_BUNDLE="$STAGED_RESOURCES/$(basename "$RESOURCE_BUNDLE")"
/usr/bin/ditto "$RESOURCE_BUNDLE" "$STAGED_RESOURCE_BUNDLE"
find "$STAGED_RESOURCE_BUNDLE" -type d -name "_CodeSignature" -prune -exec rm -rf {} +
find "$STAGED_RESOURCE_BUNDLE" -type f -iname "InfoPlist.strings" -delete

# InfoPlist.strings must live directly in the app's localized resource folders;
# Localizable.strings remains in the SwiftPM module bundle resolved by L10n.
# SwiftPM's bundle layout (flat vs. Contents/Resources) and .lproj casing differ
# between toolchains, so copy InfoPlist.strings from the sources and only search
# the built bundle case-insensitively.
SOURCE_RESOURCES="$ROOT_DIR/Sources/$APP_NAME/Resources"
for LOCALIZATION in en zh-Hans; do
  LOCALIZED_INFO="$SOURCE_RESOURCES/$LOCALIZATION.lproj/InfoPlist.strings"
  if [[ ! -f "$LOCALIZED_INFO" ]]; then
    echo "missing localized Info.plist strings: $LOCALIZED_INFO" >&2
    exit 1
  fi
  BUILT_STRINGS="$(find "$RESOURCE_BUNDLE" -ipath "*/$LOCALIZATION.lproj/Localizable.strings" -print -quit)"
  if [[ -z "$BUILT_STRINGS" ]]; then
    echo "missing $LOCALIZATION Localizable.strings in $RESOURCE_BUNDLE" >&2
    exit 1
  fi
  mkdir -p "$STAGED_RESOURCES/$LOCALIZATION.lproj"
  /usr/bin/ditto "$LOCALIZED_INFO" "$STAGED_RESOURCES/$LOCALIZATION.lproj/InfoPlist.strings"
done

/usr/bin/xcrun swift "$ICON_GENERATOR" "$ICONSET"
/usr/bin/iconutil -c icns --output "$STAGED_RESOURCES/AppIcon.icns" "$ICONSET"

if [[ ! -f "$PRIVACY_MANIFEST" ]]; then
  echo "missing privacy manifest: $PRIVACY_MANIFEST" >&2
  exit 1
fi
/usr/bin/plutil -lint "$PRIVACY_MANIFEST" >/dev/null
/usr/bin/ditto "$PRIVACY_MANIFEST" "$STAGED_RESOURCES/PrivacyInfo.xcprivacy"

if [[ -n "$PROVISIONING_PROFILE" ]]; then
  /usr/bin/ditto "$PROVISIONING_PROFILE" "$STAGED_CONTENTS/embedded.provisionprofile"
fi

sign_bundle() {
  local target="$1"
  if [[ "$APP_STORE_BUILD" == "1" ]]; then
    /usr/bin/codesign --force --sign "$CODESIGN_IDENTITY" --entitlements "$APP_STORE_ENTITLEMENTS" "$target"
  else
    /usr/bin/codesign --force --sign "$CODESIGN_IDENTITY" "$target"
  fi
}

/usr/bin/plutil -lint "$STAGED_CONTENTS/Info.plist" >/dev/null
/usr/bin/xattr -cr "$STAGED_APP"
sign_bundle "$STAGED_APP"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$STAGED_APP"

DELIVERY_ROOT="$(mktemp -d "$DESTINATION_PARENT/.clipdeck-install.XXXXXX")"
/usr/bin/ditto "$STAGED_APP" "$DELIVERY_ROOT/new.app"

# A synced project directory can immediately reattach FinderInfo after it is
# cleared, making strict verification fail even though the staged bundle above
# was already signed and verified. Installed bundles live outside that file
# provider boundary, so clear xattrs, sign, and verify new.app before moving it
# into place, then run only read-only verification on DESTINATION.
case "$DESTINATION" in
  "$ROOT_DIR"/*)
    ;;
  *)
    /usr/bin/xattr -cr "$DELIVERY_ROOT/new.app"
    sign_bundle "$DELIVERY_ROOT/new.app"
    /usr/bin/codesign --verify --deep --strict --verbose=2 "$DELIVERY_ROOT/new.app"
    ;;
esac

if [[ -e "$DESTINATION" ]]; then
  mv "$DESTINATION" "$DELIVERY_ROOT/previous.app"
fi
mv "$DELIVERY_ROOT/new.app" "$DESTINATION"
REPLACED_DESTINATION=true

case "$DESTINATION" in
  "$ROOT_DIR"/*)
    /usr/bin/xattr -cr "$DESTINATION" || true
    ;;
  *)
    /usr/bin/codesign --verify --deep --strict --verbose=2 "$DESTINATION"
    ;;
esac

INSTALL_COMPLETE=true
rm -rf "$DELIVERY_ROOT/previous.app"
echo "$DESTINATION"
