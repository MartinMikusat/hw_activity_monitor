package activity_monitor

import "core:math"
import "core:sys/posix"
import "core:testing"

@(test)
test_sampler_pid_reuse :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sampler: Sampler
	sampler.previous_native = make(map[posix.pid_t]Prev_Native, context.temp_allocator)
	sampler.details = make(map[posix.pid_t]Detail_Entry, context.temp_allocator)
	pid := posix.pid_t(42)
	sampler.previous_native[pid] = Prev_Native{10, 20, 100}
	sampler.details[pid] = Detail_Entry{name = "node", detail = "old.js", start_abstime = 100}
	current := Prev_Native{30, 50, 100}
	old, entry, cached := sampler_native_previous(&sampler, pid, current, "node")
	testing.expect(t, cached && entry.detail == "old.js")
	testing.expect_value(t, old.cpu_ticks, u64(10))
	testing.expect_value(t, old.disk_write, u64(20))

	current.start_abstime = 200
	old, entry, cached = sampler_native_previous(&sampler, pid, current, "node")
	testing.expect(t, !cached && entry.detail == "")
	testing.expect_value(t, old.cpu_ticks, current.cpu_ticks)
	testing.expect_value(t, old.disk_write, current.disk_write)
}

@(test)
test_parse_ps_time :: proc(t: ^testing.T) {
	Case :: struct {
		input:    string,
		expected: f64,
		ok:       bool,
	}
	cases := [?]Case{
		{"0:00.00", 0.0, true},
		{"0:00.05", 0.05, true},
		{"147:42.08", 147 * 60 + 42.08, true},
		{"866:06.49", 866 * 60 + 6.49, true},
		{"1:02:03.45", 3600 + 120 + 3.45, true},
		{"2-03:04:05.10", 2 * 86400 + 3 * 3600 + 4 * 60 + 5.10, true},
		{"12:34", 12 * 60 + 34, true},
		{"", 0, false},
		{"invalid", 0, false},
		{":12.34", 0, false},
		{"-1:00.00", 0, false},
	}

	for c in cases {
		got, ok := parse_ps_time(c.input)
		testing.expect_value(t, ok, c.ok)
		if c.ok {
			testing.expect(t, math.abs(got - c.expected) < 1e-6, "parsed ps time should match expected seconds")
		}
	}
}

@(test)
test_parse_ps_output :: proc(t: ^testing.T) {
	raw := `
  566  37456  22:19.82 /System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mds
  888 210448 147:42.08 /System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mds_stores
 1369 151376 227:48.78 /Applications/Brave Browser.app/Contents/MacOS/Brave Browser
    0   1024   0:00.00 kernel_task
  bad  1024   0:01.00 /usr/bin/bad
`
	rows := parse_ps_output(raw, context.temp_allocator)
	defer free_all(context.temp_allocator)
	wanted := make(map[posix.pid_t]struct{}, context.temp_allocator)
	wanted[888] = {}
	filtered := parse_ps_output(raw, context.temp_allocator, wanted)
	testing.expect(t, len(filtered) == 1 && filtered[0].name == "mds_stores")

	testing.expect_value(t, len(rows), 3)
	if len(rows) == 3 {
		testing.expect_value(t, i32(rows[0].pid), i32(566))
		testing.expect_value(t, rows[0].rss_bytes, u64(37456 * 1024))
		testing.expect_value(t, rows[0].name, "mds")

		testing.expect_value(t, i32(rows[1].pid), i32(888))
		testing.expect_value(t, rows[1].rss_bytes, u64(210448 * 1024))
		testing.expect_value(t, rows[1].name, "mds_stores")
		testing.expect(t, math.abs(rows[1].cpu_seconds - (147 * 60 + 42.08)) < 1e-6, "mds_stores cpu_seconds")

		testing.expect_value(t, i32(rows[2].pid), i32(1369))
		testing.expect_value(t, rows[2].name, "Brave Browser")
	}
}

@(test)
test_sampler_includes_system_processes :: proc(t: ^testing.T) {
	sampler: Sampler
	defer sampler_destroy(&sampler)

	samples := sampler_scan(&sampler, context.temp_allocator)
	defer free_all(context.temp_allocator)

	seen_pids := make(map[i32]struct{}, len(samples), context.temp_allocator)
	saw_launchd := false
	saw_spotlight_or_ws := false
	for s in samples {
		testing.expect(t, s.pid not_in seen_pids, "each pid should appear at most once")
		seen_pids[s.pid] = {}
		if s.pid == 1 && s.name == "launchd" {
			saw_launchd = true
		}
		if s.name == "mds" || s.name == "mds_stores" || s.name == "WindowServer" {
			saw_spotlight_or_ws = true
		}
	}
	testing.expect(t, saw_launchd, "sampler should include root-owned launchd (pid 1) via /bin/ps fallback")
	testing.expect(t, saw_spotlight_or_ws, "sampler should include system daemons (mds/mds_stores/WindowServer)")
}
