// Rollup tests: append is pure apart from its allocator, and save/load use
// scratch files in the working directory that each test removes.

package activity_monitor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// rollup_test_base is a Unix time aligned to a minute boundary.
rollup_test_base :: proc() -> i64 {
	return i64(1_700_000_000 / 60 * 60)
}

@(test)
test_rollup_buckets_multiple_ticks_same_minute :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rollup: Rollup
	defer rollup_destroy(&rollup)
	base := rollup_test_base()

	rollup_append(&rollup, []Group_Sample{{name = "hog", count = 1, cpu_percent = 50, memory_bytes = 100 << 20}}, base + 5, 5)
	rollup_append(&rollup, []Group_Sample{{name = "hog", count = 1, cpu_percent = 100, memory_bytes = 200 << 20}}, base + 35, 5)
	rollup_append(&rollup, []Group_Sample{{name = "hog", count = 1, cpu_percent = 30, memory_bytes = 300 << 20}}, base + 55, 5)
	rollup_append(&rollup, []Group_Sample{{name = "hog", count = 1, cpu_percent = 10, memory_bytes = 100 << 20}}, base + 60, 5)

	testing.expect_value(t, len(rollup.entries), 1)
	entry := rollup.entries["hog"]
	testing.expect_value(t, len(entry.buckets), 2)
	first := entry.buckets[0]
	testing.expect_value(t, first.minute, base)
	testing.expect_value(t, first.samples, u32(3))
	testing.expect_value(t, first.cpu_sum, f64(180))
	testing.expect_value(t, first.cpu_peak, f64(100))
	testing.expect(t, abs(first.cpu_seconds - 9.0) < 0.001, "cpu_seconds integrates (0.5 + 1.0 + 0.3) * 5")
	testing.expect_value(t, first.mem_sum, f64(600 << 20))
	testing.expect_value(t, first.mem_peak, u64(300 << 20))
	testing.expect_value(t, entry.buckets[1].minute, base + 60)
	testing.expect_value(t, entry.buckets[1].samples, u32(1))
}

@(test)
test_rollup_append_clamps_dt_and_ignores_backward_clock :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rollup: Rollup
	defer rollup_destroy(&rollup)
	base := rollup_test_base()

	// dt is clamped to one bucket: 100% for a clamped 60s is 60 core-seconds.
	rollup_append(&rollup, []Group_Sample{{name = "hog", cpu_percent = 100, memory_bytes = 100 << 20}}, base + 120, 120)
	entry := rollup.entries["hog"]
	testing.expect_value(t, len(entry.buckets), 1)
	testing.expect(t, abs(entry.buckets[0].cpu_seconds - 60.0) < 0.001, "dt clamped to 60")

	// A backward clock jump does not rewrite the later bucket.
	rollup_append(&rollup, []Group_Sample{{name = "hog", cpu_percent = 900, memory_bytes = 900 << 20}}, base, 60)
	entry = rollup.entries["hog"]
	testing.expect_value(t, len(entry.buckets), 1)
	testing.expect_value(t, entry.buckets[0].minute, base + 120)
	testing.expect_value(t, entry.buckets[0].samples, u32(1))
	testing.expect_value(t, entry.buckets[0].cpu_peak, f64(100))

	// Non-positive times are ignored entirely.
	rollup_append(&rollup, []Group_Sample{{name = "hog", cpu_percent = 100, memory_bytes = 100 << 20}}, 0, 60)
	testing.expect_value(t, rollup.entries["hog"].buckets[0].samples, u32(1))
}

@(test)
test_rollup_prunes_old_buckets_and_empty_groups :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	base := rollup_test_base()

	// Partial prune: the bucket at the cutoff survives, the one before it goes.
	rollup: Rollup
	defer rollup_destroy(&rollup)
	rollup_append(&rollup, []Group_Sample{{name = "hog", cpu_percent = 50, memory_bytes = 100 << 20}}, base, 60)
	rollup_append(&rollup, []Group_Sample{{name = "hog", cpu_percent = 50, memory_bytes = 100 << 20}}, base + 60, 60)
	rollup_append(&rollup, []Group_Sample{{name = "other", cpu_percent = 50, memory_bytes = 100 << 20}}, base + 480 * 60, 60)
	hog := rollup.entries["hog"]
	testing.expect_value(t, len(hog.buckets), 1)
	testing.expect_value(t, hog.buckets[0].minute, base + 60)

	// Full prune: a group whose buckets all age out loses its entry.
	rollup_append(&rollup, []Group_Sample{{name = "other", cpu_percent = 50, memory_bytes = 100 << 20}}, base + 481 * 60, 60)
	testing.expect(t, "hog" not_in rollup.entries, "emptied group is removed")
	testing.expect_value(t, len(rollup.entries), 1)
}

@(test)
test_rollup_filters_trivial_groups :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rollup: Rollup
	defer rollup_destroy(&rollup)
	base := rollup_test_base()

	rollup_append(&rollup, []Group_Sample{
		{name = "quiet", cpu_percent = 0.05, memory_bytes = 1 << 20},
		{name = "memonly", cpu_percent = 0.05, memory_bytes = 100 << 20},
		{name = "cpuonly", cpu_percent = 10, memory_bytes = 1 << 20},
		{name = "edge", cpu_percent = ROLLUP_MIN_CPU_PERCENT, memory_bytes = 1 << 20},
		{name = "edgemem", cpu_percent = 0, memory_bytes = ROLLUP_MIN_MEMORY_BYTES},
	}, base, 60)

	testing.expect(t, "quiet" not_in rollup.entries, "below both floors is skipped")
	testing.expect(t, "memonly" in rollup.entries, "memory alone keeps the group")
	testing.expect(t, "cpuonly" in rollup.entries, "cpu alone keeps the group")
	testing.expect(t, "edge" in rollup.entries, "cpu at the floor keeps the group")
	testing.expect(t, "edgemem" in rollup.entries, "memory at the floor keeps the group")
	testing.expect_value(t, len(rollup.entries), 4)
}

@(test)
test_rollup_save_load_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	base := rollup_test_base()
	rollup: Rollup
	defer rollup_destroy(&rollup)
	rollup_append(&rollup, []Group_Sample{{name = "hog", cpu_percent = 50, memory_bytes = 100 << 20}}, base, 30)
	rollup_append(&rollup, []Group_Sample{{name = "hog", cpu_percent = 100, memory_bytes = 200 << 20}}, base + 60, 30)
	rollup_append(&rollup, []Group_Sample{{name = "bird", cpu_percent = 20, memory_bytes = 64 << 20}}, base + 60, 30)

	// A nested path proves save creates the parent directory.
	path := "rollup_roundtrip_test/history.bin"
	defer os.remove("rollup_roundtrip_test")
	defer os.remove("rollup_roundtrip_test/history.bin")
	testing.expect(t, rollup_save(&rollup, path), "save succeeds")

	loaded: Rollup
	defer rollup_destroy(&loaded)
	testing.expect(t, rollup_load(&loaded, path, base + 120), "load succeeds")
	testing.expect_value(t, len(loaded.entries), 2)
	hog := loaded.entries["hog"]
	testing.expect_value(t, hog.name, "hog")
	testing.expect_value(t, len(hog.buckets), 2)
	testing.expect_value(t, hog.buckets[0].minute, base)
	testing.expect_value(t, hog.buckets[0].samples, u32(1))
	testing.expect_value(t, hog.buckets[0].cpu_sum, f64(50))
	testing.expect_value(t, hog.buckets[0].cpu_peak, f64(50))
	testing.expect(t, abs(hog.buckets[0].cpu_seconds - 15.0) < 0.001, "cpu_seconds round-trips")
	testing.expect_value(t, hog.buckets[0].mem_sum, f64(100 << 20))
	testing.expect_value(t, hog.buckets[0].mem_peak, u64(100 << 20))
	testing.expect_value(t, hog.buckets[1].minute, base + 60)
	testing.expect_value(t, hog.buckets[1].cpu_peak, f64(100))
	testing.expect_value(t, hog.buckets[1].mem_peak, u64(200 << 20))
	testing.expect_value(t, loaded.entries["bird"].buckets[0].cpu_sum, f64(20))
	testing.expect_value(t, loaded.last_saved_minute, base + 60)
}

@(test)
test_rollup_load_prunes_on_load :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	now := rollup_test_base()
	source: Rollup
	defer rollup_destroy(&source)
	entry := new(Rollup_Entry, context.allocator)
	entry.name = strings.clone("hog", context.allocator)
	append(&entry.buckets, Rollup_Bucket{minute = now - 500 * 60, samples = 1, cpu_sum = 10, cpu_peak = 10, mem_sum = f64(10 << 20), mem_peak = 10 << 20})
	append(&entry.buckets, Rollup_Bucket{minute = now - 10 * 60, samples = 2, cpu_sum = 90, cpu_peak = 50, mem_sum = f64(100 << 20), mem_peak = 60 << 20})
	append(&entry.buckets, Rollup_Bucket{minute = now + 60, samples = 1, cpu_sum = 20, cpu_peak = 20, mem_sum = f64(20 << 20), mem_peak = 20 << 20})
	append(&entry.buckets, Rollup_Bucket{minute = now + 120 * 60, samples = 1, cpu_sum = 30, cpu_peak = 30, mem_sum = f64(30 << 20), mem_peak = 30 << 20})
	source.entries = make(map[string]^Rollup_Entry, 1, context.allocator)
	source.entries[entry.name] = entry

	path := "rollup_load_prune_test.bin"
	defer os.remove(path)
	testing.expect(t, rollup_save(&source, path), "save succeeds")

	loaded: Rollup
	defer rollup_destroy(&loaded)
	testing.expect(t, rollup_load(&loaded, path, now), "load succeeds")
	hog := loaded.entries["hog"]
	testing.expect_value(t, len(hog.buckets), 2)
	testing.expect_value(t, hog.buckets[0].minute, now - 10 * 60)
	testing.expect_value(t, hog.buckets[0].samples, u32(2))
	testing.expect_value(t, hog.buckets[1].minute, now + 60)
}

@(test)
test_rollup_load_rejects_missing_corrupt_truncated :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	base := rollup_test_base()
	missing_path := "rollup_missing_test.bin"
	garbage_path := "rollup_garbage_test.bin"
	good_path := "rollup_good_test.bin"
	truncated_path := "rollup_truncated_test.bin"
	short_path := "rollup_short_test.bin"
	bad_version_path := "rollup_bad_version_test.bin"
	defer os.remove(missing_path)
	defer os.remove(garbage_path)
	defer os.remove(good_path)
	defer os.remove(truncated_path)
	defer os.remove(short_path)
	defer os.remove(bad_version_path)
	os.remove(missing_path)

	loaded: Rollup
	defer rollup_destroy(&loaded)
	testing.expect(t, !rollup_load(&loaded, missing_path, base), "missing file is rejected")
	testing.expect_value(t, len(loaded.entries), 0)

	testing.expect(t, os.write_entire_file(garbage_path, transmute([]byte)string("not a rollup file at all, not even close")) == nil)
	testing.expect(t, !rollup_load(&loaded, garbage_path, base), "bad magic is rejected")
	testing.expect_value(t, len(loaded.entries), 0)

	source: Rollup
	defer rollup_destroy(&source)
	rollup_append(&source, []Group_Sample{{name = "hog", cpu_percent = 50, memory_bytes = 100 << 20}}, base, 60)
	testing.expect(t, rollup_save(&source, good_path), "save succeeds")
	data, read_err := os.read_entire_file(good_path, context.temp_allocator)
	testing.expect(t, read_err == nil, "saved file is readable")
	testing.expect(t, os.write_entire_file(truncated_path, data[:len(data) / 2]) == nil)
	testing.expect(t, !rollup_load(&loaded, truncated_path, base), "truncated file is rejected")
	testing.expect_value(t, len(loaded.entries), 0)
	testing.expect(t, os.write_entire_file(short_path, data[:8]) == nil)
	testing.expect(t, !rollup_load(&loaded, short_path, base), "header-only file is rejected")

	bad_version := make([]u8, len(data), context.temp_allocator)
	copy(bad_version, data)
	bad_version[8] = 99
	testing.expect(t, os.write_entire_file(bad_version_path, bad_version) == nil)
	testing.expect(t, !rollup_load(&loaded, bad_version_path, base), "bad version is rejected")
	testing.expect_value(t, len(loaded.entries), 0)

	// A failed load leaves existing contents untouched.
	kept: Rollup
	defer rollup_destroy(&kept)
	rollup_append(&kept, []Group_Sample{{name = "hog", cpu_percent = 50, memory_bytes = 100 << 20}}, base, 60)
	testing.expect(t, !rollup_load(&kept, garbage_path, base), "bad magic is rejected")
	testing.expect_value(t, len(kept.entries), 1)
}

@(test)
test_format_duration_short :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, format_duration_short(0), "0s")
	testing.expect_value(t, format_duration_short(45), "45s")
	testing.expect_value(t, format_duration_short(59), "59s")
	testing.expect_value(t, format_duration_short(60), "1m")
	testing.expect_value(t, format_duration_short(135), "2m 15s")
	testing.expect_value(t, format_duration_short(600), "10m")
	testing.expect_value(t, format_duration_short(659), "10m")
	testing.expect_value(t, format_duration_short(720), "12m")
	testing.expect_value(t, format_duration_short(3599), "59m")
	testing.expect_value(t, format_duration_short(3600), "1h")
	testing.expect_value(t, format_duration_short(3660), "1h 1m")
	testing.expect_value(t, format_duration_short(7200), "2h")
	testing.expect_value(t, format_duration_short(28800), "8h")
	testing.expect_value(t, format_duration_short(29400), "8h 10m")
}

@(test)
test_rollup_build_rows_ranks_and_status :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	now := rollup_test_base()
	t0 := now - 3600
	rollup: Rollup
	defer rollup_destroy(&rollup)
	for i := 0; i < 60; i += 1 {
		rollup_append(&rollup, []Group_Sample{{name = "steady", count = 2, cpu_percent = 80, memory_bytes = 200 << 20}}, t0 + i64(i) * 60, 60)
	}
	rollup_append(&rollup, []Group_Sample{{name = "spiky", count = 1, cpu_percent = 1000, memory_bytes = 50 << 20}}, t0, 60)

	rows: []Ui_Rollup_Row
	header: string
	text: string
	defer {
		rollup_rows_destroy(rows, context.allocator)
		delete(header, context.allocator)
		delete(text, context.allocator)
	}
	rows, header, text = rollup_build_rows(&rollup, []Group_Sample{{name = "steady", count = 2}}, now, config_defaults())

	testing.expect_value(t, header, "8h Overview · 2 groups (1 active, 1 exited) · 1h 1m recorded")
	testing.expect_value(t, len(rows), 2)
	// Steady burned far more CPU time, so it outranks spiky overall even
	// though spiky has the higher average and peak.
	testing.expect_value(t, rows[0].name, "steady")
	testing.expect_value(t, rows[0].rank, 1)
	testing.expect_value(t, rows[0].active, true)
	testing.expect_value(t, rows[0].active_count, 2)
	testing.expect_value(t, rows[0].status_text, "Active · 2 proc · 1h")
	testing.expect_value(t, rows[0].active_minutes, 60)
	testing.expect_value(t, rows[0].last_seen_ago_s, i64(0))
	testing.expect(t, abs(rows[0].cpu_seconds - 2880.0) < 0.001, "steady cpu_seconds")
	testing.expect_value(t, rows[0].cpu_avg, f64(80))
	testing.expect_value(t, rows[0].cpu_peak, f64(80))
	testing.expect_value(t, rows[0].mem_avg, u64(200 << 20))
	testing.expect_value(t, rows[0].mem_peak, u64(200 << 20))
	testing.expect_value(t, rows[0].cpu_time_text, "48m")
	testing.expect_value(t, rows[0].cpu_avg_text, "80%")
	testing.expect_value(t, rows[0].cpu_peak_text, "80%")
	testing.expect_value(t, rows[0].mem_avg_text, "200.0 MB")
	testing.expect_value(t, rows[0].mem_peak_text, "200.0 MB")
	testing.expect_value(t, rows[0].cpu_time_rank, 1)
	testing.expect_value(t, rows[0].cpu_avg_rank, 2)
	testing.expect_value(t, rows[0].cpu_peak_rank, 2)
	testing.expect_value(t, rows[0].mem_avg_rank, 1)
	testing.expect_value(t, rows[0].mem_peak_rank, 1)
	testing.expect_value(t, len(rows[0].spark), ROLLUP_CHART_POINTS)
	testing.expect_value(t, len(rows[0].spark_memory), ROLLUP_CHART_POINTS)

	testing.expect_value(t, rows[1].name, "spiky")
	testing.expect_value(t, rows[1].rank, 2)
	testing.expect_value(t, rows[1].active, false)
	testing.expect_value(t, rows[1].status_text, "Exited · 1h ago · ran 1m")
	testing.expect_value(t, rows[1].active_minutes, 1)
	testing.expect_value(t, rows[1].last_seen_ago_s, i64(3600))
	testing.expect(t, abs(rows[1].cpu_seconds - 600.0) < 0.001, "spiky cpu_seconds")
	testing.expect_value(t, rows[1].cpu_avg, f64(1000))
	testing.expect_value(t, rows[1].cpu_peak, f64(1000))
	testing.expect_value(t, rows[1].cpu_time_text, "10m")
	testing.expect_value(t, rows[1].cpu_avg_text, "1000%")
	testing.expect_value(t, rows[1].mem_avg_text, "50.0 MB")
	testing.expect_value(t, rows[1].cpu_time_rank, 2)
	testing.expect_value(t, rows[1].cpu_avg_rank, 1)
	testing.expect_value(t, rows[1].cpu_peak_rank, 1)
	testing.expect_value(t, rows[1].mem_avg_rank, 2)
	testing.expect_value(t, rows[1].mem_peak_rank, 2)

	testing.expect(t, strings.contains(text, header), "text starts from the header")
	testing.expect(t, strings.contains(text, "steady"), "text names steady")
	testing.expect(t, strings.contains(text, "Active · 2 proc · 1h"), "text carries the status")
	testing.expect(t, strings.contains(text, "48m"), "text carries cpu time")
	testing.expect(t, strings.contains(text, "1000%"), "text carries the peak")
}

@(test)
test_rollup_build_rows_time_aligned_series :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	now := rollup_test_base()
	rollup: Rollup
	defer rollup_destroy(&rollup)
	rollup_append(&rollup, []Group_Sample{{name = "ghost", cpu_percent = 10, memory_bytes = 100 << 20}}, now - 6 * 3600, 60)
	rollup_append(&rollup, []Group_Sample{{name = "ghost", cpu_percent = 200, memory_bytes = 200 << 20}}, now - 5 * 3600, 60)
	rollup_append(&rollup, []Group_Sample{{name = "ghost", cpu_percent = 20, memory_bytes = 300 << 20}}, now - 4 * 3600, 60)

	rows, header, text := rollup_build_rows(&rollup, nil, now, config_defaults(), context.temp_allocator)
	defer rollup_rows_destroy(rows, context.temp_allocator)
	testing.expect_value(t, len(rows), 1)
	testing.expect_value(t, rows[0].name, "ghost")
	testing.expect_value(t, rows[0].active, false)
	testing.expect_value(t, len(rows[0].spark), ROLLUP_CHART_POINTS)
	testing.expect_value(t, len(rows[0].spark_memory), ROLLUP_CHART_POINTS)

	// -6h, -5h, and -4h land in bins 7, 11, and 15 of the 32 over [-8h, now];
	// every other bin stays zero for a group that only ran in that span.
	testing.expect_value(t, rows[0].spark[7], f32(10))
	testing.expect_value(t, rows[0].spark[11], f32(200))
	testing.expect_value(t, rows[0].spark[15], f32(20))
	testing.expect_value(t, rows[0].spark_memory[7], f32(100 << 20))
	testing.expect_value(t, rows[0].spark_memory[11], f32(200 << 20))
	testing.expect_value(t, rows[0].spark_memory[15], f32(300 << 20))
	for bin := 0; bin < ROLLUP_CHART_POINTS; bin += 1 {
		if bin == 7 || bin == 11 || bin == 15 {
			continue
		}
		testing.expect_value(t, rows[0].spark[bin], f32(0))
		testing.expect_value(t, rows[0].spark_memory[bin], f32(0))
	}
	testing.expect(t, strings.contains(text, header), "text carries the header")
}

@(test)
test_rollup_build_rows_empty_and_path :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rollup: Rollup
	defer rollup_destroy(&rollup)
	rows, header, text := rollup_build_rows(&rollup, nil, rollup_test_base(), config_defaults(), context.temp_allocator)
	defer rollup_rows_destroy(rows, context.temp_allocator)
	testing.expect_value(t, len(rows), 0)
	testing.expect_value(t, header, "8h Overview · no history yet")
	testing.expect(t, strings.contains(text, "no history yet"), "empty text says so")

	path := rollup_path(context.temp_allocator)
	testing.expect(t, strings.contains(path, "Library/Application Support/hw_activity_monitor/history_8h.bin"), "rollup path matches config style")
	testing.expect(t, strings.contains(path, "history_8h.bin"), "rollup path names the file")
}

@(test)
test_rollup_disk_writes_roundtrip_and_v1_compat :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	base := rollup_test_base()
	rollup: Rollup
	defer rollup_destroy(&rollup)

	// Disk-write-only group (0% CPU, 1 MB RAM) is recorded because it exceeds ROLLUP_MIN_DISK_WRITE_BPS.
	writer := []Group_Sample{{name = "dumper", count = 1, cpu_percent = 0, memory_bytes = 1 << 20, disk_write_bps = 10 * f64(1 << 20)}}
	rollup_append(&rollup, writer, base, 5.0)
	rollup_append(&rollup, writer, base + 5, 5.0)

	entry := rollup.entries["dumper"]
	testing.expect(t, entry != nil, "disk-write-only group should be recorded")
	testing.expect_value(t, len(entry.buckets), 1)
	testing.expect_value(t, entry.buckets[0].disk_write_bytes, u64(100 * (1 << 20)))
	testing.expect_value(t, entry.buckets[0].disk_write_peak, 10 * f64(1 << 20))

	// Save v2 and load back.
	tmp_path := fmt.tprintf("/tmp/hw_activity_monitor_rollup_v2_%d.bin", base)
	defer _ = os.remove(tmp_path)
	testing.expect(t, rollup_save(&rollup, tmp_path), "rollup_save v2 must succeed")

	loaded: Rollup
	defer rollup_destroy(&loaded)
	testing.expect(t, rollup_load(&loaded, tmp_path, base + 10), "rollup_load v2 must succeed")
	loaded_entry := loaded.entries["dumper"]
	testing.expect(t, loaded_entry != nil, "loaded v2 entry must exist")
	testing.expect_value(t, loaded_entry.buckets[0].disk_write_bytes, u64(100 * (1 << 20)))
	testing.expect_value(t, loaded_entry.buckets[0].disk_write_peak, 10 * f64(1 << 20))

	rows, _, text := rollup_build_rows(&loaded, writer, base + 10, config_defaults(), context.temp_allocator)
	defer rollup_rows_destroy(rows, context.temp_allocator)
	testing.expect_value(t, len(rows), 1)
	testing.expect_value(t, rows[0].disk_write_text, "100.0 MB")
	testing.expect_value(t, rows[0].disk_write_rank, 1)
	testing.expect(t, strings.contains(text, "disk written 100.0 MB"), "rollup text must include disk written")

	// Craft a minimal v1 file (52-byte bucket) and verify backwards-compatible load.
	v1_path := fmt.tprintf("/tmp/hw_activity_monitor_rollup_v1_%d.bin", base)
	defer _ = os.remove(v1_path)
	v1 := make([dynamic]u8, 0, 128, context.temp_allocator)
	magic := [8]u8{'H', 'W', 'A', 'M', '8', 'H', 0, 1}
	for b in magic { append(&v1, b) }
	// version = 1, group_count = 1
	append(&v1, 1, 0, 0, 0, 1, 0, 0, 0)
	// name_len = 3, "app", bucket_count = 1
	append(&v1, 3, 0, 'a', 'p', 'p', 1, 0)
	// 52-byte bucket: minute (base), samples (1), cpu_sum (0), cpu_peak (0), cpu_seconds (0), mem_sum (0), mem_peak (0)
	m_u := transmute(u64)base
	for shift in 0 ..< 8 { append(&v1, u8(m_u >> uint(shift * 8))) }
	append(&v1, 1, 0, 0, 0)
	for _ in 0 ..< 40 { append(&v1, 0) }
	testing.expect(t, os.write_entire_file(v1_path, v1[:]) == nil, "write v1 fixture")

	loaded_v1: Rollup
	defer rollup_destroy(&loaded_v1)
	testing.expect(t, rollup_load(&loaded_v1, v1_path, base + 10), "rollup_load must accept v1 files")
	v1_entry := loaded_v1.entries["app"]
	testing.expect(t, v1_entry != nil, "v1 entry must load")
	testing.expect_value(t, v1_entry.buckets[0].disk_write_bytes, u64(0))
}

@(private="file")
rollup_test_source_with_bucket :: proc(bucket: Rollup_Bucket) -> Rollup {
	r: Rollup
	entry := new(Rollup_Entry, context.allocator)
	entry.name = strings.clone("hog", context.allocator)
	append(&entry.buckets, bucket)
	r.entries = make(map[string]^Rollup_Entry, 1, context.allocator)
	r.entries[entry.name] = entry
	return r
}

@(test)
test_rollup_load_rejects_nonfinite_negative_and_bad_minute :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	base := rollup_test_base()
	nan_value := transmute(f64)u64(0x7ff8000000000000)
	inf_value := transmute(f64)u64(0x7ff0000000000000)
	good := Rollup_Bucket{minute = base, samples = 1, cpu_sum = 10, cpu_peak = 10, cpu_seconds = 1, mem_sum = 10, mem_peak = 10, disk_write_peak = 1}
	bad_buckets := []Rollup_Bucket{good, good, good, good, good, good}
	bad_buckets[0].cpu_sum = nan_value
	bad_buckets[1].cpu_peak = inf_value
	bad_buckets[2].cpu_seconds = -1
	bad_buckets[3].mem_sum = nan_value
	bad_buckets[4].disk_write_peak = -5
	bad_buckets[5].minute = 0
	for bucket, i in bad_buckets {
		path := fmt.tprintf("rollup_bad_record_test_%d.bin", i)
		defer os.remove(path)
		source := rollup_test_source_with_bucket(bucket)
		defer rollup_destroy(&source)
		testing.expect(t, rollup_save(&source, path), "save succeeds")
		loaded: Rollup
		defer rollup_destroy(&loaded)
		testing.expect(t, !rollup_load(&loaded, path, base + 60), "invalid record is rejected")
		testing.expect_value(t, len(loaded.entries), 0)
	}
}

@(test)
test_rollup_load_coalesces_duplicate_minutes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	base := rollup_test_base()
	source: Rollup
	defer rollup_destroy(&source)
	entry := new(Rollup_Entry, context.allocator)
	entry.name = strings.clone("hog", context.allocator)
	append(&entry.buckets, Rollup_Bucket{minute = base, samples = 1, cpu_sum = 10, cpu_peak = 5, cpu_seconds = 1, mem_sum = 100, mem_peak = 100, disk_write_bytes = 10, disk_write_peak = 3})
	append(&entry.buckets, Rollup_Bucket{minute = base, samples = 2, cpu_sum = 30, cpu_peak = 50, cpu_seconds = 2, mem_sum = 200, mem_peak = 60, disk_write_bytes = 20, disk_write_peak = 9})
	source.entries = make(map[string]^Rollup_Entry, 1, context.allocator)
	source.entries[entry.name] = entry
	path := "rollup_duplicate_test.bin"
	defer os.remove(path)
	testing.expect(t, rollup_save(&source, path), "save succeeds")
	loaded: Rollup
	defer rollup_destroy(&loaded)
	testing.expect(t, rollup_load(&loaded, path, base + 60), "load succeeds")
	hog := loaded.entries["hog"]
	testing.expect_value(t, len(hog.buckets), 1)
	merged := hog.buckets[0]
	testing.expect_value(t, merged.samples, u32(3))
	testing.expect_value(t, merged.cpu_sum, f64(40))
	testing.expect_value(t, merged.cpu_peak, f64(50))
	testing.expect_value(t, merged.cpu_seconds, f64(3))
	testing.expect_value(t, merged.mem_sum, f64(300))
	testing.expect_value(t, merged.mem_peak, u64(100))
	testing.expect_value(t, merged.disk_write_bytes, u64(30))
	testing.expect_value(t, merged.disk_write_peak, f64(9))
}

@(test)
test_rollup_append_prunes_future_buckets_after_clock_jump :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rollup: Rollup
	defer rollup_destroy(&rollup)
	base := rollup_test_base()
	rollup_append(&rollup, []Group_Sample{{name = "hog", cpu_percent = 50, memory_bytes = 100 << 20}}, base + 7200, 60)
	testing.expect(t, "hog" in rollup.entries, "future bucket recorded under the jumped clock")
	// The clock jumps back: the future bucket is more than one bucket ahead
	// of now and is pruned even though the tick itself is ignored per-group.
	rollup_append(&rollup, []Group_Sample{{name = "hog", cpu_percent = 50, memory_bytes = 100 << 20}}, base, 60)
	testing.expect(t, "hog" not_in rollup.entries, "future bucket pruned after backward jump")
}

@(test)
test_rollup_save_empty_sets_last_saved_and_clears_dirty :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	base := rollup_test_base()
	path := "rollup_empty_save_test.bin"
	defer os.remove(path)
	rollup: Rollup
	defer rollup_destroy(&rollup)
	rollup.dirty = true
	testing.expect(t, rollup_save(&rollup, path, base), "empty save succeeds")
	testing.expect_value(t, rollup.last_saved_minute, base)
	testing.expect_value(t, rollup.dirty, false)
	rollup_append(&rollup, []Group_Sample{{name = "hog", cpu_percent = 50, memory_bytes = 100 << 20}}, base, 60)
	testing.expect_value(t, rollup.dirty, true)
	testing.expect(t, rollup_save(&rollup, path), "save succeeds")
	testing.expect_value(t, rollup.dirty, false)
	testing.expect_value(t, rollup.last_saved_minute, base)
}

@(test)
test_format_bytes_boundary_rounding_and_nonfinite_guards :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	inf_value := transmute(f64)u64(0x7ff0000000000000)
	nan_value := transmute(f64)u64(0x7ff8000000000000)
	testing.expect_value(t, format_bytes(1048575), "1.0 MB")
	testing.expect_value(t, format_bytes((1 << 30) - 1), "1.00 GB")
	testing.expect_value(t, format_bytes(u64(9.999 * f64(1 << 30))), "10.0 GB")
	testing.expect_value(t, format_bytes_rate(inf_value), "0 KB/s")
	testing.expect_value(t, format_bytes_rate(nan_value), "0 KB/s")
	testing.expect_value(t, format_bytes_rate(-1), "0 KB/s")
	testing.expect_value(t, format_duration_short(inf_value), "0s")
	testing.expect_value(t, format_duration_short(nan_value), "0s")
}
