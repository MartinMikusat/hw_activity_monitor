// Rolling history tests with a synthetic clock: no sampling, no I/O.

package activity_monitor

import "core:testing"
import "core:time"

@(test)
test_history_summarizes_the_window :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	history: History
	defer history_destroy(&history)
	history.window = 60 * time.Second

	history_append(&history, []Group_Sample{{name = "hog", cpu_percent = 10, memory_bytes = 1 << 30}}, tick_at(0))
	history_append(&history, []Group_Sample{{name = "hog", cpu_percent = 30, memory_bytes = 2 << 30}}, tick_at(30))
	history_append(&history, []Group_Sample{{name = "hog", cpu_percent = 20, memory_bytes = 3 << 30}}, tick_at(60))

	trends := history_trends(&history, []Group_Sample{{name = "hog"}})
	testing.expect_value(t, len(trends), 1)
	testing.expect_value(t, len(trends[0].samples), 3)
	testing.expect(t, abs(trends[0].cpu_avg - 25) < 0.001, "each rate covers the preceding interval")
	testing.expect_value(t, trends[0].cpu_peak, f64(30))
	testing.expect_value(t, trends[0].memory_last, u64(3 << 30))
	testing.expect_value(t, trends[0].memory_growth, i64(2 << 30))
	testing.expect_value(t, trends[0].memory_peak, u64(3 << 30))
}

@(test)
test_history_weights_intervals_and_compacts_expired_samples :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	history := History{window = 600 * time.Second}
	defer history_destroy(&history)
	groups := []Group_Sample{{name = "worker", cpu_percent = 10, disk_write_bps = 100}}
	history_append(&history, groups, tick_at(0))
	initial := history_trends(&history, groups)[0]
	testing.expect_value(t, initial.cpu_avg, f64(10))
	testing.expect_value(t, initial.disk_write_avg, f64(100))
	for i in 1 ..= 10 {
		history_append(&history, groups, tick_at(f64(i)))
	}
	groups[0].cpu_percent = 40
	groups[0].disk_write_bps = 400
	history_append(&history, groups, tick_at(30))
	weighted := history_trends(&history, groups)[0]
	testing.expect_value(t, weighted.cpu_avg, f64(30))
	testing.expect_value(t, weighted.disk_write_avg, f64(300))

	// Only the last five seconds of the long interval remain.
	history.window = 10 * time.Second
	groups[0].cpu_percent = 20
	groups[0].disk_write_bps = 200
	history_append(&history, groups, tick_at(35))
	clipped := history_trends(&history, groups)[0]
	testing.expect_value(t, len(clipped.samples), 2)
	testing.expect_value(t, clipped.samples[0].dt_seconds, f64(5))
	testing.expect_value(t, clipped.cpu_avg, f64(30))
	testing.expect_value(t, clipped.disk_write_avg, f64(300))
}

@(test)
test_history_drops_samples_outside_the_window :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	history: History
	defer history_destroy(&history)
	history.window = 60 * time.Second

	history_append(&history, []Group_Sample{{name = "hog", cpu_percent = 10, memory_bytes = 1 << 30}}, tick_at(0))
	history_append(&history, []Group_Sample{{name = "hog", cpu_percent = 90, memory_bytes = 4 << 30}}, tick_at(120))

	trends := history_trends(&history, []Group_Sample{{name = "hog"}})
	testing.expect_value(t, len(trends[0].samples), 1)
	testing.expect(t, abs(trends[0].cpu_avg - 90) < 0.001, "the stale sample is gone")
	testing.expect_value(t, trends[0].memory_growth, i64(0))
}

@(test)
test_history_shrinking_window_prunes_older_samples :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	history: History
	defer history_destroy(&history)
	history.window = 600 * time.Second

	history_append(&history, []Group_Sample{{name = "hog", cpu_percent = 10, memory_bytes = 1 << 30}}, tick_at(0))
	history.window = 60 * time.Second
	history_append(&history, []Group_Sample{{name = "hog", cpu_percent = 20, memory_bytes = 2 << 30}}, tick_at(120))

	trends := history_trends(&history, []Group_Sample{{name = "hog"}})
	testing.expect_value(t, len(trends[0].samples), 1)
	testing.expect(t, abs(trends[0].cpu_avg - 20) < 0.001)
}

@(test)
test_history_prunes_names_that_stopped_appearing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	history: History
	defer history_destroy(&history)
	history.window = 60 * time.Second

	history_append(&history, []Group_Sample{{name = "hog", cpu_percent = 10}}, tick_at(0))
	testing.expect_value(t, len(history.entries), 1)

	// The name is missing for one tick: the trend survives inside the window.
	history_append(&history, []Group_Sample{{name = "other", cpu_percent = 5}}, tick_at(30))
	testing.expect_value(t, len(history.entries), 2)

	// Past the window, the vanished name is pruned and its key freed.
	history_append(&history, []Group_Sample{{name = "other", cpu_percent = 5}}, tick_at(90))
	testing.expect_value(t, len(history.entries), 1)
	testing.expect(t, "hog" not_in history.entries)
}

@(test)
test_history_growth_can_be_negative :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	history: History
	defer history_destroy(&history)
	history.window = 60 * time.Second

	history_append(&history, []Group_Sample{{name = "hog", memory_bytes = 4 << 30}}, tick_at(0))
	history_append(&history, []Group_Sample{{name = "hog", memory_bytes = 1 << 30}}, tick_at(30))

	trends := history_trends(&history, []Group_Sample{{name = "hog"}})
	testing.expect_value(t, trends[0].memory_growth, -i64(3 << 30))
}

@(test)
test_history_trends_skip_unknown_names :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	history: History
	defer history_destroy(&history)
	history.window = 60 * time.Second

	history_append(&history, []Group_Sample{{name = "hog", cpu_percent = 10}}, tick_at(0))
	trends := history_trends(&history, []Group_Sample{{name = "hog"}, {name = "unseen"}})
	testing.expect_value(t, len(trends), 1)
	testing.expect_value(t, trends[0].name, "hog")
}
