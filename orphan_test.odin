package activity_monitor

import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/darwin"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(test)
test_orphan_stopped_detect_filters_and_alert_cooldown :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	samples := []Process_Sample{
		{pid = 10, ppid = 1, state = .Running, start_unix = 100},
		{pid = 11, ppid = 2, state = .Stopped, start_unix = 100},
		{pid = 12, ppid = 1, state = .Stopped, start_unix = 901},
		{pid = 13, ppid = 1, state = .Stopped, start_unix = 100, name = "safe-wrapper"},
		{pid = 14, ppid = 1, state = .Stopped, start_unix = 0},
		{pid = 15, ppid = 1, state = .Stopped, start_unix = 100, memory_bytes = 10},
		{pid = 16, ppid = 1, state = .Stopped, start_unix = 900, memory_bytes = 20},
		{pid = 18, ppid = 1, state = .Stopped, start_unix = 500, memory_bytes = 20},
		{pid = 17, ppid = 1, state = .Stopped, start_unix = 500, memory_bytes = 20, name = "tool", detail = "job"},
	}
	src := orphan_stopped_detect(samples, 1000, 100, {"safe"})
	summary := orphan_stopped_summary_clone(src)
	orphan_stopped_summary_destroy(&src)
	defer orphan_stopped_summary_destroy(&summary)
	expected := [?]i32{17, 18, 16, 15}
	testing.expect_value(t, summary.count, len(expected))
	if !testing.expect(t, len(summary.processes) == len(expected)) do return
	testing.expect_value(t, summary.total_memory_bytes, u64(70))
	testing.expect_value(t, summary.oldest_age_seconds, i64(900))
	testing.expect_value(t, summary.processes[0].name, "tool")
	testing.expect_value(t, summary.processes[0].detail, "job")
	for pid, i in expected {
		testing.expect_value(t, summary.processes[i].pid, pid)
	}

	tracker: Tracker
	defer tracker_destroy(&tracker)
	policy := Policy{cooldown = 60 * time.Second, orphan_stopped_memory_bytes = 70}
	alert, due := tracker_evaluate_orphaned_stopped(&tracker, summary, tick_at(0), policy)
	testing.expect(t, due && alert.kind == .Orphaned_Stopped)
	testing.expect_value(t, alert.sustained, 900 * time.Second)
	testing.expect_value(t, alert.memory_bytes, summary.total_memory_bytes)
	testing.expect_value(t, alert.count, summary.count)
	testing.expect_value(t, alert_kind_text(alert.kind), "orphaned_stopped")
	testing.expect_value(t, alert_title(alert), "Frozen orphaned processes")
	testing.expect(t, strings.contains(alert_description(alert), "17, 18, 16, 15"))
	_, due = tracker_evaluate_orphaned_stopped(&tracker, summary, tick_at(59), policy)
	testing.expect(t, !due)
	_, due = tracker_evaluate_orphaned_stopped(&tracker, summary, tick_at(60), policy)
	testing.expect(t, due)
	// Oscillating around the memory threshold keeps the cooldown.
	dipped := summary
	dipped.total_memory_bytes = 69
	_, due = tracker_evaluate_orphaned_stopped(&tracker, dipped, tick_at(61), policy)
	testing.expect(t, !due && tracker.orphan_alerted)
	_, due = tracker_evaluate_orphaned_stopped(&tracker, summary, tick_at(62), policy)
	testing.expect(t, !due, "a dip must not bypass the cooldown")
	// No orphans left ends the episode, so the next one alerts at once.
	_, due = tracker_evaluate_orphaned_stopped(&tracker, {}, tick_at(63), policy)
	testing.expect(t, !due && !tracker.orphan_alerted)
	policy.orphan_stopped_memory_bytes = 0
	policy.orphan_stopped_count = summary.count
	_, due = tracker_evaluate_orphaned_stopped(&tracker, summary, tick_at(64), policy)
	testing.expect(t, due)
}

@(test)
test_orphan_tracker_measures_time_stopped :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tracker: Orphan_Tracker
	defer orphan_tracker_destroy(&tracker)
	now := i64(100_000)
	samples := []Process_Sample{
		{pid = 20, ppid = 1, state = .Stopped, start_unix = now - 7200, name = "job", memory_bytes = 10},
	}
	detect :: proc(samples: []Process_Sample, now: i64, mono_s: f64, tracker: ^Orphan_Tracker) -> Orphan_Stopped_Summary {
		return orphan_stopped_detect(samples, now, 900, nil, context.temp_allocator, tracker, tick_at(mono_s))
	}
	testing.expect_value(t, detect(samples, now, 100, nil).count, 1) // single scan: launch age
	testing.expect_value(t, detect(samples, now, 100, &tracker).count, 0)
	// Advancing wall-clock time by an hour must not bypass the monotonic grace.
	testing.expect_value(t, detect(samples, now + 3600, 110, &tracker).count, 0)
	testing.expect_value(t, detect(samples, now + 3600, 999, &tracker).count, 0)
	summary := detect(samples, now + 3600, 1000, &tracker)
	testing.expect_value(t, summary.count, 1)
	testing.expect_value(t, summary.oldest_age_seconds, i64(900))

	samples[0].state = .Running
	testing.expect_value(t, detect(samples, now + 910, 1010, &tracker).count, 0)
	testing.expect_value(t, len(tracker.stopped_since), 0)
	samples[0].state = .Stopped
	testing.expect_value(t, detect(samples, now + 920, 1020, &tracker).count, 0)
	testing.expect_value(t, detect(samples, now + 1819, 1919, &tracker).count, 0)
	testing.expect_value(t, detect(samples, now + 1820, 1920, &tracker).count, 1)

	samples[0].start_unix = now + 1821 // the pid was reused
	testing.expect_value(t, detect(samples, now + 1830, 1930, &tracker).count, 0)
	testing.expect_value(t, len(tracker.stopped_since), 1)
	testing.expect_value(t, detect(nil, now + 1840, 1940, &tracker).count, 0)
	testing.expect_value(t, len(tracker.stopped_since), 0)
}

@(test)
test_orphan_excludes_apps_and_system :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	excluded := [?]string{
		"",
		"/Applications/Ghostty.app/Contents/MacOS/ghostty",
		"/System/Library/CoreServices/Finder",
		"/usr/libexec/secd",
		"/Library/Apple/System/Library/tool",
	}
	tracker: Orphan_Tracker
	defer orphan_tracker_destroy(&tracker)
	for path in excluded {
		testing.expectf(t, orphan_is_excluded_path(path), "%q should be excluded", path)
		samples := []Process_Sample{
			{pid = 30, ppid = 1, state = .Stopped, start_unix = 100, name = "job", is_app_or_system = orphan_is_excluded_path(path)},
		}
		testing.expect_value(t, orphan_stopped_detect(samples, 1000, 0, nil, context.temp_allocator).count, 0)
		testing.expect_value(t, orphan_stopped_detect(samples, 1000, 0, nil, context.temp_allocator, &tracker).count, 0)
	}
	testing.expect_value(t, len(tracker.stopped_since), 0)
	included := [?]string{"/bin/sleep", "/opt/homebrew/bin/node", "/Users/me/System/tool"}
	for path in included {
		testing.expectf(t, !orphan_is_excluded_path(path), "%q should not be excluded", path)
	}
}

@(test)
test_orphan_filter_killed :: proc(t: ^testing.T) {
	samples := []Process_Sample{{pid = 1}, {pid = 40}, {pid = 41}, {pid = 42}}
	processes := []Orphan_Stopped_Process{
		{pid = 40, memory_bytes = 100, age_seconds = 5000},
		{pid = 41, memory_bytes = 20, age_seconds = 1000},
		{pid = 42, memory_bytes = 3, age_seconds = 2000},
	}
	orphans := Orphan_Stopped_Summary{count = 3, total_memory_bytes = 123, oldest_age_seconds = 5000, processes = processes}

	kept, left := orphan_filter_killed(samples, orphans, {40}, context.allocator)
	defer delete(kept)
	defer delete(left.processes)
	testing.expect_value(t, len(kept), 3)
	for s in kept do testing.expect(t, s.pid != 40)
	testing.expect_value(t, left.count, 2)
	testing.expect_value(t, len(left.processes), 2)
	for p in left.processes do testing.expect(t, p.pid != 40)
	testing.expect_value(t, left.total_memory_bytes, u64(23))
	testing.expect_value(t, left.oldest_age_seconds, i64(2000))

	rest, none := orphan_filter_killed(samples, orphans, {40, 41, 42}, context.allocator)
	defer delete(rest)
	defer delete(none.processes)
	testing.expect_value(t, len(rest), 1)
	testing.expect_value(t, none.count, 0)
	testing.expect_value(t, none.total_memory_bytes, u64(0))
	testing.expect_value(t, none.oldest_age_seconds, i64(0))
}

@(test)
test_orphan_ps_states :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rows := parse_ps_output("42 1 T+ 128 0:00.01 /bin/sleep\n43 42 U 32 0:00.02 /bin/sh")
	if !testing.expect(t, len(rows) == 2) do return
	testing.expect_value(t, rows[0].ppid, i32(1))
	testing.expect(t, rows[0].state == .Stopped && rows[1].state == .Sleeping)
	testing.expect_value(t, rows[0].rss_bytes, u64(128 * 1024))
}

@(private="file")
orphan_test_cleanup :: proc(pid: posix.pid_t) {
	if pid <= 1 do return
	posix.kill(pid, .SIGKILL)
	// launchd owns the grandchild after reparenting, so ECHILD is expected.
	status: i32
	for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
}

@(private="file")
orphan_test_stopped :: proc(pid: posix.pid_t, parent: i32) -> bool {
	bsd: darwin.proc_bsdinfo
	return darwin.proc_pidinfo(pid, .BSDINFO, 0, &bsd, i32(size_of(bsd))) == i32(size_of(bsd)) &&
	       i32(bsd.pbi_ppid) == parent && bsd.pbi_status == PROC_STATUS_STOPPED
}

@(test)
test_orphan_stopped_synthetic_end_to_end :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	active, active_err := os.process_start({command = {"/bin/sleep", "30"}})
	if !testing.expect(t, active_err == nil) do return
	active_pid := posix.pid_t(active.pid)
	defer orphan_test_cleanup(active_pid)

	child, child_err := os.process_start({command = {"/bin/sleep", "30"}})
	if !testing.expect(t, child_err == nil) do return
	child_pid := posix.pid_t(child.pid)
	defer orphan_test_cleanup(child_pid)
	if !testing.expect(t, posix.kill(child_pid, .SIGSTOP) == .OK) do return

	r, w, pipe_err := os.pipe()
	if !testing.expect(t, pipe_err == nil) do return
	defer os.close(r)
	// Give sleep time to exec and redirect stdout before stopping it. If the
	// PID cannot be handed off, the shell must clean up its own stopped child.
	script := `/bin/sleep 30 </dev/null >/dev/null 2>&1 & p=$!
trap 'kill -KILL "$p" 2>/dev/null' EXIT
/bin/sleep 0.05
kill -STOP "$p" && printf "%d\n" "$p" || exit 1
trap - EXIT`
	shell, shell_err := os.process_start({command = {"/bin/sh", "-c", script}, stdout = w})
	os.close(w)
	if !testing.expect(t, shell_err == nil) do return
	shell_pid := posix.pid_t(shell.pid)
	status: i32
	waited := posix.waitpid(shell_pid, &status, {})
	for waited < 0 && posix.errno() == .EINTR {
		waited = posix.waitpid(shell_pid, &status, {})
	}
	buf: [32]byte
	fd := posix.FD(os.fd(r))
	n := posix.read(fd, &buf[0], len(buf))
	for n < 0 && posix.errno() == .EINTR {
		n = posix.read(fd, &buf[0], len(buf))
	}
	if !testing.expect(t, n > 0) do return
	value, parsed := strconv.parse_i64(strings.trim_space(string(buf[:n])))
	if !testing.expect(t, parsed && value > 1 && value <= i64(max(i32))) do return
	grandchild := posix.pid_t(value)
	gone := false
	defer {
		if !gone do orphan_test_cleanup(grandchild)
	}
	if !testing.expect(t, waited == shell_pid && posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0) do return

	started := time.tick_now()
	for !orphan_test_stopped(grandchild, 1) || !orphan_test_stopped(child_pid, i32(os.get_pid())) {
		if !testing.expect(t, time.tick_since(started) < time.Second, "waiting for stopped children and reparenting") do return
		time.sleep(20 * time.Millisecond)
	}
	sampler: Sampler
	defer sampler_destroy(&sampler)
	samples, ok := sampler_scan_checked(&sampler)
	if !testing.expect(t, ok) do return
	now := time.time_to_unix(time.now())
	summary := orphan_stopped_detect(samples, now, 0, DEFAULT_SAFELIST[:])
	defer orphan_stopped_summary_destroy(&summary)
	found := false
	for p in summary.processes {
		testing.expect(t, p.pid != i32(active_pid) && p.pid != i32(child_pid))
		if p.pid == i32(grandchild) do found = true
	}
	if !testing.expect(t, found, "the stopped grandchild should be detected") do return

	// Never pass unrelated processes from the machine-wide scan to the reaper.
	ids := [?]posix.pid_t{active_pid, child_pid, grandchild}
	targets: [3]Orphan_Stopped_Process
	for pid, i in ids {
		for s in samples {
			if s.pid != i32(pid) do continue
			targets[i] = {pid = s.pid, start_unix = s.start_unix}
			if pid == grandchild {
				testing.expect(t, s.state == .Stopped && s.ppid == 1 && s.memory_bytes > 0)
			} else {
				testing.expect_value(t, s.ppid, i32(os.get_pid()))
				testing.expect(t, (s.state == .Stopped) == (pid == child_pid))
			}
			break
		}
		if !testing.expect(t, targets[i].start_unix > 0) do return
	}
	// A tracker that never saw the process stopped must block the kill.
	untracked: Orphan_Tracker
	defer orphan_tracker_destroy(&untracked)
	blocked := orphan_stopped_reap(targets[:], now, 0, 0, DEFAULT_SAFELIST[:], context.temp_allocator, &untracked)
	testing.expect_value(t, blocked.killed, 0)
	testing.expect_value(t, blocked.skipped, 3)

	result := orphan_stopped_reap(targets[:], now, 0, 0, DEFAULT_SAFELIST[:])
	defer orphan_reap_result_destroy(&result)
	testing.expect_value(t, result.killed, 1)
	testing.expect_value(t, result.skipped, 2)
	testing.expect(t, result.reclaimed_bytes > 0)
	testing.expect(t, len(result.pids) == 1 && result.pids[0] == i32(grandchild))
	started = time.tick_now()
	for time.tick_since(started) < 500 * time.Millisecond {
		if posix.kill(grandchild, .NONE) != .OK && posix.errno() == .ESRCH {
			gone = true
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, gone, "launchd should reap the killed grandchild")
	testing.expect(t, posix.kill(active_pid, .NONE) == .OK)
	testing.expect(t, posix.kill(child_pid, .NONE) == .OK)
}
