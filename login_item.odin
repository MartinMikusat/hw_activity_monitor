// Launch at login through SMAppService: macOS lists the app under System
// Settings > General > Login Items, where it can also be switched off. Only a
// copy running from hw_activity_monitor.app touches the service; a copy already
// started by a LaunchAgent would otherwise be launched twice.

package activity_monitor

import "core:os"

login_item_register :: proc(enabled: bool) {
	if darwin_objc_init() == false {
		return
	}
	executable, executable_err := os.get_executable_path(context.temp_allocator)
	if executable_err != nil || update_bundle_path(executable) == "" {
		return
	}
	// Only registration is skipped under a LaunchAgent: launchd already starts
	// this copy, and a login item would start a second one. Unregistering must
	// still run, or `launch_at_login = false` could never remove an entry
	// registered by an earlier run.
	if enabled && os.get_env("XPC_SERVICE_NAME", context.temp_allocator) == LAUNCH_AGENT_LABEL {
		return
	}
	service_class := objc_getClass("SMAppService")
	if service_class == nil {
		return
	}
	service := msg_id0(service_class, sel_registerName("mainAppService"))
	if service == nil {
		return
	}
	selector: cstring = "registerAndReturnError:"
	if !enabled {
		// `launch_at_login = false` must also remove an entry registered by an
		// earlier run, otherwise the switch could never turn login back off.
		selector = "unregisterAndReturnError:"
	}
	send := transmute(proc "c" (Id, Sel, rawptr) -> bool)objc_send_address
	if !send(service, sel_registerName(selector), nil) {
		if enabled {
			log_event(monitor.log, "login_item_failed", "\"reason\":\"register\"")
		} else {
			log_event(monitor.log, "login_item_failed", "\"reason\":\"unregister\"")
		}
	}
}
