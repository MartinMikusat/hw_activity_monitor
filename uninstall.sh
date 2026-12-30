#!/bin/sh
set -eu

LABEL=com.halwayland.hw_activity_monitor
LEGACY_LABEL=com.halwayland.hw_cpu_watchdog

# A deleted bundle keeps running until it is killed, and a running copy would
# keep alerting (and holding the daemon socket) after the files are gone. Stop
# every copy of the app bundle, before and after removing it.
stop_app_copies() {
	for app_dir in "$HOME/Applications/hw_activity_monitor.app" "/Applications/hw_activity_monitor.app"; do
		app_executable="$app_dir/Contents/MacOS/hw_activity_monitor"
		for app_pid in $(ps -axo pid=,command= | awk -v executable="$app_executable" '$2 == executable {print $1}'); do
			kill "$app_pid" 2>/dev/null || true
		done
	done
}

for stale_label in "$LABEL" "$LEGACY_LABEL"; do
	launchctl bootout "gui/$(id -u)/$stale_label" 2>/dev/null || true
done
stop_app_copies
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist" "$HOME/Library/LaunchAgents/$LEGACY_LABEL.plist"
rm -rf "$HOME/Applications/hw_activity_monitor.app"
rm -f "$HOME/.local/bin/hw_activity_monitor" "$HOME/.local/bin/hw_cpu_watchdog"
stop_app_copies
echo "[hw_activity_monitor] uninstalled (config and logs kept)"
# The login item is an SMAppService registration, not a plist: removing the
# bundle does not always retire its System Settings entry. Say so, so a stale
# switch there does not silently relaunch a deleted app.
echo "[hw_activity_monitor] note: if hw_activity_monitor still appears under System Settings >"
echo "[hw_activity_monitor]       General > Login Items, switch it off there (or run:"
echo "[hw_activity_monitor]       sfltool resetbtm) to drop the leftover login item"
