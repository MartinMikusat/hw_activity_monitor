#!/bin/sh
# bundle.sh <app_dir> <binary> <version>
#
# Creates a minimal LSUIElement .app bundle around an already built binary and
# ad-hoc signs it. build.sh packages the release artifact with it, and the release tool
# signs that bundle.
set -eu

APP_DIR=$1
BINARY=$2
VERSION=$3
BUNDLE_ID=com.halwayland.hw-activity-monitor
EXECUTABLE="$APP_DIR/Contents/MacOS/hw_activity_monitor"

mkdir -p "$APP_DIR/Contents/MacOS"
cp -f "$BINARY" "$EXECUTABLE"
mkdir -p "$APP_DIR/Contents/Resources"
cp -f "$(dirname -- "$0")/assets/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"

# The bundle identifier is what lets UNUserNotificationCenter deliver banners
# attributed to this app; the version keys are read by the updater and shown by
# `--version`.
cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>hw_activity_monitor</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>$BUNDLE_ID</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>hw_activity_monitor</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>$VERSION</string>
	<key>CFBundleVersion</key>
	<string>$VERSION</string>
	<key>LSUIElement</key>
	<true/>
</dict>
</plist>
EOF

# Ad-hoc signing: TCC and notification registration on recent macOS expect a
# code signature even for a locally built bundle. A real failure is fatal: an
# unsigned bundle installs and then never receives banners. Set
# HW_NO_CODESIGN=1 to build one on purpose.
if [ "${HW_NO_CODESIGN:-0}" = "1" ]; then
  echo "[bundle.sh] skipping codesign (HW_NO_CODESIGN=1)" >&2
else
  if ! codesign --force --sign - "$APP_DIR"; then
    echo "bundle.sh: codesign failed; set HW_NO_CODESIGN=1 to build an unsigned bundle" >&2
    exit 1
  fi
fi
