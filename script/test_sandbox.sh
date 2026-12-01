#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"
APP_NAME="ClipDeck"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="$ROOT_DIR/dist/sandbox/$APP_NAME.app"

case "$MODE" in
  run|--build-only)
    ;;
  *)
    echo "usage: $0 [run|--build-only]" >&2
    exit 2
    ;;
esac

if [[ "$MODE" == "run" ]]; then
  "$ROOT_DIR/script/terminate_running_clipdeck.sh"
fi

CLIPDECK_APP_STORE=1 "$ROOT_DIR/script/package_app.sh" debug "$APP_BUNDLE"
"$ROOT_DIR/script/check_app_store_bundle.sh" "$APP_BUNDLE"

echo "Sandbox bundle verified: $APP_BUNDLE"

if [[ "$MODE" == "run" ]]; then
  /usr/bin/open "$APP_BUNDLE"
  echo "Launched sandboxed ClipDeck. Note: preferences live in ~/Library/Containers/com.qiaoni.clipdeck/."
fi
