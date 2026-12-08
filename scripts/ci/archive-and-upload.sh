#!/usr/bin/env bash
# Archive, verify entitlements/analytics, cloud-sign export, and upload an iOS
# release build (staging or production) to TestFlight.
#
# Usage: scripts/ci/archive-and-upload.sh <staging|production> [build-number]

set -euo pipefail

cd "$(dirname "$0")/../.."

if [[ -z "${CI:-}" && -z "${GITHUB_ACTIONS:-}" ]]; then
  echo "error: archive-and-upload.sh overwrites and deletes Config/TelemetrySecrets.xcconfig; run in CI only." >&2
  exit 1
fi

FLAVOR="${1:-}"
BUILD_NUMBER_OVERRIDE="${2:-}"

case "$FLAVOR" in
  staging)
    SCHEME="Whitenoise (Staging)"
    CONFIGURATION="Release-Staging"
    EXPECTED_APP_GROUP="group.dev.ipf.whitenoise.ios.staging"
    EXPECTED_KEYCHAIN_SUFFIX="dev.ipf.whitenoise.ios.staging"
    APTABASE_KEY_VAR="STAGING_APTABASE_KEY_WHITENOISE_IOS"
    ;;
  production)
    SCHEME="Whitenoise (Production)"
    CONFIGURATION="Release-Production"
    EXPECTED_APP_GROUP="group.dev.ipf.whitenoise.ios"
    EXPECTED_KEYCHAIN_SUFFIX="dev.ipf.whitenoise.ios"
    APTABASE_KEY_VAR="PRODUCTION_APTABASE_KEY_WHITENOISE_IOS"
    ;;
  *)
    echo "Usage: $0 <staging|production> [build-number]" >&2
    exit 1
    ;;
esac

: "${APPLE_TEAM_ID:?APPLE_TEAM_ID must be set}"
: "${ASC_API_KEY_P8_BASE64:?ASC_API_KEY_P8_BASE64 must be set}"
: "${ASC_API_KEY_ID:?ASC_API_KEY_ID must be set}"
: "${ASC_API_ISSUER_ID:?ASC_API_ISSUER_ID must be set}"
: "${OTLP_TOKEN_WHITENOISE_IOS:?OTLP_TOKEN_WHITENOISE_IOS must be set}"
: "${AUDIT_LOG_TOKEN_WHITENOISE_IOS:?AUDIT_LOG_TOKEN_WHITENOISE_IOS must be set}"
: "${GIPHY_API_KEY_WHITENOISE_IOS:?GIPHY_API_KEY_WHITENOISE_IOS must be set}"
: "${APTABASE_EVENTS_ENDPOINT_WHITENOISE_IOS:?APTABASE_EVENTS_ENDPOINT_WHITENOISE_IOS must be set}"
: "${APTABASE_RETENTION_WHITENOISE_IOS:?APTABASE_RETENTION_WHITENOISE_IOS must be set}"
: "${!APTABASE_KEY_VAR:?${APTABASE_KEY_VAR} must be set}"

SOURCE_PACKAGES="${WN_SOURCE_PACKAGES:-$PWD/build/SourcePackages}"
ARCHIVE_PATH="${WN_ARCHIVE_PATH:-$PWD/build/Whitenoise-${FLAVOR}.xcarchive}"
EXPORT_PATH="${WN_EXPORT_PATH:-$PWD/build/export-${FLAVOR}}"
WORK_TMP="$(mktemp -d "${RUNNER_TEMP:-/tmp}/wn-ios-release.XXXXXX")"
KEY_DIR="${HOME}/.appstoreconnect/private_keys"
KEY_PATH="${KEY_DIR}/AuthKey_${ASC_API_KEY_ID}.p8"

cleanup() {
  rm -rf "$WORK_TMP"
  rm -f Config/TelemetrySecrets.xcconfig "$KEY_PATH"
}
trap cleanup EXIT

# Escape `//` in xcconfig URLs so Xcode does not treat `//` as a comment.
# Idempotent if the secret already uses `https:/$()/`.
ESCAPED_ENDPOINT="${APTABASE_EVENTS_ENDPOINT_WHITENOISE_IOS//https:\/\//https:\/\$()\/}"

# Scope umask 077 to secret files only so xcodebuild produces normal 0644/0755 files.
(
  umask 077
  {
    printf 'OTLP_TOKEN_WHITENOISE_IOS = %s\n' "$OTLP_TOKEN_WHITENOISE_IOS"
    printf 'AUDIT_LOG_TOKEN_WHITENOISE_IOS = %s\n' "$AUDIT_LOG_TOKEN_WHITENOISE_IOS"
    printf 'GIPHY_API_KEY_WHITENOISE_IOS = %s\n' "$GIPHY_API_KEY_WHITENOISE_IOS"
    printf '%s = %s\n' "$APTABASE_KEY_VAR" "${!APTABASE_KEY_VAR}"
    printf 'APTABASE_EVENTS_ENDPOINT_WHITENOISE_IOS = %s\n' "$ESCAPED_ENDPOINT"
    printf 'APTABASE_RETENTION_WHITENOISE_IOS = %s\n' "$APTABASE_RETENTION_WHITENOISE_IOS"
  } > Config/TelemetrySecrets.xcconfig

  mkdir -p "$KEY_DIR"
  printf '%s' "$ASC_API_KEY_P8_BASE64" | base64 --decode > "$KEY_PATH"
  chmod 600 "$KEY_PATH"
)

rm -rf "$ARCHIVE_PATH" "$EXPORT_PATH"

ARCHIVE_ARGS=(
  -project whitenoise-ios.xcodeproj
  -scheme "$SCHEME"
  -configuration "$CONFIGURATION"
  -destination "generic/platform=iOS"
  -archivePath "$ARCHIVE_PATH"
  -clonedSourcePackagesDirPath "$SOURCE_PACKAGES"
  # iOS SDK forbids ad-hoc signing (`CODE_SIGN_IDENTITY=-`). Archive unsigned
  # so ephemeral runners do not mint Development certificates; exportArchive
  # then cloud-signs with the Admin ASC API key, and the post-export codesign
  # checks below verify app and extension entitlements before upload.
  CODE_SIGNING_ALLOWED=NO
)
if [[ -n "$BUILD_NUMBER_OVERRIDE" ]]; then
  ARCHIVE_ARGS+=(CURRENT_PROJECT_VERSION="$BUILD_NUMBER_OVERRIDE")
fi

xcodebuild archive "${ARCHIVE_ARGS[@]}"

ARCHIVED_APP="$(find "$ARCHIVE_PATH/Products/Applications" -maxdepth 1 -name '*.app' -print -quit)"
if [[ -z "$ARCHIVED_APP" ]]; then
  echo "error: archived .app bundle not found under $ARCHIVE_PATH/Products/Applications" >&2
  exit 1
fi

echo "==> Verifying analytics configuration on archived app"
python3 scripts/check-analytics-release-config.py "$ARCHIVED_APP/Info.plist"

echo "==> Embedding resolved entitlements on archived app and extensions before cloud-signed export"
BUILD_SETTINGS_FILE="$WORK_TMP/build-settings.txt"
xcodebuild -showBuildSettings \
  -project whitenoise-ios.xcodeproj \
  -scheme "$SCHEME" \
  -configuration "$CONFIGURATION" > "$BUILD_SETTINGS_FILE"

APP_ENTITLEMENTS_FILE="$WORK_TMP/app.entitlements"
NSE_ENTITLEMENTS_FILE="$WORK_TMP/nse.entitlements"
SHARE_ENTITLEMENTS_FILE="$WORK_TMP/share.entitlements"
python3 - "$BUILD_SETTINGS_FILE" "$APPLE_TEAM_ID" \
  "whitenoise-ios/whitenoise-ios.entitlements" "$APP_ENTITLEMENTS_FILE" \
  "NotificationServiceExtension/NotificationServiceExtension.entitlements" "$NSE_ENTITLEMENTS_FILE" \
  "ShareExtension/ShareExtension.entitlements" "$SHARE_ENTITLEMENTS_FILE" <<'PY'
import pathlib, re, sys

settings_path, team_id, app_in, app_out, nse_in, nse_out, share_in, share_out = sys.argv[1:]
settings = {"AppIdentifierPrefix": f"{team_id}."}
for line in pathlib.Path(settings_path).read_text(encoding="utf-8").splitlines():
    if " = " in line:
        k, v = line.split(" = ", 1)
        k = k.strip()
        if k not in settings:
            settings[k] = v.strip()

# xcodebuild -showBuildSettings expands $(AppIdentifierPrefix) to empty without a profile.
kag = settings.get("KEYCHAIN_ACCESS_GROUP", "")
if kag and not kag.startswith(f"{team_id}."):
    settings["KEYCHAIN_ACCESS_GROUP"] = f"{team_id}.{kag}"

def render(src: str, dst: str) -> None:
    text = pathlib.Path(src).read_text(encoding="utf-8")
    for _ in range(3):
        text = re.sub(
            r"\$\(([^)]+)\)",
            lambda m: settings.get(m.group(1), m.group(0)),
            text,
        )
    unresolved = re.findall(r"\$\([^)]+\)", text)
    if unresolved:
        raise SystemExit(f"error: unresolved build settings in {src}: {unresolved}")
    pathlib.Path(dst).write_text(text, encoding="utf-8")

render(app_in, app_out)
render(nse_in, nse_out)
render(share_in, share_out)
PY

ARCHIVED_NSE="$ARCHIVED_APP/PlugIns/NotificationServiceExtension.appex"
ARCHIVED_SHARE="$ARCHIVED_APP/PlugIns/ShareExtension.appex"
for APPEX in "$ARCHIVED_NSE" "$ARCHIVED_SHARE"; do
  if [[ ! -d "$APPEX" ]]; then
    echo "error: archived extension $(basename "$APPEX") not found under $ARCHIVED_APP/PlugIns" >&2
    exit 1
  fi
done
codesign --force --sign - --entitlements "$SHARE_ENTITLEMENTS_FILE" "$ARCHIVED_SHARE"
codesign --force --sign - --entitlements "$NSE_ENTITLEMENTS_FILE" "$ARCHIVED_NSE"
codesign --force --sign - --entitlements "$APP_ENTITLEMENTS_FILE" "$ARCHIVED_APP"

EXPORT_PLIST="$WORK_TMP/ExportOptions.plist"
cat > "$EXPORT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>destination</key>
  <string>export</string>
  <key>manageAppVersionAndBuildNumber</key>
  <false/>
  <key>method</key>
  <string>app-store-connect</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>teamID</key>
  <string>${APPLE_TEAM_ID}</string>
  <key>uploadSymbols</key>
  <true/>
</dict>
</plist>
EOF

xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_PATH" \
  -exportOptionsPlist "$EXPORT_PLIST" \
  -allowProvisioningUpdates \
  -authenticationKeyPath "$KEY_PATH" \
  -authenticationKeyID "$ASC_API_KEY_ID" \
  -authenticationKeyIssuerID "$ASC_API_ISSUER_ID"

IPA_PATH="$(find "$EXPORT_PATH" -maxdepth 1 -name '*.ipa' -print -quit)"
if [[ -z "$IPA_PATH" ]]; then
  echo "error: exported .ipa not found under $EXPORT_PATH" >&2
  exit 1
fi

echo "==> Verifying signed entitlements in exported IPA"
UNZIP_DIR="$WORK_TMP/ipa"
unzip -q "$IPA_PATH" -d "$UNZIP_DIR"
EXPORTED_APP="$(find "$UNZIP_DIR/Payload" -maxdepth 1 -name '*.app' -print -quit)"
if [[ -z "$EXPORTED_APP" ]]; then
  echo "error: Payload/*.app not found in $IPA_PATH" >&2
  exit 1
fi

EXPECTED_KEYCHAIN_GROUP="${APPLE_TEAM_ID}.${EXPECTED_KEYCHAIN_SUFFIX}"
APP_ENTITLEMENTS="$(codesign -d --entitlements :- "$EXPORTED_APP" 2>/dev/null)"
if ! grep -Fq "$EXPECTED_APP_GROUP" <<<"$APP_ENTITLEMENTS"; then
  echo "error: exported app is missing App Group entitlement '${EXPECTED_APP_GROUP}'." >&2
  exit 1
fi
if ! grep -Fq "$EXPECTED_KEYCHAIN_GROUP" <<<"$APP_ENTITLEMENTS"; then
  echo "error: exported app is missing keychain-access-groups entitlement '${EXPECTED_KEYCHAIN_GROUP}'." >&2
  exit 1
fi
if ! grep -Fq "aps-environment" <<<"$APP_ENTITLEMENTS"; then
  echo "error: exported app is missing aps-environment entitlement." >&2
  exit 1
fi

EXPORTED_NSE="$EXPORTED_APP/PlugIns/NotificationServiceExtension.appex"
if [[ ! -d "$EXPORTED_NSE" ]]; then
  echo "error: NotificationServiceExtension.appex not found in exported app." >&2
  exit 1
fi
NSE_ENTITLEMENTS="$(codesign -d --entitlements :- "$EXPORTED_NSE" 2>/dev/null)"
if ! grep -Fq "$EXPECTED_APP_GROUP" <<<"$NSE_ENTITLEMENTS"; then
  echo "error: exported NSE is missing App Group entitlement '${EXPECTED_APP_GROUP}'." >&2
  exit 1
fi
if ! grep -Fq "$EXPECTED_KEYCHAIN_GROUP" <<<"$NSE_ENTITLEMENTS"; then
  echo "error: exported NSE is missing keychain-access-groups entitlement '${EXPECTED_KEYCHAIN_GROUP}'." >&2
  exit 1
fi

EXPORTED_SHARE="$EXPORTED_APP/PlugIns/ShareExtension.appex"
if [[ ! -d "$EXPORTED_SHARE" ]]; then
  echo "error: ShareExtension.appex not found in exported app." >&2
  exit 1
fi
SHARE_ENTITLEMENTS="$(codesign -d --entitlements :- "$EXPORTED_SHARE" 2>/dev/null)"
if ! grep -Fq "$EXPECTED_APP_GROUP" <<<"$SHARE_ENTITLEMENTS"; then
  echo "error: exported Share Extension is missing App Group entitlement '${EXPECTED_APP_GROUP}'." >&2
  exit 1
fi
echo "✓ Verified app, NSE and Share Extension entitlements (${EXPECTED_APP_GROUP}, ${EXPECTED_KEYCHAIN_GROUP}, aps-environment)"

echo "==> Uploading verified IPA to TestFlight"
xcrun altool --upload-app \
  -f "$IPA_PATH" \
  -t ios \
  --apiKey "$ASC_API_KEY_ID" \
  --apiIssuer "$ASC_API_ISSUER_ID"
