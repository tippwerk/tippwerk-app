#!/bin/zsh
# Archives a Release build and uploads it to App Store Connect (TestFlight).
# Usage: scripts/testflight.sh            (APP_BUNDLE_ID=<id> scripts/testflight.sh to upload under another app id)
# Signing and upload use the Apple ID signed into Xcode and the team in Config/Local.xcconfig.
set -euo pipefail
cd "${0:A:h}/.."

BUILD_NO=$(date +%Y%m%d%H%M)
OUT=build/testflight
NAME=$(sed -n 's/^name: *//p' project.yml | head -1)
TEAM=$(cat Config/Local.xcconfig Config/Local.tippwerk.xcconfig 2>/dev/null | sed -n 's/^DEVELOPMENT_TEAM *= *//p' | tail -1 | tr -d ' ')
[[ -n "$TEAM" ]] || { echo "Set DEVELOPMENT_TEAM in Config/Local.xcconfig (see Config/Local.example.xcconfig)"; exit 1; }
ARCHIVE=$OUT/$NAME.xcarchive

rm -rf "$OUT"; mkdir -p "$OUT"
xcodegen generate -q

xcodebuild -project "$NAME.xcodeproj" -scheme "$NAME" -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" -allowProvisioningUpdates \
  CURRENT_PROJECT_VERSION="$BUILD_NO" ${APP_BUNDLE_ID:+APP_BUNDLE_ID=$APP_BUNDLE_ID} archive | grep -E "error:|ARCHIVE (SUCCEEDED|FAILED)"

cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>$TEAM</string>
  <key>signingStyle</key><string>automatic</string>
  <key>testFlightInternalTestingOnly</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST

xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/export" \
  -exportOptionsPlist "$OUT/ExportOptions.plist" -allowProvisioningUpdates 2>&1 | grep -E "error|Upload|EXPORT|uploaded" || true
echo "Build $BUILD_NO"
