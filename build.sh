#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$ROOT/../odin_libraries/scripts/odin-collections.sh"
if [ -n "${HW_INTERFACE_DIR:-}" ]; then
  UI_METAL="$HW_INTERFACE_DIR/ui.metal"
  IFACE_FLAG="-collection:hw_interface=$HW_INTERFACE_DIR"
else
  UI_METAL=$(odin_collection_file hw_interface ui.metal)
  IFACE_FLAG=$(odin_collection_flag hw_interface)
fi
UPDATE_FLAG=$(odin_collection_flag native_update)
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
OUT_BIN="$BUILD/hw_activity_monitor"
case "$MODE" in
  headless)
    # Fast lean binary for headless ID-based captures (no DWARF, no bundle, no codesign).
    FLAGS="-o:none"
    OUT_BIN="$BUILD/hw_activity_monitor-headless"
    ;;
  debug)
    FLAGS="-debug -o:none"
    ;;
  release)
    FLAGS="-o:speed"
    # The release tool compiles the version, feed and team in; a build missing
    # any of them never updates, so the three are all-or-none.
    if [ -n "${HW_UPDATE_VERSION:-}" ] || [ -n "${HW_UPDATE_FEED_URL:-}" ] || [ -n "${HW_UPDATE_TEAM_ID:-}" ]; then
      if [ -z "${HW_UPDATE_VERSION:-}" ] || [ -z "${HW_UPDATE_FEED_URL:-}" ] || [ -z "${HW_UPDATE_TEAM_ID:-}" ]; then
        echo "build.sh: HW_UPDATE_VERSION, HW_UPDATE_FEED_URL and HW_UPDATE_TEAM_ID must be set together" >&2
        exit 2
      fi
      FLAGS="$FLAGS -define:HW_UPDATE_VERSION=$HW_UPDATE_VERSION -define:HW_UPDATE_FEED_URL=$HW_UPDATE_FEED_URL -define:HW_UPDATE_TEAM_ID=$HW_UPDATE_TEAM_ID"
    fi
    ;;
  *)
    echo "usage: ./build.sh [headless|debug|release]" >&2
    exit 2
    ;;
esac

# The panel is laid out and rendered with hw_interface (CoreText text,
# Metal shapes/lines/labels). Foundation supplies NSBundle, AppKit the status
# item and panel window; UserNotifications the notification class lookups in
# notify.odin.
# shellcheck disable=SC2086
hw-odin build "$ROOT" $FLAGS \
  $IFACE_FLAG $UPDATE_FLAG \
  -extra-linker-flags:"-framework AppKit -framework Foundation -framework UserNotifications -framework ServiceManagement -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics" \
  -out:"$OUT_BIN"
echo "[hw_activity_monitor] built $OUT_BIN ($MODE)"
if [ "$MODE" = "release" ]; then
  # The release tool signs, notarizes and packages this bundle.
  rm -rf "$BUILD/hw_activity_monitor-release.app"
  "$ROOT/bundle.sh" "$BUILD/hw_activity_monitor-release.app" "$BUILD/hw_activity_monitor" "${HW_UPDATE_VERSION:-0.0.0}"
fi
