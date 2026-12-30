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
	policy.orphan_stopped_memory_bytes = 0
	_, due = tracker_evaluate_orphaned_stopped(&tracker, summary, tick_at(61), policy)
	testing.expect(t, !due && !tracker.orphan_alerted)
	policy.orphan_stopped_count = summary.count
	_, due = tracker_evaluate_orphaned_stopped(&tracker, summary, tick_at(62), policy)
	testing.expect(t, due)
	_, due = tracker_evaluate_orphaned_stopped(&tracker, {}, tick_at(63), policy)
	testing.expect(t, !due && !tracker.orphan_alerted)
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
