// Tests for the IPC builders and the real socket server. The socket tests share
// the global ipc_state, so they rely on test.sh running one test thread.

package activity_monitor

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

IPC_TEST_MB :: f64(1 << 20)
IPC_TEST_NOW_UNIX :: i64(1_700_000_040) // aligned to a minute

Ipc_Test_Input :: struct {
	samples: []Process_Sample,
	groups:  []Group_Sample,
	trends:  []Group_Trend,
	tracker: Tracker,
	config:  Config,
	orphans: Orphan_Stopped_Summary,
}

// ipc_test_input builds three groups in temporary storage: "leader" ranks first
// on its window average, "writer" second on disk writes without a trend, and
// "steady" last although its current CPU is the highest. PID 10 is stopped and
// orphaned.
ipc_test_input :: proc() -> (input: Ipc_Test_Input) {
	input.config = config_defaults()
	input.config.theme = .Dark
	input.config.row_order = .Stable

	samples := make([]Process_Sample, 4, context.temp_allocator)
	samples[0] = {pid = 10, ppid = 1, state = .Stopped, start_unix = IPC_TEST_NOW_UNIX - 7200, name = "steady", detail = "app/worker.py", cpu_fraction = 0.5, gpu_fraction = 0.25, memory_bytes = 1 << 29}
	samples[1] = {pid = 11, ppid = 500, state = .Running, start_unix = IPC_TEST_NOW_UNIX - 60, name = "steady", cpu_fraction = 0.25, gpu_fraction = 0.5, memory_bytes = 1 << 29}
	samples[2] = {pid = 20, name = "leader", detail = "quote\"d", cpu_fraction = 0.25, memory_bytes = 1 << 20}
	samples[3] = {pid = 30, name = "writer", memory_bytes = 1 << 20, disk_write_bps = 75 * IPC_TEST_MB}
	input.samples = samples
	input.groups = group_samples(samples)

	orphans := make([]Orphan_Stopped_Process, 1, context.temp_allocator)
	orphans[0] = {
		pid          = 10,
		ppid         = 1,
		name         = "steady",
		detail       = "app/worker.py",
		memory_bytes = 1 << 29,
		start_unix   = IPC_TEST_NOW_UNIX - 7200,
		age_seconds  = 7200,
	}
	input.orphans = {count = 1, total_memory_bytes = 1 << 29, oldest_age_seconds = 7200, processes = orphans}

	history := make([]History_Sample, 3, context.temp_allocator)
	trends := make([]Group_Trend, 2, context.temp_allocator)
	trends[0] = {
		name            = "leader",
		samples         = history,
		cpu_avg         = 120,
		cpu_peak        = 200,
		memory_growth   = -4096,
		memory_peak     = 1 << 21,
		disk_write_avg  = 1024,
		disk_write_peak = 2048,
	}
	trends[1] = {name = "steady", samples = history[:2], cpu_avg = 30, cpu_peak = 75, memory_peak = 1 << 30}
	input.trends = trends

	input.tracker.episodes_cpu = make(map[string]Episode, context.temp_allocator)
	input.tracker.episodes_memory = make(map[string]Episode, context.temp_allocator)
	input.tracker.episodes_disk_write = make(map[string]Episode, context.temp_allocator)
	input.tracker.episodes_cpu["leader"] = {above_since = tick_at(400), alerted_at = tick_at(700), alerted = true}
	input.tracker.episodes_memory["steady"] = {above_since = tick_at(900)}
	input.tracker.episodes_disk_write["writer"] = {above_since = tick_at(700)}
	return
}

@(test)
test_ipc_build_snapshot_ranks_trends_and_episodes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	input := ipc_test_input()
	snap := ipc_build_snapshot(input.groups, input.samples, input.trends, &input.tracker, input.config, 12.5, 8, tick_at(1000), IPC_TEST_NOW_UNIX, orphans = input.orphans)
	defer ipc_snapshot_destroy(&snap)

	testing.expect_value(t, snap.captured_unix, IPC_TEST_NOW_UNIX)
	testing.expect_value(t, snap.version, VERSION)
	testing.expect_value(t, snap.total_cpu_percent, 12.5)
	testing.expect_value(t, snap.cpu_cores, 8)
	testing.expect_value(t, snap.process_count, 4)
	testing.expect_value(t, len(snap.config.safelist), len(input.config.safelist))
	testing.expect_value(t, len(snap.processes), 4)
	if !testing.expect_value(t, len(snap.groups), 3) || !testing.expect_value(t, len(snap.active_episodes), 3) {
		return
	}

	leader, writer, steady := snap.groups[0], snap.groups[1], snap.groups[2]
	testing.expect_value(t, leader.name, "leader")
	testing.expect_value(t, leader.rank, 1)
	testing.expect_value(t, leader.urgency, 2.0)
	testing.expect_value(t, leader.window_cpu_avg, 120.0)
	testing.expect_value(t, leader.window_cpu_peak, 200.0)
	testing.expect_value(t, leader.window_memory_growth, i64(-4096))
	testing.expect_value(t, leader.window_memory_peak, u64(1 << 21))
	testing.expect_value(t, leader.window_disk_avg, 1024.0)
	testing.expect_value(t, leader.window_disk_peak, 2048.0)
	testing.expect_value(t, leader.window_samples, 3)

	testing.expect_value(t, writer.name, "writer")
	testing.expect_value(t, writer.rank, 2)
	testing.expect_value(t, writer.urgency, 1.5)
	testing.expect_value(t, writer.window_samples, 0)

	testing.expect_value(t, steady.name, "steady")
	testing.expect_value(t, steady.rank, 3)
	testing.expect_value(t, steady.urgency, 0.5)
	testing.expect_value(t, steady.count, 2)
	testing.expect_value(t, steady.cpu_percent, 75.0)
	testing.expect_value(t, steady.gpu_percent, 75.0)
	testing.expect_value(t, steady.memory_bytes, u64(1 << 30))
	testing.expect_value(t, len(steady.pids), 2)

	testing.expect_value(t, snap.processes[0], Ipc_Process{
		pid          = 10,
		ppid         = 1,
		state        = "T",
		start_unix   = IPC_TEST_NOW_UNIX - 7200,
		name         = "steady",
		detail       = "app/worker.py",
		cpu_percent  = 50,
		gpu_percent  = 25,
		memory_bytes = 1 << 29,
	})
	testing.expect_value(t, snap.processes[1].state, "R")
	testing.expect_value(t, snap.processes[2].state, "?")

	ipc_test_expect_orphans(t, snap.orphaned_stopped, input.orphans)
	if len(snap.orphaned_stopped.processes) > 0 {
		testing.expect(
			t,
			raw_data(snap.orphaned_stopped.processes) != raw_data(input.orphans.processes),
			"the snapshot owns its orphan rows",
		)
	}

	// Longest-running episode first.
	testing.expect_value(t, snap.active_episodes[0], Ipc_Episode{
		kind                       = "cpu",
		name                       = "leader",
		sustained_seconds          = 600,
		threshold_seconds          = 300,
		alerted                    = true,
		cooldown_remaining_seconds = 1500,
	})
	testing.expect_value(t, snap.active_episodes[1], Ipc_Episode{
		kind              = "disk_write",
		name              = "writer",
		sustained_seconds = 300,
		threshold_seconds = 300,
	})
	testing.expect_value(t, snap.active_episodes[2], Ipc_Episode{
		kind              = "memory",
		name              = "steady",
		sustained_seconds = 100,
		threshold_seconds = 300,
	})
}

@(test)
test_ipc_build_rollup_data_window_and_buckets :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	base := IPC_TEST_NOW_UNIX
	r: Rollup
	defer rollup_destroy(&r)
	rollup_append(&r, []Group_Sample{{name = "Old", cpu_percent = 10}}, base - 7200, 60)
	rollup_append(&r, []Group_Sample{{name = "Gone", cpu_percent = 20}}, base - 600, 60)
	rollup_append(&r, []Group_Sample{{name = "Live", cpu_percent = 40, memory_bytes = 1000}}, base - 60, 30)
	rollup_append(&r, []Group_Sample{{name = "Live", cpu_percent = 80, memory_bytes = 3000}}, base - 30, 30)
	rollup_append(&r, []Group_Sample{{name = "Live", cpu_percent = 100, memory_bytes = 2000}}, base, 60)

	config := config_defaults()
	live := []Group_Sample{{name = "Live", count = 3}}

	hour := ipc_build_rollup_data(&r, live, base + 5, config, 1, true, "")
	defer ipc_rollup_data_destroy(&hour)
	testing.expect_value(t, hour.window_hours, 1.0)
	testing.expect_value(t, hour.recorded_span_seconds, i64(660))
	testing.expect_value(t, hour.total_groups, 2)
	testing.expect_value(t, hour.active_groups, 1)
	testing.expect_value(t, hour.exited_groups, 1)
	if !testing.expect_value(t, len(hour.groups), 2) {
		return
	}
	first, second := hour.groups[0], hour.groups[1]
	testing.expect_value(t, first.name, "Live")
	testing.expect_value(t, first.rank, 1)
	testing.expect(t, first.active, "a live group is active")
	testing.expect_value(t, first.active_count, 3)
	testing.expect_value(t, first.active_minutes, 2)
	testing.expect_value(t, first.cpu_peak_percent, 100.0)
	testing.expect_value(t, first.memory_avg_bytes, u64(2000))
	testing.expect_value(t, first.memory_peak_bytes, u64(3000))
	testing.expect_value(t, second.name, "Gone")
	testing.expect_value(t, second.rank, 2)
	testing.expect(t, !second.active, "an exited group is not active")
	testing.expect_value(t, second.last_seen_ago_seconds, i64(600))

	if testing.expect_value(t, len(first.buckets), 2) {
		testing.expect_value(t, first.buckets[0].minute, base - 60)
		testing.expect_value(t, first.buckets[0].samples, u32(2))
		testing.expect_value(t, first.buckets[0].cpu_avg, 60.0)
		testing.expect_value(t, first.buckets[0].cpu_peak, 80.0)
		testing.expect_value(t, first.buckets[0].memory_avg_bytes, u64(2000))
		testing.expect_value(t, first.buckets[0].memory_peak_bytes, u64(3000))
		testing.expect_value(t, first.buckets[1].minute, base)
		testing.expect_value(t, first.buckets[1].cpu_avg, 100.0)
	}

	// Zero hours means the full window; the filter narrows rows, not counts.
	filtered := ipc_build_rollup_data(&r, live, base + 5, config, 0, false, "oL")
	defer ipc_rollup_data_destroy(&filtered)
	testing.expect_value(t, filtered.window_hours, 8.0)
	testing.expect_value(t, filtered.total_groups, 3)
	testing.expect_value(t, filtered.active_groups, 1)
	testing.expect_value(t, filtered.exited_groups, 2)
	if testing.expect_value(t, len(filtered.groups), 1) {
		testing.expect_value(t, filtered.groups[0].name, "Old")
		testing.expect_value(t, filtered.groups[0].rank, 3) // its rank among all groups
		testing.expect_value(t, len(filtered.groups[0].buckets), 0)
	}

	// Exact names and the substring filter are a union.
	named := ipc_build_rollup_data(&r, live, base + 5, config, 0, false, "old", names = []string{"Gone"})
	defer ipc_rollup_data_destroy(&named)
	if testing.expect_value(t, len(named.groups), 2) {
		testing.expect_value(t, named.groups[0].name, "Gone")
		testing.expect_value(t, named.groups[0].rank, 2)
		testing.expect_value(t, named.groups[1].name, "Old")
		testing.expect_value(t, named.groups[1].rank, 3)
	}

	// Only the first bucket_limit groups after sorting and limiting carry buckets.
	limited := ipc_build_rollup_data(&r, live, base + 5, config, 0, true, "", sort = "cpu_peak", limit = 2, bucket_limit = 1)
	defer ipc_rollup_data_destroy(&limited)
	testing.expect_value(t, limited.total_groups, 3)
	if testing.expect_value(t, len(limited.groups), 2) {
		testing.expect_value(t, limited.groups[0].name, "Live")
		testing.expect_value(t, len(limited.groups[0].buckets), 2)
		testing.expect_value(t, limited.groups[1].name, "Gone")
		testing.expect_value(t, len(limited.groups[1].buckets), 0)
	}

	exited := ipc_build_rollup_data(&r, live, base + 5, config, 0, false, "", limit = 1, activity = "exited")
	defer ipc_rollup_data_destroy(&exited)
	if testing.expect_value(t, len(exited.groups), 1) {
		testing.expect_value(t, exited.groups[0].name, "Gone")
	}

	tiny := ipc_build_rollup_data(&r, live, base + 5, config, 0.001, false, "")
	defer ipc_rollup_data_destroy(&tiny)
	testing.expect_value(t, tiny.window_hours, IPC_MIN_HOURS)
	testing.expect_value(t, tiny.total_groups, 1)
}

ipc_test_expect_orphans :: proc(t: ^testing.T, got, want: Orphan_Stopped_Summary) {
	testing.expect_value(t, got.count, want.count)
	testing.expect_value(t, got.total_memory_bytes, want.total_memory_bytes)
	testing.expect_value(t, got.oldest_age_seconds, want.oldest_age_seconds)
	if testing.expect_value(t, len(got.processes), len(want.processes)) {
		for process, index in want.processes {
			testing.expect_value(t, got.processes[index], process)
		}
	}
}

// ipc_test_expect_snapshot compares every field of two snapshots.
ipc_test_expect_snapshot :: proc(t: ^testing.T, got, want: Ipc_Snapshot) {
	testing.expect_value(t, got.captured_unix, want.captured_unix)
	testing.expect_value(t, got.daemon_pid, want.daemon_pid)
	testing.expect_value(t, got.version, want.version)
	testing.expect_value(t, got.total_cpu_percent, want.total_cpu_percent)
	testing.expect_value(t, got.cpu_cores, want.cpu_cores)
	testing.expect_value(t, got.process_count, want.process_count)

	a, b := got.config, want.config
	testing.expect_value(t, a.interval_seconds, b.interval_seconds)
	testing.expect_value(t, a.window_seconds, b.window_seconds)
	testing.expect_value(t, a.cpu_percent, b.cpu_percent)
	testing.expect_value(t, a.memory_mb, b.memory_mb)
	testing.expect_value(t, a.disk_write_mb_per_s, b.disk_write_mb_per_s)
	testing.expect_value(t, a.sustained_seconds, b.sustained_seconds)
	testing.expect_value(t, a.cooldown_seconds, b.cooldown_seconds)
	testing.expect_value(t, a.show_cpu, b.show_cpu)
	testing.expect_value(t, a.show_gpu, b.show_gpu)
	testing.expect_value(t, a.show_memory, b.show_memory)
	testing.expect_value(t, a.show_disk_write, b.show_disk_write)
	testing.expect_value(t, a.show_window_cpu, b.show_window_cpu)
	testing.expect_value(t, a.show_window_memory, b.show_window_memory)
	testing.expect_value(t, a.auto_update, b.auto_update)
	testing.expect_value(t, a.launch_at_login, b.launch_at_login)
	testing.expect_value(t, a.theme, b.theme)
	testing.expect_value(t, a.row_order, b.row_order)
	testing.expect_value(t, a.font_size, b.font_size)
	testing.expect_value(t, a.orphan_stopped_grace_seconds, b.orphan_stopped_grace_seconds)
	testing.expect_value(t, a.orphan_stopped_memory_mb, b.orphan_stopped_memory_mb)
	testing.expect_value(t, a.orphan_stopped_count, b.orphan_stopped_count)
	testing.expect_value(t, a.orphan_stopped_auto_reap, b.orphan_stopped_auto_reap)
	testing.expect_value(t, a.orphan_stopped_auto_reap_memory_mb, b.orphan_stopped_auto_reap_memory_mb)
	testing.expect_value(t, a.orphan_stopped_min_process_mb, b.orphan_stopped_min_process_mb)
	if testing.expect_value(t, len(a.safelist), len(b.safelist)) {
		for entry, index in b.safelist {
			testing.expect_value(t, a.safelist[index], entry)
		}
	}

	if testing.expect_value(t, len(got.groups), len(want.groups)) {
		for w, index in want.groups {
			g := got.groups[index]
			testing.expect_value(t, g.rank, w.rank)
			testing.expect_value(t, g.name, w.name)
			testing.expect_value(t, g.count, w.count)
			testing.expect_value(t, g.safelisted, w.safelisted)
			testing.expect_value(t, g.urgency, w.urgency)
			testing.expect_value(t, g.cpu_percent, w.cpu_percent)
			testing.expect_value(t, g.gpu_percent, w.gpu_percent)
			testing.expect_value(t, g.memory_bytes, w.memory_bytes)
			testing.expect_value(t, g.disk_write_bps, w.disk_write_bps)
			testing.expect_value(t, g.window_cpu_avg, w.window_cpu_avg)
			testing.expect_value(t, g.window_cpu_peak, w.window_cpu_peak)
			testing.expect_value(t, g.window_memory_growth, w.window_memory_growth)
			testing.expect_value(t, g.window_memory_peak, w.window_memory_peak)
			testing.expect_value(t, g.window_disk_avg, w.window_disk_avg)
			testing.expect_value(t, g.window_disk_peak, w.window_disk_peak)
			testing.expect_value(t, g.window_samples, w.window_samples)
			if testing.expect_value(t, len(g.pids), len(w.pids)) {
				for pid, pid_index in w.pids {
					testing.expect_value(t, g.pids[pid_index], pid)
				}
			}
		}
	}
	if testing.expect_value(t, len(got.processes), len(want.processes)) {
		for process, index in want.processes {
			testing.expect_value(t, got.processes[index], process)
		}
	}
	if testing.expect_value(t, len(got.active_episodes), len(want.active_episodes)) {
		for episode, index in want.active_episodes {
			testing.expect_value(t, got.active_episodes[index], episode)
		}
	}
	ipc_test_expect_orphans(t, got.orphaned_stopped, want.orphaned_stopped)
}

@(test)
test_ipc_socket_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	path := fmt.tprintf("/tmp/hw_am_test_%d.sock", os.get_pid())
	defer _ = os.remove(fmt.tprintf("%s.lock", path))
	if !testing.expect(t, ipc_start(path), "the server must start") {
		return
	}
	defer ipc_stop()
	testing.expect(t, !ipc_start(path), "a running server is not replaced")

	_, early_ok := ipc_client_query_state(path)
	testing.expect(t, !early_ok, "there is no state before the first snapshot")

	input := ipc_test_input()
	now := tick_at(1000)
	ipc_update_snapshot(input.groups, input.samples, input.trends, &input.tracker, input.config, 12.5, 8, now, IPC_TEST_NOW_UNIX, input.orphans)

	pid, version, captured_unix, ping_ok := ipc_client_ping(path)
	defer delete(version)
	testing.expect(t, ping_ok, "ping must succeed")
	testing.expect_value(t, pid, i32(os.get_pid()))
	testing.expect_value(t, version, VERSION)
	testing.expect_value(t, captured_unix, IPC_TEST_NOW_UNIX)

	want := ipc_build_snapshot(input.groups, input.samples, input.trends, &input.tracker, input.config, 12.5, 8, now, IPC_TEST_NOW_UNIX, orphans = input.orphans)
	defer ipc_snapshot_destroy(&want)
	got, state_ok := ipc_client_query_state(path)
	defer ipc_snapshot_destroy(&got)
	if testing.expect(t, state_ok, "state must succeed") {
		ipc_test_expect_snapshot(t, got, want)
		ipc_test_expect_orphans(t, got.orphaned_stopped, input.orphans)
	}

	rollup, rollup_ok := ipc_client_query_rollup(hours = 2, path = path)
	defer ipc_rollup_data_destroy(&rollup)
	testing.expect(t, rollup_ok, "rollup must succeed")
	testing.expect_value(t, rollup.window_hours, 2.0)

	ipc_stop()
	testing.expect(t, !os.exists(path), "stopping removes the socket")
	_, _, _, stopped_ok := ipc_client_ping(path)
	testing.expect(t, !stopped_ok, "a stopped server does not answer")
}

@(test)
test_ipc_stop_cuts_off_stalled_client :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	path := fmt.tprintf("/tmp/hw_am_stall_%d.sock", os.get_pid())
	defer _ = os.remove(fmt.tprintf("%s.lock", path))
	if !testing.expect(t, ipc_start(path), "the server must start") {
		return
	}
	defer ipc_stop()
	client, _, connected := ipc_connect(path)
	if !testing.expect(t, connected, "the client must connect") {
		return
	}
	defer _ = posix.close(client)
	time.sleep(100 * time.Millisecond) // let the server block on the silent client

	start := time.tick_now()
	ipc_stop()
	testing.expect(t, time.tick_since(start) < 500 * time.Millisecond, "a stalled client must not delay ipc_stop")
}

@(test)
test_ipc_start_respects_lock_and_retries :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	path := fmt.tprintf("/tmp/hw_am_lock_%d.sock", os.get_pid())
	lock_path := fmt.tprintf("%s.lock", path)
	defer _ = os.remove(lock_path)
	lock_fd := posix.open(
		strings.clone_to_cstring(lock_path, context.temp_allocator),
		{.CREAT, .RDWR, .CLOEXEC},
		posix.mode_t{.IRUSR, .IWUSR},
	)
	if !testing.expect(t, lock_fd >= 0, "the lock file must open") {
		return
	}
	testing.expect(t, flock(lock_fd, IPC_LOCK_EX | IPC_LOCK_NB) == 0, "the test must hold the lock")

	config := config_defaults()
	testing.expect(t, !ipc_start_with_config(config, path), "a held lock refuses the start")
	testing.expect(t, !os.exists(path), "a refused start must not bind the path")

	_ = posix.close(lock_fd) // the other daemon exits
	ipc_ensure_started(config, path)
	defer ipc_stop()
	_, version, _, ok := ipc_client_ping(path)
	defer delete(version)
	testing.expect(t, ok, "the retry must serve the socket")

	ipc_stop()
	ipc_ensure_started(config, path)
	testing.expect(t, !os.exists(path), "a stopped server is not revived")
}

@(test)
test_ipc_json_options_encode_non_finite_as_null :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	snap := Ipc_Snapshot{total_cpu_percent = math.nan_f64(), cpu_cores = 8}
	data, err := json.marshal(snap, IPC_JSON_OPTIONS, context.temp_allocator)
	testing.expect(t, err == nil, "IPC JSON must marshal a NaN snapshot")
	testing.expect(t, strings.contains(string(data), `"total_cpu_percent":null`), "NaN must encode as null, never NaN")
	testing.expect(t, !strings.contains(string(data), "NaN"), "non-finite values must not break IPC JSON")
}

@(test)
test_ipc_update_snapshot_after_stop_does_not_publish :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	path := fmt.tprintf("/tmp/hw_am_poststop_%d.sock", os.get_pid())
	defer _ = os.remove(fmt.tprintf("%s.lock", path))
	if !testing.expect(t, ipc_start(path), "the server must start") {
		return
	}
	input := ipc_test_input()
	now := tick_at(1000)
	ipc_update_snapshot(input.groups, input.samples, input.trends, &input.tracker, input.config, 12.5, 8, now, IPC_TEST_NOW_UNIX, input.orphans)
	ipc_stop()
	testing.expect(t, !ipc_state.has_snapshot, "stop drops the cached snapshot")
	// After ipc_stop a tick must destroy the fresh snapshot instead of
	// publishing a leaked one nobody will ever free.
	ipc_update_snapshot(input.groups, input.samples, input.trends, &input.tracker, input.config, 12.5, 8, now, IPC_TEST_NOW_UNIX, input.orphans)
	testing.expect(t, !ipc_state.has_snapshot, "a post-stop snapshot must not be published")
}
