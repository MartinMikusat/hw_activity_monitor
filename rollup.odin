// Eight-hour, one-minute-bucketed process-group rollup. Each tick folds the
// current groups into per-minute buckets (sums, peaks, and integrated CPU
// core-seconds), so an overview can summarize the last eight hours after the
// fact: which groups ran, for how long, and how hard. Buckets are kept sorted
// and pruned to the window; the whole rollup persists as one compact binary
// file written atomically (tmp file plus rename).
//
// Everything here is pure apart from save/load and the caller-passed clock:
// rollup_append takes the Unix time and tick length as arguments.

package activity_monitor

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

ROLLUP_WINDOW_SECONDS :: i64(8 * 3600)
ROLLUP_BUCKET_SECONDS :: i64(60)
ROLLUP_MAX_BUCKETS :: 480
ROLLUP_CHART_POINTS :: 32
ROLLUP_GROUP_LIMIT :: 25
ROLLUP_MIN_CPU_PERCENT :: 0.1
ROLLUP_MIN_MEMORY_BYTES :: u64(32 * (1 << 20))
ROLLUP_MIN_DISK_WRITE_BPS :: f64(100 * 1024)

Rollup_Bucket :: struct {
	minute:           i64, // Unix timestamp aligned to 60s boundary (floor)
	samples:          u32,
	cpu_sum:          f64,
	cpu_peak:         f64,
	cpu_seconds:      f64, // integrated CPU core-seconds in this minute
	mem_sum:          f64,
	mem_peak:         u64,
	disk_write_bytes: u64, // integrated physical bytes written in this minute
	disk_write_peak:  f64, // peak physical write rate (bytes/sec) in this minute
}

Rollup_Entry :: struct {
	name:    string,
	buckets: [dynamic]Rollup_Bucket, // ascending by minute
}

Rollup :: struct {
	entries:           map[string]^Rollup_Entry, // keys cloned and owned
	last_saved_minute: i64,
	dirty:             bool,
}

Ui_Rollup_Row :: struct {
	rank:             int,
	name:             string,
	active:           bool,
	active_count:     int,
	status_text:      string,
	cpu_time_text:    string,
	cpu_avg_text:     string,
	cpu_peak_text:    string,
	mem_avg_text:     string,
	mem_peak_text:    string,
	disk_write_text:  string,
	cpu_time_rank:    int,
	cpu_avg_rank:     int,
	cpu_peak_rank:    int,
	mem_avg_rank:     int,
	mem_peak_rank:    int,
	disk_write_rank:  int,
	cpu_avg:          f64,
	cpu_peak:         f64,
	cpu_seconds:      f64,
	mem_avg:          u64,
	mem_peak:         u64,
	disk_write_bytes: u64,
	disk_write_peak:  f64,
	active_minutes:   int,
	last_seen_ago_s:  i64,
	spark:            []f32, // ROLLUP_CHART_POINTS time-aligned across [-8h, now]
	spark_memory:     []f32, // ROLLUP_CHART_POINTS time-aligned across [-8h, now]
}

rollup_destroy :: proc(r: ^Rollup) {
	if r == nil {
		return
	}
	for _, entry in r.entries {
		rollup_free_entry(entry)
	}
	delete(r.entries)
	r.entries = nil
	r.last_saved_minute = 0
	r.dirty = false
}

@(private="file")
rollup_free_entry :: proc(entry: ^Rollup_Entry) {
	if entry == nil {
		return
	}
	delete(entry.buckets)
	if entry.name != "" {
		delete(entry.name, context.allocator)
	}
	free(entry)
}

rollup_path :: proc(allocator := context.allocator) -> string {
	home, home_err := os.user_home_dir(allocator)
	if home_err != nil {
		return ""
	}
	path, join_err := filepath.join({home, "Library/Application Support/hw_activity_monitor/history_8h.bin"}, allocator)
	if join_err != nil {
		return ""
	}
	return path
}

// rollup_prune drops buckets older than cutoff and far-future buckets more than
// an hour ahead of now_minute (so a large forward clock jump cannot strand
// future buckets and stall recording, while small skew or out-of-order replays
// within an hour stay intact), trims pure one-sample low-impact transients
// older than fifteen minutes, and removes entries that have no buckets left.
// The kept buckets form one contiguous range of the sorted slice, so compaction
// is a single copy plus resize per entry.
ROLLUP_FUTURE_PRUNE_SLACK :: i64(3600)

@(private="file")
rollup_prune :: proc(r: ^Rollup, cutoff: i64, now_minute: i64) {
	if r == nil || r.entries == nil {
		return
	}
	latest := now_minute + ROLLUP_FUTURE_PRUNE_SLACK
	stale := make([dynamic]string, 0, len(r.entries), context.temp_allocator)
	defer delete(stale)
	for name, entry in r.entries {
		first_keep := 0
		for first_keep < len(entry.buckets) && entry.buckets[first_keep].minute < cutoff {
			first_keep += 1
		}
		keep_count := 0
		for first_keep + keep_count < len(entry.buckets) && (now_minute <= 0 || entry.buckets[first_keep + keep_count].minute <= latest) {
			keep_count += 1
		}
		if first_keep > 0 || keep_count < len(entry.buckets) - first_keep {
			r.dirty = true
		}
		if first_keep > 0 && keep_count > 0 {
			copy(entry.buckets[:], entry.buckets[first_keep:first_keep + keep_count])
		}
		resize(&entry.buckets, keep_count)
		if keep_count == 1 && now_minute > 0 {
			bucket := entry.buckets[0]
			if now_minute - bucket.minute > 15 * 60 && bucket.samples <= 1 && bucket.cpu_seconds < 0.5 && bucket.mem_peak < 64 * (1 << 20) && bucket.disk_write_bytes < 1 << 20 {
				resize(&entry.buckets, 0)
				r.dirty = true
			}
		}
		if len(entry.buckets) == 0 {
			append(&stale, name)
		}
	}
	for name in stale {
		entry, found := r.entries[name]
		if !found {
			continue
		}
		delete_key(&r.entries, name)
		rollup_free_entry(entry)
	}
}

// rollup_append folds one tick's groups into the bucket for now_unix's minute.
// Groups below both floors are skipped, a backward clock jump is ignored for
// the affected group, and buckets older than the window are pruned.
rollup_append :: proc(r: ^Rollup, groups: []Group_Sample, now_unix: i64, dt_seconds: f64) {
	if r == nil || now_unix <= 0 {
		return
	}
	minute := (now_unix / ROLLUP_BUCKET_SECONDS) * ROLLUP_BUCKET_SECONDS
	dt := clamp(dt_seconds, 0.0, 60.0)
	if r.entries == nil {
		r.entries = make(map[string]^Rollup_Entry, 0, context.allocator)
	}
	for group in groups {
		if group.cpu_percent < ROLLUP_MIN_CPU_PERCENT && group.memory_bytes < ROLLUP_MIN_MEMORY_BYTES && group.disk_write_bps < ROLLUP_MIN_DISK_WRITE_BPS {
			continue
		}
		entry, found := r.entries[group.name]
		if !found {
			entry = new(Rollup_Entry, context.allocator)
			entry.name = strings.clone(group.name, context.allocator)
			r.entries[entry.name] = entry
		}
		if len(entry.buckets) > 0 && minute < entry.buckets[len(entry.buckets) - 1].minute {
			continue
		}
		bucket_index: int
		if len(entry.buckets) > 0 && entry.buckets[len(entry.buckets) - 1].minute == minute {
			bucket_index = len(entry.buckets) - 1
		} else {
			append(&entry.buckets, Rollup_Bucket{minute = minute})
			bucket_index = len(entry.buckets) - 1
		}
		bucket := &entry.buckets[bucket_index]
		bucket.samples += 1
		bucket.cpu_sum += group.cpu_percent
		bucket.cpu_peak = max(bucket.cpu_peak, group.cpu_percent)
		bucket.cpu_seconds += (group.cpu_percent / 100.0) * dt
		bucket.mem_sum += f64(group.memory_bytes)
		bucket.mem_peak = max(bucket.mem_peak, group.memory_bytes)
		if group.disk_write_bps > 0 {
			bucket.disk_write_bytes += u64(group.disk_write_bps * dt)
			bucket.disk_write_peak = max(bucket.disk_write_peak, group.disk_write_bps)
		}
		r.dirty = true
	}
	cutoff := minute - i64(ROLLUP_MAX_BUCKETS - 1) * ROLLUP_BUCKET_SECONDS
	rollup_prune(r, cutoff, minute)
}

@(private="file")
rollup_append_u16le :: proc(buf: ^[dynamic]u8, value: u16) {
	append(buf, u8(value), u8(value >> 8))
}

@(private="file")
rollup_append_u32le :: proc(buf: ^[dynamic]u8, value: u32) {
	append(buf, u8(value), u8(value >> 8), u8(value >> 16), u8(value >> 24))
}

@(private="file")
rollup_append_u64le :: proc(buf: ^[dynamic]u8, value: u64) {
	append(buf, u8(value), u8(value >> 8), u8(value >> 16), u8(value >> 24), u8(value >> 32), u8(value >> 40), u8(value >> 48), u8(value >> 56))
}

@(private="file")
rollup_append_i64le :: proc(buf: ^[dynamic]u8, value: i64) {
	rollup_append_u64le(buf, transmute(u64)value)
}

@(private="file")
rollup_append_f64le :: proc(buf: ^[dynamic]u8, value: f64) {
	rollup_append_u64le(buf, transmute(u64)value)
}

@(private="file")
rollup_read_u16le :: proc(data: []u8, offset: int) -> (u16, bool) {
	if offset < 0 || offset + 2 > len(data) {
		return 0, false
	}
	return u16(data[offset]) | (u16(data[offset + 1]) << 8), true
}

@(private="file")
rollup_read_u32le :: proc(data: []u8, offset: int) -> (u32, bool) {
	if offset < 0 || offset + 4 > len(data) {
		return 0, false
	}
	return u32(data[offset]) | (u32(data[offset + 1]) << 8) | (u32(data[offset + 2]) << 16) | (u32(data[offset + 3]) << 24), true
}

@(private="file")
rollup_read_u64le :: proc(data: []u8, offset: int) -> (u64, bool) {
	if offset < 0 || offset + 8 > len(data) {
		return 0, false
	}
	value := u64(data[offset]) | (u64(data[offset + 1]) << 8) | (u64(data[offset + 2]) << 16) | (u64(data[offset + 3]) << 24) | (u64(data[offset + 4]) << 32) | (u64(data[offset + 5]) << 40) | (u64(data[offset + 6]) << 48) | (u64(data[offset + 7]) << 56)
	return value, true
}

@(private="file")
rollup_read_i64le :: proc(data: []u8, offset: int) -> (i64, bool) {
	bits, ok := rollup_read_u64le(data, offset)
	if !ok {
		return 0, false
	}
	return transmute(i64)bits, true
}

@(private="file")
rollup_read_f64le :: proc(data: []u8, offset: int) -> (f64, bool) {
	bits, ok := rollup_read_u64le(data, offset)
	if !ok {
		return 0, false
	}
	return transmute(f64)bits, true
}

// rollup_save writes the rollup in the compact little-endian format: magic,
// version, group count, then per group a name length, the name, a bucket
// count, and fixed-size bucket records. The file is written to path.tmp and
// renamed over path, so a crash mid-write never leaves a torn file behind.
rollup_save :: proc(r: ^Rollup, path: string, for_minute: i64 = -1) -> bool {
	if r == nil || path == "" {
		return false
	}
	names := make([dynamic]string, 0, len(r.entries), context.temp_allocator)
	defer delete(names)
	max_minute: i64
	has_max := false
	for _, entry in r.entries {
		if len(entry.buckets) == 0 {
			continue
		}
		if len(entry.name) > 65535 || len(entry.buckets) > 65535 {
			return false
		}
		append(&names, entry.name)
		for bucket in entry.buckets {
			if !has_max || bucket.minute > max_minute {
				max_minute = bucket.minute
				has_max = true
			}
		}
	}
	slice.sort_by(names[:], proc(a, b: string) -> bool {
		return a < b
	})
	// Pre-size the buffer to the exact file size so the appends below never
	// grow (and re-copy) it.
	exact_size := 16
	for name in names {
		entry := r.entries[name]
		exact_size += 2 + len(entry.name) + 2 + len(entry.buckets) * 68
	}
	buf := make([dynamic]u8, 0, exact_size, context.temp_allocator)
	defer delete(buf)
	magic := [8]u8{'H', 'W', 'A', 'M', '8', 'H', 0, 1}
	for b in magic {
		append(&buf, b)
	}
	rollup_append_u32le(&buf, 2)
	rollup_append_u32le(&buf, u32(len(names)))
	for name in names {
		entry := r.entries[name]
		rollup_append_u16le(&buf, u16(len(entry.name)))
		for i := 0; i < len(entry.name); i += 1 {
			append(&buf, entry.name[i])
		}
		rollup_append_u16le(&buf, u16(len(entry.buckets)))
		for bucket in entry.buckets {
			rollup_append_i64le(&buf, bucket.minute)
			rollup_append_u32le(&buf, bucket.samples)
			rollup_append_f64le(&buf, bucket.cpu_sum)
			rollup_append_f64le(&buf, bucket.cpu_peak)
			rollup_append_f64le(&buf, bucket.cpu_seconds)
			rollup_append_f64le(&buf, bucket.mem_sum)
			rollup_append_u64le(&buf, bucket.mem_peak)
			rollup_append_u64le(&buf, bucket.disk_write_bytes)
			rollup_append_f64le(&buf, bucket.disk_write_peak)
		}
	}
	dir := filepath.dir(path)
	if dir != "" {
		if err := os.make_directory_all(dir); err != nil && err != .Exist {
			return false
		}
	}
	tmp_path := fmt.aprintf("%s.tmp", path, allocator = context.allocator)
	defer delete(tmp_path, context.allocator)
	if err := os.write_entire_file(tmp_path, buf[:]); err != nil {
		_ = os.remove(tmp_path)
		return false
	}
	if err := os.rename(tmp_path, path); err != nil {
		_ = os.remove(tmp_path)
		return false
	}
	if for_minute > 0 {
		r.last_saved_minute = for_minute
	} else if has_max {
		r.last_saved_minute = max_minute
	}
	r.dirty = false
	return true
}

// rollup_load reads a file written by rollup_save. Every length is checked
// against the remaining bytes and the file is parsed into a scratch rollup
// first, so a missing, corrupt, or truncated file returns false and leaves
// r untouched. Buckets are sorted, then pruned to the window ending at
// now_unix (one bucket of future slack is kept for clock skew).
rollup_load :: proc(r: ^Rollup, path: string, now_unix: i64) -> bool {
	if r == nil || path == "" {
		return false
	}
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {
		return false
	}
	defer delete(data)
	if len(data) < 16 {
		return false
	}
	magic := [8]u8{'H', 'W', 'A', 'M', '8', 'H', 0, 1}
	for i := 0; i < 8; i += 1 {
		if data[i] != magic[i] {
			return false
		}
	}
	version, version_ok := rollup_read_u32le(data, 8)
	if !version_ok || (version != 1 && version != 2) {
		return false
	}
	bucket_bytes := 68 if version == 2 else 52
	group_count_u32, count_ok := rollup_read_u32le(data, 12)
	if !count_ok {
		return false
	}
	group_count := int(group_count_u32)
	parsed: Rollup
	offset := 16
	success := true
	for gi := 0; gi < group_count; gi += 1 {
		name_len_u16, name_len_ok := rollup_read_u16le(data, offset)
		if !name_len_ok {
			success = false
			break
		}
		offset += 2
		name_len := int(name_len_u16)
		if offset + name_len > len(data) {
			success = false
			break
		}
		name := string(data[offset:offset + name_len])
		offset += name_len
		bucket_count_u16, bucket_count_ok := rollup_read_u16le(data, offset)
		if !bucket_count_ok {
			success = false
			break
		}
		offset += 2
		bucket_count := int(bucket_count_u16)
		if offset + bucket_count * bucket_bytes > len(data) {
			success = false
			break
		}
		entry, found := parsed.entries[name]
		if !found {
			entry = new(Rollup_Entry, context.allocator)
			entry.name = strings.clone(name, context.allocator)
			if parsed.entries == nil {
				parsed.entries = make(map[string]^Rollup_Entry, 0, context.allocator)
			}
			parsed.entries[entry.name] = entry
		}
		for bi := 0; bi < bucket_count; bi += 1 {
			minute_v, minute_ok := rollup_read_i64le(data, offset)
			if !minute_ok {
				success = false
				break
			}
			offset += 8
			samples_v, samples_ok := rollup_read_u32le(data, offset)
			if !samples_ok {
				success = false
				break
			}
			offset += 4
			cpu_sum_v, cpu_sum_ok := rollup_read_f64le(data, offset)
			if !cpu_sum_ok {
				success = false
				break
			}
			offset += 8
			cpu_peak_v, cpu_peak_ok := rollup_read_f64le(data, offset)
			if !cpu_peak_ok {
				success = false
				break
			}
			offset += 8
			cpu_seconds_v, cpu_seconds_ok := rollup_read_f64le(data, offset)
			if !cpu_seconds_ok {
				success = false
				break
			}
			offset += 8
			mem_sum_v, mem_sum_ok := rollup_read_f64le(data, offset)
			if !mem_sum_ok {
				success = false
				break
			}
			offset += 8
			mem_peak_v, mem_peak_ok := rollup_read_u64le(data, offset)
			if !mem_peak_ok {
				success = false
				break
			}
			offset += 8
			disk_write_bytes_v: u64
			disk_write_peak_v: f64
			if version == 2 {
				dw_bytes, dw_bytes_ok := rollup_read_u64le(data, offset)
				if !dw_bytes_ok {
					success = false
					break
				}
				offset += 8
				dw_peak, dw_peak_ok := rollup_read_f64le(data, offset)
				if !dw_peak_ok {
					success = false
					break
				}
				offset += 8
				disk_write_bytes_v = dw_bytes
				disk_write_peak_v = dw_peak
			}
			if minute_v <= 0 || math.is_nan(cpu_sum_v) || math.is_inf(cpu_sum_v, 0) || cpu_sum_v < 0 || math.is_nan(cpu_peak_v) || math.is_inf(cpu_peak_v, 0) || cpu_peak_v < 0 || math.is_nan(cpu_seconds_v) || math.is_inf(cpu_seconds_v, 0) || cpu_seconds_v < 0 || math.is_nan(mem_sum_v) || math.is_inf(mem_sum_v, 0) || mem_sum_v < 0 || math.is_nan(disk_write_peak_v) || math.is_inf(disk_write_peak_v, 0) || disk_write_peak_v < 0 {
				success = false
				break
			}
			append(&entry.buckets, Rollup_Bucket{
				minute           = minute_v,
				samples          = samples_v,
				cpu_sum          = cpu_sum_v,
				cpu_peak         = cpu_peak_v,
				cpu_seconds      = cpu_seconds_v,
				mem_sum          = mem_sum_v,
				mem_peak         = mem_peak_v,
				disk_write_bytes = disk_write_bytes_v,
				disk_write_peak  = disk_write_peak_v,
			})
		}
		if !success {
			break
		}
	}
	if !success {
		rollup_destroy(&parsed)
		return false
	}
	for _, entry in parsed.entries {
		slice.sort_by(entry.buckets[:], proc(a, b: Rollup_Bucket) -> bool {
			return a.minute < b.minute
		})
		// Coalesce duplicate minutes (merged or hand-edited files) so they
		// cannot double-count.
		if len(entry.buckets) > 1 {
			write := 1
			for i := 1; i < len(entry.buckets); i += 1 {
				if entry.buckets[i].minute == entry.buckets[write - 1].minute {
					merged := &entry.buckets[write - 1]
					merged.samples += entry.buckets[i].samples
					merged.cpu_sum += entry.buckets[i].cpu_sum
					merged.cpu_peak = max(merged.cpu_peak, entry.buckets[i].cpu_peak)
					merged.cpu_seconds += entry.buckets[i].cpu_seconds
					merged.mem_sum += entry.buckets[i].mem_sum
					merged.mem_peak = max(merged.mem_peak, entry.buckets[i].mem_peak)
					merged.disk_write_bytes += entry.buckets[i].disk_write_bytes
					merged.disk_write_peak = max(merged.disk_write_peak, entry.buckets[i].disk_write_peak)
				} else {
					entry.buckets[write] = entry.buckets[i]
					write += 1
				}
			}
			resize(&entry.buckets, write)
		}
	}
	if now_unix > 0 {
		now_minute := (now_unix / ROLLUP_BUCKET_SECONDS) * ROLLUP_BUCKET_SECONDS
		cutoff := now_minute - i64(ROLLUP_MAX_BUCKETS - 1) * ROLLUP_BUCKET_SECONDS
		rollup_prune(&parsed, cutoff, now_minute)
	}
	rollup_destroy(r)
	r.entries = parsed.entries
	parsed.entries = nil
	r.dirty = false
	max_minute: i64
	has_max := false
	for _, entry in r.entries {
		for bucket in entry.buckets {
			if !has_max || bucket.minute > max_minute {
				max_minute = bucket.minute
				has_max = true
			}
		}
	}
	if has_max {
		r.last_saved_minute = max_minute
	}
	return true
}

// format_duration_short renders a span concisely for the rollup rows:
// seconds below a minute, minutes below an hour (dropping the seconds at
// ten minutes and up), and hours with minutes above that.
format_duration_short :: proc(seconds: f64, allocator := context.temp_allocator) -> string {
	if math.is_nan(seconds) || math.is_inf(seconds, 0) || seconds <= 0 {
		return fmt.aprintf("%.0fs", 0.0, allocator = allocator)
	}
	if seconds < 60 {
		return fmt.aprintf("%.0fs", seconds, allocator = allocator)
	}
	total := int(seconds)
	if seconds < 3600 {
		mins := total / 60
		secs := total % 60
		if mins >= 10 || secs == 0 {
			return fmt.aprintf("%dm", mins, allocator = allocator)
		}
		return fmt.aprintf("%dm %ds", mins, secs, allocator = allocator)
	}
	hours := total / 3600
	mins := (total % 3600) / 60
	if mins == 0 {
		return fmt.aprintf("%dh", hours, allocator = allocator)
	}
	return fmt.aprintf("%dh %dm", hours, mins, allocator = allocator)
}

@(private="file")
Rollup_Stat_Work :: struct {
	entry:            ^Rollup_Entry,
	urgency:          f64,
	cpu_avg:          f64,
	cpu_peak:         f64,
	cpu_seconds:      f64,
	mem_avg:          u64,
	mem_peak:         u64,
	disk_write_bytes: u64,
	disk_write_peak:  f64,
	active_minutes:   int,
	last_minute:      i64,
	active:           bool,
	active_count:     int,
	last_seen_ago_s:  i64,
}

@(private="file")
Rollup_Rank_Entry :: struct {
	index: int,
	value: f64,
}

// rollup_column_ranks assigns 1-based ranks (highest value = 1) to the
// positive values, breaking ties by index; zero values stay unranked (0).
@(private="file")
rollup_column_ranks :: proc(values: []f64) -> []int {
	ranks := make([]int, len(values), context.temp_allocator)
	if len(values) == 0 {
		return ranks
	}
	ranked := make([dynamic]Rollup_Rank_Entry, 0, len(values), context.temp_allocator)
	defer delete(ranked)
	for value, index in values {
		if value > 0 {
			append(&ranked, Rollup_Rank_Entry{index = index, value = value})
		}
	}
	slice.sort_by(ranked[:], proc(a, b: Rollup_Rank_Entry) -> bool {
		if a.value != b.value {
			return a.value > b.value
		}
		return a.index < b.index
	})
	for entry, rank_index in ranked {
		ranks[entry.index] = rank_index + 1
	}
	return ranks
}

// rollup_build_rows summarizes the rollup for display: per-group 8h stats
// ranked by urgency (the larger of the time-averaged CPU share and the peak
// footprint share of their budgets), with status, formatted columns,
// per-column ranks, and a 32-point time-aligned series per group. The header
// counts every recorded group; rows are capped at ROLLUP_GROUP_LIMIT. Every
// string and series is allocated with allocator; rows are freed with
// rollup_rows_destroy and header/text with delete(.., allocator).
rollup_build_rows :: proc(r: ^Rollup, live_groups: []Group_Sample, now_unix: i64, config: Config, allocator := context.allocator) -> (rows: []Ui_Rollup_Row, header: string, text: string) {
	now_minute: i64
	if now_unix > 0 {
		now_minute = (now_unix / ROLLUP_BUCKET_SECONDS) * ROLLUP_BUCKET_SECONDS
	}
	live_by_name := make(map[string]int, len(live_groups), context.temp_allocator)
	defer delete(live_by_name)
	for group in live_groups {
		live_by_name[group.name] = group.count
	}
	stats := make([dynamic]Rollup_Stat_Work, 0, 16, context.temp_allocator)
	defer delete(stats)
	oldest_minute: i64
	has_oldest := false
	if r != nil {
		for _, entry in r.entries {
			if len(entry.buckets) == 0 {
				continue
			}
			total_samples: u32
			cpu_sum_total: f64
			cpu_peak: f64
			cpu_seconds_total: f64
			mem_sum_total: f64
			mem_peak: u64
			disk_write_total: u64
			disk_write_peak: f64
			last_minute: i64
			first_bucket := true
			for bucket in entry.buckets {
				total_samples += bucket.samples
				cpu_sum_total += bucket.cpu_sum
				cpu_peak = max(cpu_peak, bucket.cpu_peak)
				cpu_seconds_total += bucket.cpu_seconds
				mem_sum_total += bucket.mem_sum
				mem_peak = max(mem_peak, bucket.mem_peak)
				disk_write_total += bucket.disk_write_bytes
				disk_write_peak = max(disk_write_peak, bucket.disk_write_peak)
				if first_bucket || bucket.minute > last_minute {
					last_minute = bucket.minute
					first_bucket = false
				}
				if !has_oldest || bucket.minute < oldest_minute {
					oldest_minute = bucket.minute
					has_oldest = true
				}
			}
			cpu_avg: f64
			mem_avg: u64
			if total_samples > 0 {
				cpu_avg = cpu_sum_total / f64(total_samples)
				mem_avg = u64(mem_sum_total / f64(total_samples))
			}
			active_count, is_live := live_by_name[entry.name]
			last_seen_ago_s: i64
			if !is_live {
				last_seen_ago_s = max(i64(0), now_minute - last_minute)
			}
			append(&stats, Rollup_Stat_Work{
				entry            = entry,
				cpu_avg          = cpu_avg,
				cpu_peak         = cpu_peak,
				cpu_seconds      = cpu_seconds_total,
				mem_avg          = mem_avg,
				mem_peak         = mem_peak,
				disk_write_bytes = disk_write_total,
				disk_write_peak  = disk_write_peak,
				active_minutes   = len(entry.buckets),
				last_minute      = last_minute,
				active           = is_live,
				active_count     = active_count,
				last_seen_ago_s  = last_seen_ago_s,
			})
		}
	}
	span_seconds: i64 = ROLLUP_WINDOW_SECONDS
	if has_oldest {
		span_seconds = clamp(now_minute - oldest_minute + ROLLUP_BUCKET_SECONDS, i64(60), ROLLUP_WINDOW_SECONDS)
	}
	for &stat in stats {
		effective_cpu := (stat.cpu_seconds / f64(span_seconds)) * 100.0
		cpu_share: f64
		if config.cpu_percent > 0 {
			cpu_share = effective_cpu / config.cpu_percent
		}
		mem_share: f64
		if config.memory_mb > 0 {
			mem_share = f64(stat.mem_peak) / (config.memory_mb * f64(1 << 20))
		}
		disk_write_share: f64
		if config.disk_write_mb_per_s > 0 {
			effective_write_bps := f64(stat.disk_write_bytes) / f64(span_seconds)
			disk_write_share = effective_write_bps / (config.disk_write_mb_per_s * f64(1 << 20))
		}
		stat.urgency = max(cpu_share, max(mem_share, disk_write_share))
	}
	slice.sort_by(stats[:], proc(a, b: Rollup_Stat_Work) -> bool {
		if a.urgency != b.urgency {
			return a.urgency > b.urgency
		}
		if a.cpu_seconds != b.cpu_seconds {
			return a.cpu_seconds > b.cpu_seconds
		}
		return a.entry.name < b.entry.name
	})
	active_total := 0
	for stat in stats {
		if stat.active {
			active_total += 1
		}
	}
	limit := min(len(stats), ROLLUP_GROUP_LIMIT)
	window_start := now_minute - i64(ROLLUP_MAX_BUCKETS - 1) * ROLLUP_BUCKET_SECONDS
	rows_dyn := make([dynamic]Ui_Rollup_Row, 0, limit, allocator)
	for idx := 0; idx < limit; idx += 1 {
		stat := stats[idx]
		entry := stat.entry
		status_text: string
		if stat.active {
			if stat.active_count > 1 {
				status_text = fmt.aprintf("Active · %d proc · %s", stat.active_count, format_duration_short(f64(stat.active_minutes * 60), context.temp_allocator), allocator = allocator)
			} else {
				status_text = fmt.aprintf("Active · %s", format_duration_short(f64(stat.active_minutes * 60), context.temp_allocator), allocator = allocator)
			}
		} else {
			status_text = fmt.aprintf("Exited · %s ago · ran %s", format_duration_short(f64(stat.last_seen_ago_s), context.temp_allocator), format_duration_short(f64(stat.active_minutes * 60), context.temp_allocator), allocator = allocator)
		}
		spark := make([]f32, ROLLUP_CHART_POINTS, allocator)
		spark_memory := make([]f32, ROLLUP_CHART_POINTS, allocator)
		for bucket in entry.buckets {
			offset_min := (bucket.minute - window_start) / ROLLUP_BUCKET_SECONDS
			if offset_min < 0 || offset_min >= i64(ROLLUP_MAX_BUCKETS) {
				continue
			}
			bin := int(offset_min * i64(ROLLUP_CHART_POINTS) / i64(ROLLUP_MAX_BUCKETS))
			if bin < 0 || bin >= ROLLUP_CHART_POINTS {
				continue
			}
			spark[bin] = max(spark[bin], f32(bucket.cpu_peak))
			spark_memory[bin] = max(spark_memory[bin], f32(bucket.mem_peak))
		}
		append(&rows_dyn, Ui_Rollup_Row{
			rank             = idx + 1,
			name             = strings.clone(entry.name, allocator),
			active           = stat.active,
			active_count     = stat.active_count,
			status_text      = status_text,
			cpu_time_text    = format_duration_short(stat.cpu_seconds, allocator),
			cpu_avg_text     = percent_text(stat.cpu_avg, allocator),
			cpu_peak_text    = percent_text(stat.cpu_peak, allocator),
			mem_avg_text     = format_bytes(stat.mem_avg, allocator),
			mem_peak_text    = format_bytes(stat.mem_peak, allocator),
			disk_write_text  = format_bytes(stat.disk_write_bytes, allocator),
			cpu_avg          = stat.cpu_avg,
			cpu_peak         = stat.cpu_peak,
			cpu_seconds      = stat.cpu_seconds,
			mem_avg          = stat.mem_avg,
			mem_peak         = stat.mem_peak,
			disk_write_bytes = stat.disk_write_bytes,
			disk_write_peak  = stat.disk_write_peak,
			active_minutes   = stat.active_minutes,
			last_seen_ago_s  = stat.last_seen_ago_s,
			spark            = spark,
			spark_memory     = spark_memory,
		})
	}
	rows = rows_dyn[:]
	if len(rows) > 0 {
		values := make([]f64, len(rows), context.temp_allocator)
		defer delete(values, context.temp_allocator)
		for row, i in rows {
			values[i] = row.cpu_seconds
		}
		cpu_time_ranks := rollup_column_ranks(values)
		for i := 0; i < len(rows); i += 1 {
			rows[i].cpu_time_rank = cpu_time_ranks[i]
		}
		delete(cpu_time_ranks, context.temp_allocator)
		for row, i in rows {
			values[i] = row.cpu_avg
		}
		cpu_avg_ranks := rollup_column_ranks(values)
		for i := 0; i < len(rows); i += 1 {
			rows[i].cpu_avg_rank = cpu_avg_ranks[i]
		}
		delete(cpu_avg_ranks, context.temp_allocator)
		for row, i in rows {
			values[i] = row.cpu_peak
		}
		cpu_peak_ranks := rollup_column_ranks(values)
		for i := 0; i < len(rows); i += 1 {
			rows[i].cpu_peak_rank = cpu_peak_ranks[i]
		}
		delete(cpu_peak_ranks, context.temp_allocator)
		for row, i in rows {
			values[i] = f64(row.mem_avg)
		}
		mem_avg_ranks := rollup_column_ranks(values)
		for i := 0; i < len(rows); i += 1 {
			rows[i].mem_avg_rank = mem_avg_ranks[i]
		}
		delete(mem_avg_ranks, context.temp_allocator)
		for row, i in rows {
			values[i] = f64(row.mem_peak)
		}
		mem_peak_ranks := rollup_column_ranks(values)
		for i := 0; i < len(rows); i += 1 {
			rows[i].mem_peak_rank = mem_peak_ranks[i]
		}
		delete(mem_peak_ranks, context.temp_allocator)
		for row, i in rows {
			values[i] = f64(row.disk_write_bytes)
		}
		disk_write_ranks := rollup_column_ranks(values)
		for i := 0; i < len(rows); i += 1 {
			rows[i].disk_write_rank = disk_write_ranks[i]
		}
		delete(disk_write_ranks, context.temp_allocator)
	}
	if len(stats) == 0 {
		header = strings.clone("8h Overview · no history yet", allocator)
	} else {
		header = fmt.aprintf("8h Overview · %d groups (%d active, %d exited) · %s recorded", len(stats), active_total, len(stats) - active_total, format_duration_short(f64(span_seconds), context.temp_allocator), allocator = allocator)
	}
	builder := strings.builder_make(allocator)
	strings.write_string(&builder, header)
	strings.write_string(&builder, "\n")
	for row in rows {
		fmt.sbprintf(&builder, "%d. %s - %s; CPU time %s; CPU avg %s; CPU peak %s; memory avg %s; memory peak %s; disk written %s\n", row.rank, row.name, row.status_text, row.cpu_time_text, row.cpu_avg_text, row.cpu_peak_text, row.mem_avg_text, row.mem_peak_text, row.disk_write_text)
	}
	text = strings.to_string(builder)
	return
}

rollup_rows_destroy :: proc(rows: []Ui_Rollup_Row, allocator: runtime.Allocator) {
	for row in rows {
		if row.name != "" {
			delete(row.name, allocator)
		}
		if row.status_text != "" {
			delete(row.status_text, allocator)
		}
		if row.cpu_time_text != "" {
			delete(row.cpu_time_text, allocator)
		}
		if row.cpu_avg_text != "" {
			delete(row.cpu_avg_text, allocator)
		}
		if row.cpu_peak_text != "" {
			delete(row.cpu_peak_text, allocator)
		}
		if row.mem_avg_text != "" {
			delete(row.mem_avg_text, allocator)
		}
		if row.mem_peak_text != "" {
			delete(row.mem_peak_text, allocator)
		}
		if row.disk_write_text != "" {
			delete(row.disk_write_text, allocator)
		}
		if row.spark != nil {
			delete(row.spark, allocator)
		}
		if row.spark_memory != nil {
			delete(row.spark_memory, allocator)
		}
	}
	if len(rows) > 0 {
		delete(rows, allocator)
	}
}
