#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$ROOT/../odin_libraries/scripts/odin-collections.sh"
UI_METAL=$(odin_collection_file hw_interface ui.metal)
BUILD="$ROOT/build"
mkdir -p "$BUILD"
if [ ! -s "$BUILD/ui.metallib" ] || [ "$UI_METAL" -nt "$BUILD/ui.metallib" ]; then
  xcrun -sdk macosx metal -c "$UI_METAL" -o "$BUILD/ui.air"
  xcrun -sdk macosx metallib "$BUILD/ui.air" -o "$BUILD/ui.metallib"
  rm -f "$BUILD/ui.air"
fi
cd "$BUILD"

# shellcheck disable=SC2046
hw-odin test "$ROOT" \
  -define:ODIN_TEST_THREADS=1 \
  $(odin_collection_flags hw_interface ui_framework hw_odin_ui_components native_update) \
  -extra-linker-flags:"-framework AppKit -framework Foundation -framework UserNotifications -framework ServiceManagement -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics"
"$ROOT/build.sh" release >/dev/null
echo "[hw_activity_monitor] tests passed"
