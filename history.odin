// Rolling per-name history for the panel's trend columns. The daemon appends
// one sample per tick and drops samples that fall out of the configured window,
// so a window change, a missed tick, or a restart cannot corrupt the summary.
//
// Everything here is pure: the clock arrives as the tick passed in.

package activity_monitor

import "core:strings"
import "core:time"

// One tick's measurement for an executable name.
History_Sample :: struct {
	at:             time.Tick,
	dt_seconds:     f64, // measured interval ending at this tick, within the window
	cpu_percent:    f64,
	memory_bytes:   u64,
	disk_write_bps: f64,
}

// Group_Trend summarizes one name's window, oldest sample first. The samples
// slice borrows the history's storage: use it before the next history_append.
Group_Trend :: struct {
	name:            string,
	samples:         []History_Sample,
	cpu_avg:         f64,
	cpu_peak:        f64,
	memory_last:     u64,
	memory_growth:   i64, // last minus first; negative when memory shrank
	memory_peak:     u64,
	disk_write_avg:  f64,
	disk_write_peak: f64,
}

History_Entry :: struct {
	name:    string,
	samples: [dynamic]History_Sample,
}

History :: struct {
	window:  time.Duration,
	entries: map[string]^History_Entry, // keys are cloned and owned
}

history_destroy :: proc(history: ^History) {
	assert(history != nil, "history required")
	for _, entry in history.entries {
		delete(entry.samples)
		delete(entry.name, context.allocator)
		free(entry)
	}
	delete(history.entries)
}

// history_append records this tick's groups and drops samples that fell out of
// the window. Entries for names that stopped appearing are pruned once their
// newest sample ages out, so a group missing for one tick keeps its trend.
history_append :: proc(history: ^History, groups: []Group_Sample, now: time.Tick) {
	assert(history != nil, "history required")
	assert(history.window > 0, "history window must be positive")

	for group in groups {
		entry, found := history.entries[group.name]
		if !found {
			entry = new(History_Entry, context.allocator)
			entry.name = strings.clone(group.name, context.allocator)
			history.entries[entry.name] = entry
		}
		dt_seconds: f64
		if n := len(entry.samples); n > 0 {
			dt_seconds = time.duration_seconds(max(time.Duration(0), time.tick_diff(entry.samples[n-1].at, now)))
		}
		append(&entry.samples, History_Sample{
			at             = now,
			dt_seconds     = dt_seconds,
			cpu_percent    = group.cpu_percent,
			memory_bytes   = group.memory_bytes,
			disk_write_bps = group.disk_write_bps,
		})
		first_valid := 0
		// The sample just appended is always in the window.
		for time.tick_diff(entry.samples[first_valid].at, now) > history.window {
			first_valid += 1
		}
		if first_valid > 0 {
			copy(entry.samples[:], entry.samples[first_valid:])
			resize(&entry.samples, len(entry.samples) - first_valid)
		}
		first := &entry.samples[0]
		overlap := history.window - time.tick_diff(first.at, now)
		first.dt_seconds = min(first.dt_seconds, time.duration_seconds(overlap))
	}

	stale := make([dynamic]string, 0, len(history.entries), context.temp_allocator)
	for name, entry in history.entries {
		if len(entry.samples) == 0 || time.tick_diff(entry.samples[len(entry.samples)-1].at, now) > history.window {
			append(&stale, name)
		}
	}
	for name in stale {
		entry := history.entries[name]
		delete_key(&history.entries, name)
		delete(entry.samples)
		delete(entry.name, context.allocator)
		free(entry)
	}
	delete(stale)
}

// history_trends summarizes the window for each current group, in group order.
// Trends borrow the history's storage; use them before the next append.
history_trends :: proc(history: ^History, groups: []Group_Sample) -> []Group_Trend {
	assert(history != nil, "history required")
	trends := make([dynamic]Group_Trend, 0, len(groups), context.temp_allocator)
	for group in groups {
		entry, found := history.entries[group.name]
		if !found || len(entry.samples) == 0 {
			continue
		}
		trend := Group_Trend{
			name        = entry.name,
			samples     = entry.samples[:],
			memory_last = entry.samples[len(entry.samples)-1].memory_bytes,
		}
		trend.memory_growth = i64(trend.memory_last) - i64(entry.samples[0].memory_bytes)
		total, disk_write_total, elapsed: f64
		for sample in entry.samples {
			elapsed += sample.dt_seconds
			total += sample.cpu_percent * sample.dt_seconds
			trend.cpu_peak = max(trend.cpu_peak, sample.cpu_percent)
			trend.memory_peak = max(trend.memory_peak, sample.memory_bytes)
			disk_write_total += sample.disk_write_bps * sample.dt_seconds
			trend.disk_write_peak = max(trend.disk_write_peak, sample.disk_write_bps)
		}
		if elapsed > 0 {
			trend.cpu_avg = total / elapsed
			trend.disk_write_avg = disk_write_total / elapsed
		} else {
			// A first reading has no measured interval yet.
			last := entry.samples[len(entry.samples)-1]
			trend.cpu_avg = last.cpu_percent
			trend.disk_write_avg = last.disk_write_bps
		}
		append(&trends, trend)
	}
	return trends[:]
}
