#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$ROOT/../odin_libraries/scripts/odin-collections.sh"
# Honor the same hw_interface override build.sh takes, so a test run and a build
# run resolve the library from the same place.
if [ -n "${HW_INTERFACE_DIR:-}" ]; then
  UI_METAL="$HW_INTERFACE_DIR/ui.metal"
  IFACE_FLAGS="-collection:hw_interface=$HW_INTERFACE_DIR"
else
  UI_METAL=$(odin_collection_file hw_interface ui.metal)
  IFACE_FLAGS=$(odin_collection_flags hw_interface)
fi
UPDATE_FLAGS=$(odin_collection_flag native_update)
BUILD="$ROOT/build"
mkdir -p "$BUILD"
if [ ! -s "$BUILD/ui.metallib" ] || [ "$UI_METAL" -nt "$BUILD/ui.metallib" ]; then
  xcrun -sdk macosx metal -c "$UI_METAL" -o "$BUILD/ui.air"
  xcrun -sdk macosx metallib "$BUILD/ui.air" -o "$BUILD/ui.metallib"
  rm -f "$BUILD/ui.air"
fi
cd "$BUILD"

# shellcheck disable=SC2086
hw-odin test "$ROOT" \
  -define:ODIN_TEST_THREADS=1 \
  $IFACE_FLAGS $UPDATE_FLAGS \
  -extra-linker-flags:"-framework AppKit -framework Foundation -framework UserNotifications -framework ServiceManagement -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics"
"$ROOT/build.sh" release >/dev/null
echo "[hw_activity_monitor] tests passed"
