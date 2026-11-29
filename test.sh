#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ODIN_LIBS=$(CDPATH= cd -- "$ROOT/../odin_libraries" && pwd)
NEO_DIR=$(CDPATH= cd -- "$ROOT/../hw_interface" && pwd)
BUILD="$ROOT/build"
mkdir -p "$BUILD"
if [ ! -s "$BUILD/ui.metallib" ] || [ "$NEO_DIR/hw_interface/ui.metal" -nt "$BUILD/ui.metallib" ]; then
  xcrun -sdk macosx metal -c "$NEO_DIR/hw_interface/ui.metal" -o "$BUILD/ui.air"
  xcrun -sdk macosx metallib "$BUILD/ui.air" -o "$BUILD/ui.metallib"
  rm -f "$BUILD/ui.air"
fi
cd "$BUILD"

hw-odin test "$ROOT" \
  -define:ODIN_TEST_THREADS=1 \
  -collection:hw_interface="$NEO_DIR/hw_interface" \
  -collection:ui_framework="$ODIN_LIBS/hw_odin_ui_framework" \
  -collection:hw_odin_ui_components="$ODIN_LIBS/hw_odin_ui_components" \
  -collection:native_update="$ODIN_LIBS/hw_odin_native_update" \
  -extra-linker-flags:"-framework AppKit -framework Foundation -framework UserNotifications -framework ServiceManagement -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics"
"$ROOT/build.sh" release >/dev/null
echo "[hw_activity_monitor] tests passed"
