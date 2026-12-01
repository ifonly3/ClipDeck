#!/usr/bin/env bash
# Checks every App Store build of ClipDeck needs, signed for distribution or
# not: sandbox entitlements, the privacy manifest, and APIs App Review rejects.
set -euo pipefail

APP_NAME="ClipDeck"
APP_BUNDLE="${1:-}"

if [[ -z "$APP_BUNDLE" || ! -d "$APP_BUNDLE" ]]; then
  echo "usage: $0 <path/to/$APP_NAME.app>" >&2
  exit 2
fi

APP_BINARY="$APP_BUNDLE/Contents/MacOS/$APP_NAME"
PRIVACY_MANIFEST="$APP_BUNDLE/Contents/Resources/PrivacyInfo.xcprivacy"

ENTITLEMENTS_XML="$(/usr/bin/codesign -d --entitlements - --xml "$APP_BUNDLE" 2>/dev/null || true)"
for ENTITLEMENT in com.apple.security.app-sandbox com.apple.security.files.user-selected.read-only; do
  if ! grep -Fq "$ENTITLEMENT" <<<"$ENTITLEMENTS_XML"; then
    echo "error: $ENTITLEMENT entitlement missing from $APP_BUNDLE" >&2
    exit 1
  fi
done

if [[ ! -f "$PRIVACY_MANIFEST" ]]; then
  echo "error: missing PrivacyInfo.xcprivacy in $APP_BUNDLE" >&2
  exit 1
fi
/usr/bin/plutil -lint "$PRIVACY_MANIFEST" >/dev/null

# strings scans every architecture of a universal binary; nm needs -arch all.
# Don't use grep -q here: it exits at the first match, the producer then dies
# of SIGPIPE, and pipefail turns the match into a failed condition.
if /usr/bin/strings "$APP_BINARY" | grep -F "showSettingsWindow:" >/dev/null; then
  echo "error: private selector showSettingsWindow: found in $APP_BINARY" >&2
  exit 1
fi
if /usr/bin/strings "$APP_BINARY" | grep -F "/bin/launchctl" >/dev/null; then
  echo "error: /bin/launchctl reference found in App Store build $APP_BINARY" >&2
  exit 1
fi
# lstat is a file-timestamp Required Reason API that the privacy manifest
# doesn't declare. x86_64 links it as _lstat$INODE64.
if /usr/bin/nm -u -arch all "$APP_BINARY" | grep -E '^_lstat($|\$)' >/dev/null; then
  echo "error: lstat symbol reference found in $APP_BINARY" >&2
  exit 1
fi
