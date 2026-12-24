#!/bin/zsh
# Builds an IPA for sideloading (build/ipa/Tippwerk.ipa) without an Apple account. It is ad-hoc
# signed with the entitlements (App Group), so AltStore, SideStore, Sideloadly and similar can
# re-sign it with the user's Apple ID and keep app and keyboard sharing their settings.
# Usage: scripts/build-unsigned-ipa.sh   (APP_BUNDLE_ID overrides the bundle ID)
set -euo pipefail
cd "${0:A:h}/.."

APP_ID=${APP_BUNDLE_ID:-app.tippwerk}
NAME=$(sed -n 's/^name: *//p' project.yml | head -1)
OUT=build/ipa
rm -rf "$OUT"; mkdir -p "$OUT/Payload"
scripts/fetch-deps.sh
xcodegen generate -q

xcodebuild -project "$NAME.xcodeproj" -scheme "$NAME" -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$OUT/dd" APP_BUNDLE_ID="$APP_ID" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  build | grep -E "error:|BUILD (SUCCEEDED|FAILED)"

APP="$OUT/Payload/$NAME.app"
cp -R "$OUT/dd/Build/Products/Release-iphoneos/$NAME.app" "$APP"
cat > "$OUT/entitlements.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.application-groups</key><array><string>group.$APP_ID</string></array>
</dict></plist>
PLIST
# Inside out: frameworks/extension first, then the app.
find "$APP" -name "*.framework" -o -name "*.dylib" | while read -r f; do codesign -f -s - "$f"; done
codesign -f -s - --entitlements "$OUT/entitlements.plist" "$APP/PlugIns/${NAME}Extension.appex"
codesign -f -s - --entitlements "$OUT/entitlements.plist" "$APP"

(cd "$OUT" && zip -qry Tippwerk.ipa Payload)
rm -rf "$OUT/Payload"
ls -lh "$OUT/Tippwerk.ipa"
