// The status item's context menu: open the panel directly in settings, or stop
// the daemon. The menu is AppKit's because the status item is AppKit's; the
// panel content stays clay.

package activity_monitor

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:thread"
import "core:time"

LAUNCH_AGENT_LABEL :: "com.halwayland.hw_activity_monitor"

status_menu: Id
status_menu_dock_item: Id

// status_menu_show pops the status item menu for a right-click. The menu is
// built once and kept for the process lifetime.
status_menu_show :: proc(button: Id, event: Id) {
	if status_menu == nil {
		status_menu = status_menu_build()
	}
	if status_menu == nil || event == nil {
		return
	}
	if status_menu_dock_item != nil {
		msg_void_i(status_menu_dock_item, sel_registerName("setState:"), panel_docked ? 1 : 0)
	}
	msg_void_id_id_id(
		objc_getClass("NSMenu"),
		sel_registerName("popUpContextMenu:withEvent:forView:"),
		status_menu,
		event,
		button,
	)
}

status_menu_build :: proc() -> Id {
	menu := msg_id0(objc_getClass("NSMenu"), sel_registerName("new"))
	if menu == nil {
		return nil
	}
	dock_item := msg_id_id_id(
		menu,
		sel_registerName("addItemWithTitle:action:keyEquivalent:"),
		nsstring("Docked Mode"),
		sel_registerName("toggleDocked:"),
		nsstring(""),
	)
	msg_void_id(dock_item, sel_registerName("setTarget:"), panel_window.controller)
	status_menu_dock_item = dock_item

	settings_item := msg_id_id_id(
		menu,
		sel_registerName("addItemWithTitle:action:keyEquivalent:"),
		nsstring("Open Settings"),
		sel_registerName("openSettings:"),
		nsstring(""),
	)
	msg_void_id(settings_item, sel_registerName("setTarget:"), panel_window.controller)

	update_item := msg_id_id_id(
		menu,
		sel_registerName("addItemWithTitle:action:keyEquivalent:"),
		nsstring("Check for Updates"),
		sel_registerName("checkForUpdates:"),
		nsstring(""),
	)
	msg_void_id(update_item, sel_registerName("setTarget:"), panel_window.controller)

	msg_void_id(
		menu,
		sel_registerName("addItem:"),
		msg_id0(objc_getClass("NSMenuItem"), sel_registerName("separatorItem")),
	)

	quit_item := msg_id_id_id(
		menu,
		sel_registerName("addItemWithTitle:action:keyEquivalent:"),
		nsstring("Quit hw_activity_monitor"),
		sel_registerName("quitApp:"),
		nsstring(""),
	)
	msg_void_id(quit_item, sel_registerName("setTarget:"), panel_window.controller)
	return menu
}

// panel_toggle_docked_callback switches docked mode from the status menu;
// enabling it also shows the panel if it was closed.
panel_toggle_docked_callback :: proc "c" (self: Id, cmd: Sel, sender: Id) {
	context = runtime.default_context()
	panel_toggle_docked()
	if panel_docked && !panel_window.visible {
		panel_window_show()
	}
}

// panel_open_settings_callback opens the panel directly in settings, whether it
// is closed or showing the list.
panel_open_settings_callback :: proc "c" (self: Id, cmd: Sel, sender: Id) {
	context = runtime.default_context()
	settings_open()
	if panel_window.visible {
		panel_mark_dirty()
	} else {
		panel_window_show()
	}
}

panel_quit_callback :: proc "c" (self: Id, cmd: Sel, sender: Id) {
	context = runtime.default_context()
	monitor_quit()
}

// panel_check_updates_callback starts one update check on its own thread, so the
// menu never blocks on the network.
panel_check_updates_callback :: proc "c" (self: Id, cmd: Sel, sender: Id) {
	context = runtime.default_context()
	update_check_now()
}

// monitor_quit stops the daemon for good. launchd keeps the process alive, so a
// plain exit would be restarted: unload the LaunchAgent first, then exit. A
// bare development binary has no agent to unload and just exits.
//
// The panel is hidden first so the UI disappears at once, and the teardown runs
// on a helper thread: unloading the agent waits on launchctl, which must never
// freeze the main thread on screen.
monitor_quit :: proc() {
	panel_window_hide()
	if worker := thread.create(monitor_quit_worker); worker != nil {
		thread.start(worker)
		return
	}
	monitor_quit_worker(nil)
}

monitor_quit_worker :: proc(_: ^thread.Thread) {
	context = runtime.default_context()
	ipc_stop()
	monitor_flush_rollup()
	log_event(monitor.log, "quit", "\"source\":\"status_menu\"")
	// Only a copy launchd started may unload the agent. A bare development
	// binary must never boot out the installed daemon, which it does not own.
	if os.get_env("XPC_SERVICE_NAME", context.temp_allocator) == LAUNCH_AGENT_LABEL {
		command := fmt.tprintf("launchctl bootout gui/%d/%s", int(posix.getuid()), LAUNCH_AGENT_LABEL)
		process, start_err := os.process_start({command = {"/bin/sh", "-c", command}})
		if start_err == nil {
			_, _ = os.process_wait(process, 5 * time.Second)
		}
	}
	os.exit(0)
}
