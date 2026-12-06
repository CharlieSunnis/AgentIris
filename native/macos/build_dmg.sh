#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
MAC_DIR="$ROOT_DIR/native/macos"
OUT_DIR="$ROOT_DIR/dist-native"
APP_NAME="AgentIris"
VERSION="1.3.0"
BUILD_NUMBER="11"
APP_BUNDLE="$OUT_DIR/${APP_NAME}.app"
DMG_PATH="$OUT_DIR/AgentIris-${VERSION}-mac-arm64.dmg"
STAGE_DIR="$(mktemp -d /tmp/agentiris-build.XXXXXX)"
trap 'rm -rf "$STAGE_DIR"' EXIT
STAGE_APP="$STAGE_DIR/${APP_NAME}.app"

rm -rf "$APP_BUNDLE" "$OUT_DIR"/AgentGlow.app "$OUT_DIR"/AgentGlow-*-mac-*.dmg "$OUT_DIR"/AgentIris-*-mac-*.dmg "$OUT_DIR/dmg-stage"
mkdir -p "$OUT_DIR" "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"

echo "1) Compiling pure ARM64 magsafe_led SMC & hook_reporter helpers..."
clang -O2 -Wall -Wextra -arch arm64 \
  -framework IOKit -framework CoreFoundation \
  "$MAC_DIR/Helper/magsafe_led.c" \
  -o "$STAGE_APP/Contents/Resources/magsafe_led"
chmod +x "$STAGE_APP/Contents/Resources/magsafe_led"

clang -O2 -Wall -Wextra -arch arm64 \
  "$MAC_DIR/Helper/hook_reporter.c" \
  -o "$STAGE_APP/Contents/Resources/hook_reporter"
chmod +x "$STAGE_APP/Contents/Resources/hook_reporter"

echo "2) Compiling pure ARM64 SwiftUI Liquid Glass macOS app..."
SOURCES=(
  "$MAC_DIR/Sources/Localization.swift"
  "$MAC_DIR/Sources/StateEngine.swift"
  "$MAC_DIR/Sources/ActivityHistory.swift"
  "$MAC_DIR/Sources/HttpServer.swift"
  "$MAC_DIR/Sources/CustomPatterns.swift"
  "$MAC_DIR/Sources/QuietHours.swift"
  "$MAC_DIR/Sources/EdgeIrisOverlay.swift"
  "$MAC_DIR/Sources/UpdateChecker.swift"
  "$MAC_DIR/Sources/MagSafeDriver.swift"
  "$MAC_DIR/Sources/AgentIntegrations.swift"
  "$MAC_DIR/Sources/WorkBuddyDesktopProbe.swift"
  "$MAC_DIR/Sources/AgentIcons.swift"
  "$MAC_DIR/Sources/DesktopAlerts.swift"
  "$MAC_DIR/Sources/ShortcutsAndCLI.swift"
  "$MAC_DIR/Sources/AgentRelayController.swift"
  "$MAC_DIR/Sources/PhoneNotifier.swift"
  "$MAC_DIR/Sources/PhonePushView.swift"
  "$MAC_DIR/Sources/RelayViews.swift"
  "$MAC_DIR/Sources/GroupedSettingsViews.swift"
  "$MAC_DIR/Sources/PatternEditorView.swift"
  "$MAC_DIR/Sources/AppMain.swift"
)

swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
  -framework AppKit -framework SwiftUI -framework Network -framework ServiceManagement -framework EventKit -framework IOKit -framework QuartzCore -framework Carbon -framework UserNotifications -framework ApplicationServices \
  "${SOURCES[@]}" -o "$STAGE_APP/Contents/MacOS/$APP_NAME"
chmod +x "$STAGE_APP/Contents/MacOS/$APP_NAME"

echo "3) Writing Info.plist & bundling AppIcon.icns..."
if [ -f "$MAC_DIR/Resources/AppIcon.icns" ]; then
  cp -X "$MAC_DIR/Resources/AppIcon.icns" "$STAGE_APP/Contents/Resources/AppIcon.icns"
fi
cat << EOF > "$STAGE_APP/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleLocalizations</key>
  <array>
    <string>en</string>
    <string>zh_CN</string>
  </array>
  <key>CFBundleDisplayName</key>
  <string>AgentIris</string>
  <key>CFBundleExecutable</key>
  <string>AgentIris</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.agentiris.macos</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>AgentIris</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUMBER}</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSArchitecturePriority</key>
  <array>
    <string>arm64</string>
  </array>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSUserNotificationAlertStyle</key>
  <string>banner</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeRole</key>
      <string>Editor</string>
      <key>CFBundleURLName</key>
      <string>com.agentiris.url</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>agentiris</string>
      </array>
    </dict>
  </array>
  <key>NSRemindersFullAccessUsageDescription</key>
  <string>AgentIris uses a dedicated iCloud Reminders list ("AgentIris") to natively push agent alerts to your iPhone and Apple Watch without any third-party app.</string>
  <key>NSRemindersUsageDescription</key>
  <string>AgentIris uses a dedicated iCloud Reminders list ("AgentIris") to natively push agent alerts to your iPhone and Apple Watch without any third-party app.</string>
</dict>
</plist>
EOF

echo "4) Stripping extended attributes & ad-hoc signing app bundle..."
xattr -cr "$STAGE_APP"
codesign --force --sign - --identifier "com.agentiris.macos.magsafe-led" "$STAGE_APP/Contents/Resources/magsafe_led"
codesign --force --sign - --identifier "com.agentiris.macos.hook-reporter" "$STAGE_APP/Contents/Resources/hook_reporter"
codesign --force --sign - --identifier "com.agentiris.macos" "$STAGE_APP"
codesign --verify --deep --strict "$STAGE_APP"

echo "5) Creating compressed ARM64 DMG..."
mkdir -p "$STAGE_DIR/dmg-stage"
ditto --norsrc --noextattr "$STAGE_APP" "$STAGE_DIR/dmg-stage/${APP_NAME}.app"
ln -s /Applications "$STAGE_DIR/dmg-stage/Applications"
hdiutil create -volname "AgentIris" -srcfolder "$STAGE_DIR/dmg-stage" -ov -format UDZO "$DMG_PATH" >/dev/null
ditto --norsrc --noextattr "$STAGE_APP" "$APP_BUNDLE"

echo "✅ Pure ARM64 Liquid Glass build complete!"
file "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
du -sh "$APP_BUNDLE" "$DMG_PATH"
