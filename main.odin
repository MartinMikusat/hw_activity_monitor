// hw_activity_monitor — a menu bar watchdog for runaway processes.
//
// On a timer the app samples per-process CPU and memory through libproc, groups
// the samples by executable name, posts a Notification Center banner when a
// group stays above either budget, and appends JSONL events. A status item shows
// total CPU percent; clicking it opens a popover with the top groups and their
// processes. Notify only: it never kills anything.

package activity_monitor

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

Monitor_State :: struct {
	config:               Config,
	policy:               Policy,
	log:                  Log,
	sampler:              Sampler,
	tracker:              Tracker,
	history:              History,
	rollup:               Rollup,
	rollup_path:          string,
	last_tick_at:         time.Tick,
	has_last_tick:        bool,
	last_rollup_ui_min:   i64,
	has_posted_ui:        bool,
	display:              Ui_Display_State,
	_pad_rollup:          [128]u8,
	rollup_mutex:         sync.Mutex,
	_pad_config:          [128]u8,
	mutex:                sync.Mutex,
	pending:              Config,
	has_pending:          bool,
	reap_orphans_pending: bool,
	wake_cond:            sync.Cond,
}

monitor: Monitor_State

// policy_from_config maps the user config onto the rule engine's policy.
policy_from_config :: proc(config: Config) -> Policy {
	return {
		cpu_percent                  = config.cpu_percent,
		memory_bytes                 = u64(config.memory_mb * f64(1 << 20)),
		disk_write_bps               = config.disk_write_mb_per_s * f64(1 << 20),
		sustained                    = time.Duration(config.sustained_seconds * f64(time.Second)),
		cooldown                     = time.Duration(config.cooldown_seconds * f64(time.Second)),
		safelist                     = config.safelist,
		orphan_stopped_grace_seconds = config.orphan_stopped_grace_seconds,
		orphan_stopped_memory_bytes  = u64(config.orphan_stopped_memory_mb * f64(1 << 20)),
		orphan_stopped_count         = config.orphan_stopped_count,
	}
}

// monitor_request_config stages a live settings change. The worker applies it
// at the start of its next tick, so the main thread never blocks on a scan and
// the accumulated history survives the change.
monitor_request_config :: proc(config: Config) {
	sync.lock(&monitor.mutex)
	monitor.pending = config
	monitor.has_pending = true
	sync.cond_signal(&monitor.wake_cond)
	sync.unlock(&monitor.mutex)
}

// monitor_request_reap_orphaned_stopped triggers one verified manual cleanup
// of orphaned stopped (T-state) processes on the worker thread and wakes it
// immediately so the UI refreshes right away without blocking AppKit.
monitor_request_reap_orphaned_stopped :: proc() {
	sync.lock(&monitor.mutex)
	monitor.reap_orphans_pending = true
	sync.cond_signal(&monitor.wake_cond)
	sync.unlock(&monitor.mutex)
}

@(private="file")
monitor_take_reap_request :: proc() -> bool {
	sync.lock(&monitor.mutex)
	defer sync.unlock(&monitor.mutex)
	if !monitor.reap_orphans_pending {
		return false
	}
	monitor.reap_orphans_pending = false
	return true
}

@(private="file")
monitor_sleep_or_wake :: proc(interval_seconds: f64) {
	dur := time.Duration(max(0.1, interval_seconds) * f64(time.Second))
	sync.lock(&monitor.mutex)
	if !monitor.has_pending && !monitor.reap_orphans_pending {
		_ = sync.cond_wait_with_timeout(&monitor.wake_cond, &monitor.mutex, dur)
	}
	sync.unlock(&monitor.mutex)
}

// monitor_apply_pending_config moves a staged config into the worker-owned
// state and records the change. Worker thread only.
monitor_apply_pending_config :: proc() {
	sync.lock(&monitor.mutex)
	if !monitor.has_pending {
		sync.unlock(&monitor.mutex)
		return
	}
	staged := monitor.pending
	monitor.has_pending = false
	sync.unlock(&monitor.mutex)

	monitor.config = staged
	monitor.policy = policy_from_config(staged)
	monitor.history.window = time.Duration(staged.window_seconds * f64(time.Second))
	log_event(monitor.log, "settings_saved", fmt.tprintf(
		"\"window_seconds\":%.0f,\"interval_seconds\":%.0f,\"show_cpu\":%v,\"show_gpu\":%v,\"show_memory\":%v,\"show_disk_write\":%v,\"show_window_cpu\":%v,\"show_window_memory\":%v,\"font_size\":%.0f",
		monitor.config.window_seconds,
		monitor.config.interval_seconds,
		monitor.config.show_cpu,
		monitor.config.show_gpu,
		monitor.config.show_memory,
		monitor.config.show_disk_write,
		monitor.config.show_window_cpu,
		monitor.config.show_window_memory,
		monitor.config.font_size,
	))
}

main :: proc() {
	once := false
	mcp_mode := false
	snapshot_dir := ""
	config_path_override := ""
	list_ids := false
	capture_spec := ""
	capture_out := ""
	capture_view := "popover"
	capture_theme := "light"
	capture_pad: f32 = 16
	capture_scale: f32 = 2
	capture_apply_edits := ""
	capture_dev_overlay := ""
	for argument in os.args[1:] {
		switch {
		case argument == "--once":
			once = true
		case argument == "--mcp":
			mcp_mode = true
		case argument == "--version":
			fmt.printf("hw_activity_monitor %s\n", VERSION)
			return
		case argument == "--list-ids":
			list_ids = true
		case strings.has_prefix(argument, "--snapshot="):
			snapshot_dir = argument[len("--snapshot="):]
		case strings.has_prefix(argument, "--capture="):
			capture_spec = argument[len("--capture="):]
		case strings.has_prefix(argument, "--capture-out="):
			capture_out = argument[len("--capture-out="):]
		case strings.has_prefix(argument, "--view="):
			capture_view = argument[len("--view="):]
		case strings.has_prefix(argument, "--theme="):
			capture_theme = argument[len("--theme="):]
		case strings.has_prefix(argument, "--pad="):
			if v, ok := parse_f32_arg(argument[len("--pad="):]); ok {
				capture_pad = v
			}
		case strings.has_prefix(argument, "--scale="):
			if v, ok := parse_f32_arg(argument[len("--scale="):]); ok {
				capture_scale = v
			}
		case strings.has_prefix(argument, "--apply-edits="):
			capture_apply_edits = argument[len("--apply-edits="):]
		case strings.has_prefix(argument, "--dev-overlay="):
			capture_dev_overlay = argument[len("--dev-overlay="):]
		case strings.has_prefix(argument, "--config="):
			config_path_override = argument[len("--config="):]
		case:
			fmt.eprintln("usage: hw_activity_monitor [--once] [--mcp] [--version] [--snapshot=DIR] [--list-ids] [--capture=all|ID,...] [--capture-out=DIR] [--view=popover|popover_orphans|maximized|maximized_8h|popover_8h|settings] [--theme=light|dark] [--pad=PT] [--scale=N] [--apply-edits=FILE] [--dev-overlay=ID] [--config=PATH]")
			os.exit(2)
		}
	}

	if mcp_mode {
		run_mcp(config_path_override)
		return
	}

	if list_ids {
		if !run_dev_list_ids(capture_view, capture_theme == "dark") {
			os.exit(1)
		}
		return
	}

	if capture_spec != "" {
		if !run_dev_capture(capture_spec, capture_out, capture_view, capture_theme == "dark", capture_pad, capture_scale, capture_apply_edits, capture_dev_overlay) {
			os.exit(1)
		}
		return
	}

	if snapshot_dir != "" {
		if !run_snapshot(snapshot_dir) {
			os.exit(1)
		}
		return
	}

	config := config_defaults()
	path := config_path_override
	if path == "" {
		path = config_path()
	}
	config_load(&config, path)
	config_validate(&config)

	if once {
		run_once(config)
		return
	}
	run_app(config)
}

// run_once samples twice and prints the busiest groups; a manual sanity check
// without a menu bar item or notification loop.
run_once :: proc(config: Config) {
	sampler: Sampler
	defer sampler_destroy(&sampler)
	sampler_scan(&sampler) // prime the counters
	time.sleep(1 * time.Second)

	samples := sampler_scan(&sampler)
	groups := group_samples(samples)
	fmt.printf(
		"%d processes, %d names (CPU budget %.0f%%, memory budget %.0f MB, disk write budget %.0f MB/s):\n",
		len(samples),
		len(groups),
		config.cpu_percent,
		config.memory_mb,
		config.disk_write_mb_per_s,
	)
	for group, index in groups {
		if index >= 15 {
			break
		}
		fmt.printf(
			"  %s\t%d proc\t%.1f%%\t%s\t%s\n",
			group.name,
			group.count,
			group.cpu_percent,
			format_bytes(group.memory_bytes),
			format_bytes_rate(group.disk_write_bps),
		)
	}
	free_all(context.temp_allocator)
}

run_app :: proc(config: Config) {
	monitor.config = config
	monitor.policy = policy_from_config(config)
	monitor.history.window = time.Duration(config.window_seconds * f64(time.Second))
	monitor.rollup_path = rollup_path()
	start_unix := time.time_to_unix(time.now())
	if monitor.rollup_path != "" {
		_ = rollup_load(&monitor.rollup, monitor.rollup_path, start_unix)
	}
	monitor.rollup.last_saved_minute = (start_unix / ROLLUP_BUCKET_SECONDS) * ROLLUP_BUCKET_SECONDS
	monitor.log = log_open()
	backend := notify_init(monitor.log)
	update_auto_enabled = config.auto_update
	login_item_register(config.launch_at_login)
	if !ipc_start_with_config(config) {
		log_event(monitor.log, "ipc_unavailable", "\"reason\":\"bind_failed_or_owned\"")
	}

	log_event(monitor.log, "started", fmt.tprintf(
		"\"pid\":%d,\"interval_seconds\":%.0f,\"cpu_percent\":%.0f,\"memory_mb\":%.0f,\"disk_write_mb_per_s\":%.0f,\"sustained_seconds\":%.0f,\"cooldown_seconds\":%.0f,\"notifications\":%s",
		os.get_pid(),
		config.interval_seconds,
		config.cpu_percent,
		config.memory_mb,
		config.disk_write_mb_per_s,
		config.sustained_seconds,
		config.cooldown_seconds,
		log_string(fmt.tprintf("%v", backend)),
	))

	if !ui_start() {
		// No window server or AppKit: keep alerting without the status item.
		log_event(monitor.log, "ui_unavailable", "\"fallback\":\"headless\"")
		if update_auto_enabled {
			if worker := thread.create(update_worker); worker != nil {
				thread.start(worker)
			}
		}
		run_headless()
		return
	}
	if worker := thread.create(monitor_worker); worker != nil {
		thread.start(worker)
	} else {
		log_event(monitor.log, "worker_failed", "\"reason\":\"thread_create_failed\"")
		ipc_stop()
		monitor_flush_rollup()
		os.exit(1)
	}
	if update_auto_enabled {
		if worker := thread.create(update_worker); worker != nil {
			thread.start(worker)
		}
	}
	ui_run()
}

// monitor_worker samples and evaluates alerts off the main thread; the UI only
// receives finished snapshots, so its animations never wait on a scan.
monitor_worker :: proc(_: ^thread.Thread) {
	context = runtime.default_context()
	for {
		interval := monitor_tick()
		monitor_sleep_or_wake(interval)
	}
}

// run_headless keeps alerting without a status item; used only when the UI
// cannot start.
run_headless :: proc() {
	for {
		interval := monitor_tick()
		monitor_sleep_or_wake(interval)
	}
}

// monitor_flush_rollup persists the current 8-hour rollup to disk. Safe to
// call from the main thread during quit.
monitor_flush_rollup :: proc() {
	sync.lock(&monitor.rollup_mutex)
	defer sync.unlock(&monitor.rollup_mutex)
	if monitor.rollup_path != "" && monitor.rollup.dirty {
		now_unix := time.time_to_unix(time.now())
		current_minute := (now_unix / ROLLUP_BUCKET_SECONDS) * ROLLUP_BUCKET_SECONDS
		_ = rollup_save(&monitor.rollup, monitor.rollup_path, current_minute)
	}
}

// monitor_tick is one sampling pass: scan, evaluate alerts, log and notify,
// then hand a snapshot to the menu bar UI. It returns the interval to wait
// before the next pass. Called by the worker thread, or by the headless loop.
monitor_tick :: proc() -> f64 {
	monitor_apply_pending_config()
	ipc_ensure_started(monitor.config)
	samples, scan_ok := sampler_scan_checked(&monitor.sampler)
	if !scan_ok {
		free_all(context.temp_allocator)
		return monitor.config.interval_seconds
	}
	groups := group_samples(samples)
	now := time.tick_now()
	dt_seconds := monitor.config.interval_seconds
	if monitor.has_last_tick {
		dt_seconds = time.duration_seconds(time.tick_diff(monitor.last_tick_at, now))
	}
	monitor.last_tick_at = now
	monitor.has_last_tick = true

	history_append(&monitor.history, groups, now)
	trends := history_trends(&monitor.history, groups)

	now_unix := time.time_to_unix(time.now())
	manual_reap := monitor_take_reap_request()
	orphans := orphan_stopped_detect(
		samples,
		now_unix,
		monitor.config.orphan_stopped_grace_seconds,
		monitor.config.safelist,
		context.temp_allocator,
	)

	if manual_reap && orphans.count > 0 {
		reap := orphan_stopped_reap(
			orphans.processes,
			now_unix,
			monitor.config.orphan_stopped_grace_seconds,
			0, // manual click cleans all verified orphaned frozen processes
			monitor.config.safelist,
			context.temp_allocator,
		)
		monitor_log_orphan_reap("manual", reap)
		if reap.killed > 0 {
			time.sleep(50 * time.Millisecond)
			if refreshed, ok := sampler_scan_checked(&monitor.sampler); ok {
				samples = refreshed
				groups = group_samples(samples)
				now_unix = time.time_to_unix(time.now())
				orphans = orphan_stopped_detect(
					samples,
					now_unix,
					monitor.config.orphan_stopped_grace_seconds,
					monitor.config.safelist,
					context.temp_allocator,
				)
			}
		}
	} else if monitor.config.orphan_stopped_auto_reap && orphans.count > 0 {
		auto_threshold := u64(monitor.config.orphan_stopped_auto_reap_memory_mb * f64(1 << 20))
		if orphans.total_memory_bytes >= auto_threshold {
			min_proc := u64(monitor.config.orphan_stopped_min_process_mb * f64(1 << 20))
			reap := orphan_stopped_reap(
				orphans.processes,
				now_unix,
				monitor.config.orphan_stopped_grace_seconds,
				min_proc,
				monitor.config.safelist,
				context.temp_allocator,
			)
			if reap.killed > 0 {
				monitor_log_orphan_reap("auto_reap", reap)
				time.sleep(50 * time.Millisecond)
				if refreshed, ok := sampler_scan_checked(&monitor.sampler); ok {
					samples = refreshed
					groups = group_samples(samples)
					now_unix = time.time_to_unix(time.now())
					orphans = orphan_stopped_detect(
						samples,
						now_unix,
						monitor.config.orphan_stopped_grace_seconds,
						monitor.config.safelist,
						context.temp_allocator,
					)
				}
			}
		}
	}

	rollup_rows: []Ui_Rollup_Row
	rollup_header: string
	rollup_text: string
	sync.lock(&monitor.rollup_mutex)
	rollup_append(&monitor.rollup, groups, now_unix, dt_seconds)
	current_minute := (now_unix / ROLLUP_BUCKET_SECONDS) * ROLLUP_BUCKET_SECONDS
	if monitor.rollup_path != "" && monitor.rollup.dirty && current_minute != monitor.rollup.last_saved_minute {
		_ = rollup_save(&monitor.rollup, monitor.rollup_path, current_minute)
	}
	if ui_state.app != nil && (!monitor.has_posted_ui || panel_is_visible() || current_minute != monitor.last_rollup_ui_min) {
		rollup_rows, rollup_header, rollup_text = rollup_build_rows(&monitor.rollup, groups, now_unix, monitor.config, context.allocator)
		monitor.last_rollup_ui_min = current_minute
		monitor.has_posted_ui = true
	}
	sync.unlock(&monitor.rollup_mutex)

	alerts := tracker_evaluate(&monitor.tracker, groups, now, monitor.policy)
	for alert in alerts {
		body := alert_description(alert)
		notified := notify(alert_title(alert), body)
		log_event(monitor.log, "alert", fmt.tprintf(
			"\"kind\":%s,\"name\":%s,\"processes\":%d,\"cpu_percent\":%.1f,\"memory_bytes\":%d,\"disk_write_bps\":%.0f,\"sustained_seconds\":%.0f,\"pids\":[%s],\"notified\":%v",
			log_string(alert_kind_text(alert.kind)),
			log_string(alert.name),
			alert.count,
			alert.cpu_percent,
			alert.memory_bytes,
			alert.disk_write_bps,
			time.duration_seconds(alert.sustained),
			alert_pid_list(alert),
			notified,
		))
	}
	if orphan_alert, due := tracker_evaluate_orphaned_stopped(&monitor.tracker, orphans, now, monitor.policy); due {
		body := alert_description(orphan_alert)
		notified := notify(alert_title(orphan_alert), body)
		log_event(monitor.log, "alert", fmt.tprintf(
			"\"kind\":%s,\"name\":%s,\"processes\":%d,\"memory_bytes\":%d,\"oldest_age_seconds\":%.0f,\"pids\":[%s],\"notified\":%v",
			log_string(alert_kind_text(orphan_alert.kind)),
			log_string(orphan_alert.name),
			orphan_alert.count,
			orphan_alert.memory_bytes,
			time.duration_seconds(orphan_alert.sustained),
			alert_pid_list(orphan_alert),
			notified,
		))
	}
	cpu_cores := ui_active_cpu_count()
	total_percent := ui_total_percent(samples, cpu_cores)
	ipc_update_snapshot(
		groups,
		samples,
		trends,
		&monitor.tracker,
		monitor.config,
		total_percent,
		cpu_cores,
		now,
		now_unix,
		orphans,
	)
	ui_post_snapshot(
		groups,
		samples,
		trends,
		Ui_Build_Options{
			total_percent = total_percent,
			process_count = len(samples),
			config        = monitor.config,
			display       = &monitor.display,
			now           = now,
		},
		rollup_rows,
		rollup_header,
		rollup_text,
		orphans,
	)
	free_all(context.temp_allocator)
	return monitor.config.interval_seconds
}

@(private="file")
monitor_log_orphan_reap :: proc(trigger: string, reap: Orphan_Reap_Result) {
	pid_list := strings.builder_make(context.temp_allocator)
	for pid, idx in reap.pids {
		if idx > 0 {
			strings.write_string(&pid_list, ", ")
		}
		fmt.sbprintf(&pid_list, "%d", pid)
	}
	log_event(monitor.log, "orphaned_reaped", fmt.tprintf(
		"\"trigger\":%s,\"killed\":%d,\"skipped\":%d,\"reclaimed_bytes\":%d,\"pids\":[%s]",
		log_string(trigger),
		reap.killed,
		reap.skipped,
		reap.reclaimed_bytes,
		strings.to_string(pid_list),
	))
}
