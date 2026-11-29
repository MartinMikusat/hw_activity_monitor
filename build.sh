#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$ROOT/../odin_libraries/scripts/odin-collections.sh"
UI_METAL=$(odin_collection_file hw_interface ui.metal)
BUILD="$ROOT/build"
mkdir -p "$BUILD"
# The app embeds this precompiled shader library (shaders.odin).
if [ ! -s "$BUILD/ui.metallib" ] || [ "$UI_METAL" -nt "$BUILD/ui.metallib" ]; then
  xcrun -sdk macosx metal -c "$UI_METAL" -o "$BUILD/ui.air"
  xcrun -sdk macosx metallib "$BUILD/ui.air" -o "$BUILD/ui.metallib"
  rm -f "$BUILD/ui.air"
fi
cd "$BUILD"

MODE=${1:-release}
case "$MODE" in
  debug)
    FLAGS="-debug -o:none"
    ;;
  release)
    FLAGS="-o:speed"
    # The release tool compiles the version and feed in; without them the app never updates.
    if [ -n "${HW_UPDATE_VERSION:-}" ]; then
      FLAGS="$FLAGS -define:HW_UPDATE_VERSION=$HW_UPDATE_VERSION -define:HW_UPDATE_FEED_URL=$HW_UPDATE_FEED_URL -define:HW_UPDATE_TEAM_ID=$HW_UPDATE_TEAM_ID"
    fi
    ;;
  *)
    echo "usage: ./build.sh [debug|release]" >&2
    exit 2
    ;;
esac

# The panel is laid out and rendered with hw_interface (CoreText text,
# Metal shapes/lines/labels). Foundation supplies NSBundle, AppKit the status
# item and panel window; UserNotifications the notification class lookups in
# notify.odin.
# shellcheck disable=SC2086
hw-odin build "$ROOT" $FLAGS \
  $(odin_collection_flags hw_interface ui_framework hw_odin_ui_components native_update) \
  -extra-linker-flags:"-framework AppKit -framework Foundation -framework UserNotifications -framework ServiceManagement -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics" \
  -out:"$BUILD/hw_activity_monitor"
echo "[hw_activity_monitor] built $BUILD/hw_activity_monitor ($MODE)"
if [ "$MODE" = "release" ]; then
  # The release tool signs, notarizes and packages this bundle.
  rm -rf "$BUILD/hw_activity_monitor-release.app"
  "$ROOT/bundle.sh" "$BUILD/hw_activity_monitor-release.app" "$BUILD/hw_activity_monitor" "${HW_UPDATE_VERSION:-0.0.0}"
fi
