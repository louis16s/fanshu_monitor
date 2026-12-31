#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKSPACE_DIR="$(cd "$ROOT_DIR/.." && pwd)"
PROJECT="$ROOT_DIR/番薯monitor.xcodeproj"
SCHEME="番薯Monitor"
APP_NAME="番薯Monitor"
BUNDLE_ID="com.fanshu.monitor"
OUTPUTS_DIR="$WORKSPACE_DIR/outputs"
APP_BUNDLE="$OUTPUTS_DIR/$APP_NAME.app"
ZIP_PATH="$OUTPUTS_DIR/$APP_NAME.zip"
BUILD_LOG="${TMPDIR:-/tmp}/fanshu-monitor-xcodebuild.log"
APP_EXECUTABLE="$APP_BUNDLE/Contents/MacOS/$APP_NAME"
LOCAL_CERTIFICATE="Fanshu Monitor Local Code Signing"
STAGING_DIR=""
OLD_APP_STAGED=0
OLD_ZIP_STAGED=0
NEW_APP_INSTALLED=0
NEW_ZIP_INSTALLED=0

usage() {
  echo "usage: $0 [run|--debug|--logs|--telemetry|--verify|--package]" >&2
}

validate_mode() {
  case "$MODE" in
    run|--debug|debug|--logs|logs|--telemetry|telemetry|--verify|verify|--package) ;;
    *)
      usage
      exit 2
      ;;
  esac
}

cleanup_staging() {
  local status=$?
  if [[ "$status" -ne 0 && -n "$STAGING_DIR" && -d "$STAGING_DIR" ]]; then
    if [[ "$NEW_APP_INSTALLED" == 1 && -d "$APP_BUNDLE" ]]; then
      mv "$APP_BUNDLE" "$STAGING_DIR/failed-new.app" || true
    fi
    if [[ "$NEW_ZIP_INSTALLED" == 1 && -f "$ZIP_PATH" ]]; then
      mv "$ZIP_PATH" "$STAGING_DIR/failed-new.zip" || true
    fi
    if [[ "$OLD_APP_STAGED" == 1 && -d "$STAGING_DIR/previous.app" ]]; then
      if [[ ! -e "$APP_BUNDLE" && ! -L "$APP_BUNDLE" ]]; then
        mv "$STAGING_DIR/previous.app" "$APP_BUNDLE" || true
      fi
    fi
    if [[ "$OLD_ZIP_STAGED" == 1 && -f "$STAGING_DIR/previous.zip" ]]; then
      if [[ ! -e "$ZIP_PATH" && ! -L "$ZIP_PATH" ]]; then
        mv "$STAGING_DIR/previous.zip" "$ZIP_PATH" || true
      fi
    fi
    if [[ -e "$STAGING_DIR/previous.app" || -e "$STAGING_DIR/previous.zip" ]]; then
      echo "Rollback incomplete; previous artifacts preserved in: $STAGING_DIR" >&2
      exit "$status"
    fi
  fi
  if [[ -n "$STAGING_DIR" && -d "$STAGING_DIR" ]]; then
    rm -rf -- "$STAGING_DIR"
  fi
  exit "$status"
}

stop_app() {
  local attempt
  pkill -f "$APP_EXECUTABLE" >/dev/null 2>&1 || true
  for attempt in 1 2 3 4 5; do
    if ! pgrep -f "$APP_EXECUTABLE" >/dev/null 2>&1; then
      return
    fi
    sleep 0.1
  done
  pkill -9 -f "$APP_EXECUTABLE" >/dev/null 2>&1 || true
}

build_release() {
  mkdir -p "$OUTPUTS_DIR"
  STAGING_DIR="$(mktemp -d "$OUTPUTS_DIR/.build.XXXXXX")"
  trap cleanup_staging EXIT
  xcodebuild \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination 'platform=macOS' \
    CODE_SIGN_IDENTITY=- \
    CODE_SIGNING_REQUIRED=YES \
    CODE_SIGNING_ALLOWED=YES \
    build >"$BUILD_LOG" 2>&1 || {
      echo "Build failed. Recent log: $BUILD_LOG" >&2
      tail -80 "$BUILD_LOG" >&2
      exit 1
    }

  local built_products_dir
  built_products_dir="$(
    xcodebuild \
      -project "$PROJECT" \
      -scheme "$SCHEME" \
      -configuration Release \
      -showBuildSettings 2>/dev/null |
      awk -F'= ' '$1 ~ /^[[:space:]]*BUILT_PRODUCTS_DIR[[:space:]]*$/ && !found { value = $2; found = 1 } END { if (found) print value }'
  )"
  local built_app="$built_products_dir/$APP_NAME.app"
  if [[ ! -d "$built_app" ]]; then
    echo "Built app not found: $built_app" >&2
    exit 1
  fi

  local staged_app="$STAGING_DIR/$APP_NAME.app"
  local staged_zip="$STAGING_DIR/$APP_NAME.zip"
  local signing_identity="${FANSHU_SIGNING_IDENTITY:-}"
  local development_identity=""
  local pinned_identity
  pinned_identity="$(git -C "$ROOT_DIR" config --local --get fanshu.signingIdentity 2>/dev/null || true)"
  if [[ -z "$signing_identity" && -n "$pinned_identity" ]]; then
    if ! security find-identity -v -p codesigning |
      awk -v id="$pinned_identity" '$2==id && /"Apple Development:/ && !/CSSMERR/ {found=1} END {exit !found}'; then
      echo "Pinned Apple Development certificate unavailable; refusing to switch signing identities." >&2
      exit 1
    fi
    development_identity="$pinned_identity"
    signing_identity="$pinned_identity"
  fi
  if [[ -z "$signing_identity" ]]; then
    development_identity="$(security find-identity -v -p codesigning |
      awk '/"Apple Development:/ && !/CSSMERR/ && length($2)==40 { id=$2; n++ }
           END { if (n==1) print id }')"
    signing_identity="$development_identity"
  fi
  if [[ -z "$signing_identity" ]] &&
    security find-identity -p codesigning 2>/dev/null |
      awk -v identity="\"$LOCAL_CERTIFICATE\"" \
        '$1 ~ /^[0-9]+\)$/ && index($0, identity) { found = 1 } END { exit !found }'; then
    signing_identity="$LOCAL_CERTIFICATE"
  fi
  if [[ "${signing_identity:--}" == "-" && -d "$APP_BUNDLE" && -f "$ZIP_PATH" ]] &&
    diff -qr "$built_app" "$APP_BUNDLE" >/dev/null &&
    codesign --verify --deep --strict "$APP_BUNDLE"; then
    echo "Local build is unchanged; keeping the existing app and archive."
    return
  fi
  ditto "$built_app" "$staged_app"
  [[ -x "$staged_app/Contents/MacOS/$APP_NAME" ]] || {
    echo "Built app executable is missing" >&2
    exit 1
  }
  local staged_version
  staged_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$staged_app/Contents/Info.plist")"
  [[ -n "$staged_version" ]] || {
    echo "Built app version is missing" >&2
    exit 1
  }
  if [[ "${signing_identity:--}" != "-" ]]; then
    codesign --force --sign "$signing_identity" --timestamp=none \
      --preserve-metadata=identifier,entitlements,flags "$staged_app"
  fi
  codesign --verify --deep --strict "$staged_app"
  if [[ -n "$development_identity" ]]; then
    # Drain codesign output: grep -q can close the pipe early and fail under pipefail.
    codesign -dv "$staged_app" 2>&1 | grep -E '^TeamIdentifier=[A-Z0-9]{10}$' >/dev/null || {
      echo "Missing Team ID for App Intents" >&2
      exit 1
    }
    [[ -s "$staged_app/Contents/Resources/Metadata.appintents/extract.actionsdata" ]] || {
      echo "Missing App Intents metadata" >&2
      exit 1
    }
  else
    echo "Custom or fallback signing; verify Team ID before using Shortcuts." >&2
  fi
  if [[ "${signing_identity:--}" != "-" && -d "$APP_BUNDLE" && -f "$ZIP_PATH" ]] &&
    codesign --verify --deep --strict "$APP_BUNDLE"; then
    local staged_signature installed_signature
    staged_signature="$(codesign -d -r- --verbose=4 "$staged_app" 2>&1 | awk '/^CDHash=|^designated =>/')"
    installed_signature="$(codesign -d -r- --verbose=4 "$APP_BUNDLE" 2>&1 | awk '/^CDHash=|^designated =>/')"
    if [[ "$staged_signature" == CDHash=* && "$staged_signature" == *"designated =>"* &&
          "$staged_signature" == "$installed_signature" ]]; then
      echo "Local build is unchanged; keeping the existing app and archive."
      return
    fi
  fi
  (
    cd "$STAGING_DIR"
    ditto -c -k --sequesterRsrc --keepParent "$APP_NAME.app" "$APP_NAME.zip"
  )

  if [[ "$MODE" == --package ]]; then
    if pgrep -f "$APP_EXECUTABLE" >/dev/null; then
      echo "The output app is running; leaving it and the previous archive untouched." >&2
      exit 1
    fi
  else
    stop_app
  fi
  if [[ -d "$APP_BUNDLE" ]]; then
    mv "$APP_BUNDLE" "$STAGING_DIR/previous.app"
    OLD_APP_STAGED=1
  fi
  if [[ -f "$ZIP_PATH" ]]; then
    mv "$ZIP_PATH" "$STAGING_DIR/previous.zip"
    OLD_ZIP_STAGED=1
  fi
  mv "$staged_app" "$APP_BUNDLE"
  NEW_APP_INSTALLED=1
  mv "$staged_zip" "$ZIP_PATH"
  NEW_ZIP_INSTALLED=1

  # Keep historical builds and backups outside the staging lifecycle.
  touch "$APP_BUNDLE"
}

open_app() {
  /usr/bin/open "$APP_BUNDLE"
}

validate_mode
node "$ROOT_DIR/scripts/sync_version.js"
build_release

case "$MODE" in
  --package)
    echo "Packaged without launching: $ZIP_PATH"
    ;;
  run)
    open_app
    ;;
  --debug|debug)
    stop_app
    lldb -- "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
    ;;
  --logs|logs)
    open_app
    /usr/bin/log stream --info --style compact --predicate "process == \"$APP_NAME\""
    ;;
  --telemetry|telemetry)
    open_app
    /usr/bin/log stream --info --style compact --predicate "subsystem == \"$BUNDLE_ID\""
    ;;
  --verify|verify)
    open_app
    sleep 1
    process_count="$(pgrep -f "$APP_EXECUTABLE" | wc -l | tr -d ' ')"
    if [[ "$process_count" != "1" ]]; then
      echo "Expected one running app process, found $process_count" >&2
      exit 1
    fi
    ;;
  *)
    usage
    exit 2
    ;;
esac
