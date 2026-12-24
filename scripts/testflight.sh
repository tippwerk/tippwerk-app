#!/bin/zsh
# Archives a Release build and uploads it to App Store Connect (TestFlight).
# Usage: scripts/testflight.sh            (APP_BUNDLE_ID=<id> scripts/testflight.sh to upload under another app id)
# Auth: uses an App Store Connect API key from ~/.appstoreconnect/ (or ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH),
#       falling back to the Apple ID signed into Xcode. Team comes from Config/Local*.xcconfig.
set -euo pipefail
cd "${0:A:h}/.."

BUILD_NO=$(date +%Y%m%d%H%M)
OUT=build/testflight
NAME=$(sed -n 's/^name: *//p' project.yml | head -1)
TEAM=$(cat Config/Local.xcconfig Config/Local.tippwerk.xcconfig 2>/dev/null | sed -n 's/^DEVELOPMENT_TEAM *= *//p' | tail -1 | tr -d ' ')
[[ -n "$TEAM" ]] || { echo "Set DEVELOPMENT_TEAM in Config/Local.xcconfig (see Config/Local.example.xcconfig)"; exit 1; }
ARCHIVE=$OUT/$NAME.xcarchive

ASC_DIR="${ASC_DIR:-$HOME/.appstoreconnect}"
KEY_ID="${ASC_KEY_ID:-$(cat "$ASC_DIR/key_id" 2>/dev/null | tr -d '[:space:]' || true)}"
ISSUER_ID="${ASC_ISSUER_ID:-$(cat "$ASC_DIR/issuer_id" 2>/dev/null | tr -d '[:space:]' || true)}"
KEY_PATH="${ASC_KEY_PATH:-${KEY_ID:+$ASC_DIR/private_keys/AuthKey_${KEY_ID}.p8}}"

AUTH_ARGS=()
if [[ -n "$KEY_ID" && -n "$ISSUER_ID" && -f "$KEY_PATH" ]]; then
  AUTH_ARGS=(
    -authenticationKeyPath "$KEY_PATH"
    -authenticationKeyID "$KEY_ID"
    -authenticationKeyIssuerID "$ISSUER_ID"
  )
fi

rm -rf "$OUT"; mkdir -p "$OUT"
xcodegen generate -q

if ! xcodebuild -project "$NAME.xcodeproj" -scheme "$NAME" -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" -allowProvisioningUpdates \
  "${AUTH_ARGS[@]}" \
  CURRENT_PROJECT_VERSION="$BUILD_NO" ${APP_BUNDLE_ID:+APP_BUNDLE_ID=$APP_BUNDLE_ID} archive \
  >"$OUT/archive.log" 2>&1; then
  grep -E "error:|ARCHIVE FAILED" "$OUT/archive.log" || tail -n 40 "$OUT/archive.log"
  exit 1
fi
grep -E "ARCHIVE SUCCEEDED" "$OUT/archive.log" || true

cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>$TEAM</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST

if ! xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/export" \
  -exportOptionsPlist "$OUT/ExportOptions.plist" -allowProvisioningUpdates \
  "${AUTH_ARGS[@]}" \
  >"$OUT/export.log" 2>&1; then
  grep -Ei "error|failed" "$OUT/export.log" || tail -n 40 "$OUT/export.log"
  exit 1
fi
grep -Ei "Upload|EXPORT SUCCEEDED|uploaded" "$OUT/export.log" || true
echo "Build $BUILD_NO"
