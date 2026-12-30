// Popover model tests: row building is pure apart from its allocator.

package activity_monitor

import "core:strings"
import "core:testing"
import "core:time"
import AK "vendor:darwin/AppKit"

test_stats :: proc() -> Stat_Selection {
	return {cpu = true, memory = true, window_cpu = true, window_memory = true}
}

test_options :: proc(
	total_percent: f64,
	process_count: int,
	display: ^Ui_Display_State,
) -> Ui_Build_Options {
	return {
		total_percent = total_percent,
		process_count = process_count,
		config = config_defaults(),
		display = display,
		now = time.tick_now(),
	}
}

// test_display returns a fresh display state: a build starts with no sticky
// rows unless the test carries one across builds.
test_display :: proc() -> ^Ui_Display_State {
	state := new(Ui_Display_State)
	ui_display_init(state)
	return state
}

@(test)
test_ui_rows_group_then_processes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	samples := []Process_Sample{
		{pid = 11, name = "hw_clay", cpu_fraction = 0.9, memory_bytes = 512 << 20},
		{pid = 10, name = "hw_clay", cpu_fraction = 0.8, memory_bytes = 512 << 20},
		{pid = 12, name = "hw_clay", cpu_fraction = 0.7, memory_bytes = 512 << 20},
		{pid = 13, name = "hw_clay", cpu_fraction = 0.004, memory_bytes = 1 << 20},
		{pid = 20, name = "Brave Browser", cpu_fraction = 0.3, memory_bytes = 256 << 20},
		{pid = 30, name = "mds", cpu_fraction = 0.001, memory_bytes = 1 << 20},
	}
	groups := group_samples(samples)
	rows := ui_build_rows(groups, samples, nil, test_options(27, 498, test_display()), context.temp_allocator)

	testing.expect_value(t, rows[0].kind, Ui_Row_Kind.Header)
	testing.expect_value(t, rows[0].name, "27% of all cores · 498 processes")
	testing.expect_value(t, rows[1].kind, Ui_Row_Kind.Group)
	testing.expect_value(t, rows[1].name, "hw_clay ×4")
	testing.expect_value(t, rows[1].key, "hw_clay")
	testing.expect_value(t, rows[1].rank, 1)
	testing.expect_value(t, rows[1].cpu, "240%")
	testing.expect_value(t, rows[1].memory, "1.50 GB")
	testing.expect_value(t, rows[2].kind, Ui_Row_Kind.Process)
	testing.expect_value(t, rows[2].name, "hw_clay · 11")
	testing.expect_value(t, rows[2].pid, i32(11))
	testing.expect_value(t, rows[2].rank, 1)
	testing.expect_value(t, rows[2].cpu, "90%")
	testing.expect_value(t, rows[2].memory, "512.0 MB")
	testing.expect_value(t, rows[3].cpu, "80%")
	testing.expect_value(t, rows[3].memory, "512.0 MB")
	testing.expect_value(t, rows[4].cpu, "70%")
	testing.expect_value(t, rows[4].memory, "512.0 MB")
	testing.expect_value(t, rows[5].name, "Brave Browser ×1") // no note: the 0.4% member is not "hidden"
	testing.expect_value(t, rows[6].cpu, "30%")
	testing.expect_value(t, rows[6].memory, "256.0 MB")
}

@(test)
test_ui_rows_carry_windowed_stats_and_sparkline :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	history: History
	defer history_destroy(&history)
	history.window = 600 * time.Second
	history_append(&history, []Group_Sample{{name = "leak", cpu_percent = 10, memory_bytes = 1 << 30}}, tick_at(0))
	history_append(&history, []Group_Sample{{name = "leak", cpu_percent = 30, memory_bytes = 3 << 30}}, tick_at(30))

	samples := []Process_Sample{{pid = 7, name = "leak", cpu_fraction = 0.3, memory_bytes = 3 << 30}}
	groups := group_samples(samples)
	trends := history_trends(&history, groups)
	rows := ui_build_rows(groups, samples, trends, test_options(5, 1, test_display()), context.temp_allocator)

	testing.expect_value(t, rows[1].kind, Ui_Row_Kind.Group)
	testing.expect_value(t, rows[1].window_cpu, "30%")
	testing.expect_value(t, rows[1].window_memory, "+2.00 GB")
	testing.expect_value(t, len(rows[1].spark), 2)
	testing.expect_value(t, rows[1].spark[0], f32(10))
	testing.expect_value(t, rows[1].spark[1], f32(30))
	// Process rows carry no window data.
	testing.expect_value(t, rows[2].window_cpu, "")
	testing.expect_value(t, len(rows[2].spark), 0)

	display: Ui_Display_State
	defer ui_display_destroy(&display)
	options := test_options(5, 1, &display)
	options.config.show_window_cpu = false
	hidden := ui_build_rows(groups, samples, trends, options, context.temp_allocator)
	testing.expect_value(t, hidden[1].window_cpu, "")
	testing.expect_value(t, len(hidden[1].spark), 2)
	testing.expect_value(t, len(hidden[1].spark_memory), 2)
	testing.expect_value(t, hidden[1].cpu_peak, f64(30))
	testing.expect_value(t, hidden[1].memory_peak, u64(3 << 30))

	// The GPU column carries the group's summed GPU load and the process's own.
	gpu_samples := []Process_Sample{
		{pid = 7, name = "leak", cpu_fraction = 0.3, gpu_fraction = 0.25, memory_bytes = 3 << 30},
		{pid = 8, name = "leak", cpu_fraction = 0.1, gpu_fraction = 0.5, memory_bytes = 3 << 30},
	}
	gpu_groups := group_samples(gpu_samples)
	gpu_rows := ui_build_rows(gpu_groups, gpu_samples, nil, test_options(5, 1, test_display()), context.temp_allocator)
	testing.expect_value(t, gpu_rows[1].gpu, "75%")
	testing.expect_value(t, gpu_rows[2].gpu, "25%")
	testing.expect_value(t, gpu_rows[3].gpu, "50%")
}

@(test)
test_ui_rows_honor_the_stat_selection :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	samples := []Process_Sample{{pid = 1, name = "busy", cpu_fraction = 0.5, memory_bytes = 1 << 30}}
	groups := group_samples(samples)

	options := test_options(10, 1, test_display())
	options.config.show_cpu = false
	options.config.show_gpu = false
	options.config.show_memory = false
	options.config.show_window_memory = false
	rows := ui_build_rows(groups, samples, nil, options, context.temp_allocator)
	testing.expect_value(t, rows[1].cpu, "")
	testing.expect_value(t, rows[1].gpu, "")
	testing.expect_value(t, rows[1].memory, "")
	testing.expect_value(t, rows[2].cpu, "")
	testing.expect_value(t, rows[2].gpu, "")
	testing.expect_value(t, rows[2].memory, "")
}

@(test)
test_ui_rows_elide_long_names :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	long := "com.apple.Virtualization.VirtualMachine"
	samples := []Process_Sample{{pid = 5765, name = long, cpu_fraction = 0.2, memory_bytes = 4 << 30}}
	groups := group_samples(samples)
	rows := ui_build_rows(groups, samples, nil, test_options(5, 1, test_display()), context.temp_allocator)
	// The name column is wide enough for this one now.
	testing.expect_value(t, rows[1].name, "com.apple.Virtualization.VirtualMachine ×1")
	testing.expect_value(t, rows[2].name, "com.apple.Virtualization.VirtualMachine · 5765")

	// A name past the budget is elided with an ellipsis.
	longer := "com.apple.Virtualization.VirtualMachine.Helper.Renderer.Extension"
	long_samples := []Process_Sample{{pid = 7, name = longer, cpu_fraction = 0.2}}
	long_groups := group_samples(long_samples)
	long_rows := ui_build_rows(long_groups, long_samples, nil, test_options(5, 1, test_display()), context.temp_allocator)
	testing.expect_value(t, long_rows[1].name, "com.apple.Virtualization.VirtualMachine.Helper.Re… ×1")
	testing.expect_value(t, long_rows[2].name, "com.apple.Virtualization.VirtualMachine.He… · 7")
}

@(test)
test_ui_rows_include_memory_heavy_idle_group :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	samples := []Process_Sample{
		{pid = 1, name = "busy", cpu_fraction = 0.5},
		{pid = 2, name = "leak", cpu_fraction = 0.001, memory_bytes = 8 << 30},
	}
	groups := group_samples(samples)
	rows := ui_build_rows(groups, samples, nil, test_options(10, 2, test_display()), context.temp_allocator)

	// Combined urgency ranks the 8 GB group above the busy one.
	testing.expect_value(t, len(rows), 5)
	testing.expect_value(t, rows[1].kind, Ui_Row_Kind.Group)
	testing.expect_value(t, rows[1].name, "leak ×1")
	testing.expect_value(t, rows[1].rank, 1)
	testing.expect_value(t, rows[1].cpu, "0.1%")
	testing.expect_value(t, rows[1].memory, "8.00 GB")
	testing.expect_value(t, rows[2].kind, Ui_Row_Kind.Process)
	testing.expect_value(t, rows[2].name, "leak · 2")
	testing.expect_value(t, rows[2].rank, 1)
	testing.expect_value(t, rows[3].kind, Ui_Row_Kind.Group)
	testing.expect_value(t, rows[3].name, "busy ×1")
	testing.expect_value(t, rows[3].rank, 2)
	testing.expect_value(t, rows[4].name, "busy · 1")
}

@(test)
test_ui_rows_rank_by_cumulative_urgency :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	history: History
	defer history_destroy(&history)
	history.window = 600 * time.Second
	history_append(&history, []Group_Sample{{name = "leak", cpu_percent = 1, memory_bytes = 8 << 30}}, tick_at(0))
	history_append(&history, []Group_Sample{{name = "hog", cpu_percent = 50, memory_bytes = 100 << 20}}, tick_at(0))

	samples := []Process_Sample{
		{pid = 1, name = "leak", cpu_fraction = 0.01, memory_bytes = 8 << 30},
		{pid = 2, name = "hog", cpu_fraction = 0.5, memory_bytes = 100 << 20},
	}
	groups := group_samples(samples)
	trends := history_trends(&history, groups)
	rows := ui_build_rows(groups, samples, trends, test_options(60, 2, test_display()), context.temp_allocator)

	// The leak's footprint is twice its budget; the hog uses 50 of 60 CPU.
	testing.expect_value(t, rows[1].key, "leak")
	testing.expect_value(t, rows[1].rank, 1)
	testing.expect_value(t, rows[2].key, "leak")
	testing.expect_value(t, rows[2].rank, 1)
	testing.expect_value(t, rows[3].key, "hog")
	testing.expect_value(t, rows[3].rank, 2)
}

@(test)
test_ui_rows_limit_and_quiet_state :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	quiet := ui_build_rows(nil, nil, nil, test_options(0, 12, test_display()), context.temp_allocator)
	testing.expect_value(t, len(quiet), 2)
	testing.expect_value(t, quiet[1].kind, Ui_Row_Kind.Note)
	testing.expect_value(t, quiet[1].name, "All quiet")

	samples := make([]Process_Sample, UI_PROCESS_LIMIT_PER_GROUP + 2, context.temp_allocator)
	for _, index in samples {
		samples[index] = {pid = i32(100 + index), name = "hog", cpu_fraction = 0.5}
	}
	groups := group_samples(samples)
	rows := ui_build_rows(groups, samples, nil, test_options(50, len(samples), test_display()), context.temp_allocator)
	testing.expect_value(t, rows[0].kind, Ui_Row_Kind.Header)
	testing.expect_value(t, rows[1].kind, Ui_Row_Kind.Group)
	testing.expect_value(t, rows[1].name, "hog ×6")
	for index in 2 ..< 2 + UI_PROCESS_LIMIT_PER_GROUP {
		testing.expect_value(t, rows[index].kind, Ui_Row_Kind.Process)
	}
	testing.expect_value(t, rows[2 + UI_PROCESS_LIMIT_PER_GROUP].kind, Ui_Row_Kind.Note)
	testing.expect_value(t, rows[2 + UI_PROCESS_LIMIT_PER_GROUP].name, "    … and 2 more")
}

@(test)
test_ui_total_percent :: proc(t: ^testing.T) {
	samples := []Process_Sample{
		{cpu_fraction = 0.5},
		{cpu_fraction = 1.0},
		{cpu_fraction = 0.25},
	}
	testing.expect(t, abs(ui_total_percent(samples, 10) - 17.5) < 0.001)
	testing.expect_value(t, ui_total_percent(samples, 0), f64(0))
}

@(test)
test_format_bytes_units :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, format_bytes(0), "0 KB")
	testing.expect_value(t, format_bytes(512 * 1024), "512 KB")
	testing.expect_value(t, format_bytes(512 << 20), "512.0 MB")
	testing.expect_value(t, format_bytes(2 << 30), "2.00 GB")
	testing.expect_value(t, format_bytes(12 << 30), "12.0 GB")
	testing.expect_value(t, format_bytes_delta(0), "0")
	testing.expect_value(t, format_bytes_delta(2 << 30), "+2.00 GB")
	testing.expect_value(t, format_bytes_delta(-(2 << 30)), "-2.00 GB")
}

@(test)
test_ui_saved_config_survives_stale_snapshot :: proc(t: ^testing.T) {
	previous := Ui_Snapshot{config = {interval_seconds = 2.5, row_order = .Stable}}
	incoming := Ui_Snapshot{config_gen = 4, config = {interval_seconds = 10, safelist = []string{"worker"}}}
	ui_preserve_saved_config(&incoming, &previous, 5)
	testing.expect_value(t, incoming.config.interval_seconds, f64(2.5))
	testing.expect_value(t, incoming.config.row_order, Row_Order.Stable)
	testing.expect_value(t, incoming.config.safelist[0], "worker")
	incoming.config_gen = 5
	incoming.config.interval_seconds = 3
	ui_preserve_saved_config(&incoming, &previous, 5)
	testing.expect_value(t, incoming.config.interval_seconds, f64(3))
}

@(test)
test_ui_order_drops_exited_pids_before_adding_newcomers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	order: Panel_Order
	defer ui_order_destroy(&order)
	rows := []Ui_Row{
		{kind = .Group, key = "A"},
		{kind = .Process, key = "A", pid = 1},
		{kind = .Process, key = "A", pid = 2},
	}
	_ = ui_order_rows(&order, rows, tick_at(0), 600*time.Second, context.temp_allocator)
	rows[1].pid = 3
	ordered := ui_order_rows(&order, rows, tick_at(5), 600*time.Second, context.temp_allocator)
	testing.expect_value(t, len(order.groups[0].pids), 2)
	testing.expect_value(t, order.groups[0].pids[0], i32(2))
	testing.expect_value(t, order.groups[0].pids[1], i32(3))
	testing.expect_value(t, ordered[1].pid, i32(2))
	testing.expect_value(t, ordered[2].pid, i32(3))
}

@(test)
test_ui_order_keeps_rows_in_place :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	order: Panel_Order
	defer ui_order_destroy(&order)

	first := []Ui_Row{
		{kind = .Header, name = "header"},
		{kind = .Group, key = "A", rank = 1, name = "A"},
		{kind = .Process, key = "A", pid = 1, rank = 1, name = "a1"},
		{kind = .Group, key = "B", rank = 2, name = "B"},
		{kind = .Process, key = "B", pid = 2, rank = 1, name = "b1"},
	}
	ordered := ui_order_rows(&order, first, tick_at(0), 600*time.Second, context.temp_allocator)
	testing.expect_value(t, len(ordered), 5)
	testing.expect_value(t, ordered[1].key, "A")
	testing.expect_value(t, ordered[3].key, "B")

	// B now ranks first, but the rows stay where they are: only the rank and
	// the values change.
	second := []Ui_Row{
		{kind = .Header, name = "header"},
		{kind = .Group, key = "B", rank = 1, name = "B"},
		{kind = .Process, key = "B", pid = 2, rank = 1, name = "b1"},
		{kind = .Group, key = "A", rank = 2, name = "A"},
		{kind = .Process, key = "A", pid = 1, rank = 1, name = "a1"},
	}
	ordered = ui_order_rows(&order, second, tick_at(5), 600*time.Second, context.temp_allocator)
	testing.expect_value(t, ordered[1].key, "A")
	testing.expect_value(t, ordered[1].rank, 2)
	testing.expect_value(t, ordered[3].key, "B")
	testing.expect_value(t, ordered[3].rank, 1)
}

@(test)
test_ui_order_adopt_sorts_to_the_ranks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	order: Panel_Order
	defer ui_order_destroy(&order)

	// The stable order is A then B, but the ranks say B belongs first: adopting
	// the order is what the Sort button does, so it must sort by rank rather
	// than keep the display order.
	rows := []Ui_Row{
		{kind = .Group, key = "A", rank = 2, name = "A"},
		{kind = .Process, key = "A", pid = 1, rank = 2, name = "a1"},
		{kind = .Group, key = "B", rank = 1, name = "B"},
		{kind = .Process, key = "B", pid = 2, rank = 1, name = "b1"},
	}
	_ = ui_order_rows(&order, rows, tick_at(0), 600*time.Second, context.temp_allocator)
	testing.expect_value(t, order.groups[0].name, "A")

	ui_order_adopt(&order, rows)
	testing.expect_value(t, order.groups[0].name, "B")
	testing.expect_value(t, order.groups[0].pids[0], i32(2))
	testing.expect_value(t, order.groups[1].name, "A")

	// The adopted order is what later snapshots are laid out into.
	ordered := ui_order_rows(&order, rows, tick_at(5), 600*time.Second, context.temp_allocator)
	testing.expect_value(t, ordered[0].key, "B")
	testing.expect_value(t, ordered[2].key, "A")
}

@(test)
test_ui_order_appends_new_groups_and_prunes_stale :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	order: Panel_Order
	defer ui_order_destroy(&order)

	base := []Ui_Row{
		{kind = .Group, key = "A", rank = 1, name = "A"},
		{kind = .Group, key = "B", rank = 2, name = "B"},
	}
	_ = ui_order_rows(&order, base, tick_at(0), 600*time.Second, context.temp_allocator)

	// A new group C appears: it is appended, so the existing rows do not move.
	with_new := []Ui_Row{
		{kind = .Group, key = "C", rank = 1, name = "C"},
		{kind = .Group, key = "A", rank = 2, name = "A"},
	}
	ordered := ui_order_rows(&order, with_new, tick_at(10), 600*time.Second, context.temp_allocator)
	testing.expect_value(t, ordered[0].key, "A")
	testing.expect_value(t, ordered[1].key, "C")

	// B stays missing past the grace period and is dropped.
	_ = ui_order_rows(&order, with_new, tick_at(1200), 600*time.Second, context.temp_allocator)
	testing.expect_value(t, ui_order_find(&order, "B"), -1)
	testing.expect_value(t, len(order.groups), 2)
}

@(test)
test_ui_order_compacts_stale_groups_preserving_order :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	order: Panel_Order
	defer ui_order_destroy(&order)

	base := []Ui_Row{
		{kind = .Group, key = "A", rank = 1, name = "A"},
		{kind = .Process, key = "A", pid = 1, rank = 1, name = "a1"},
		{kind = .Group, key = "B", rank = 2, name = "B"},
		{kind = .Process, key = "B", pid = 2, rank = 1, name = "b1"},
		{kind = .Group, key = "C", rank = 3, name = "C"},
		{kind = .Process, key = "C", pid = 3, rank = 1, name = "c1"},
		{kind = .Group, key = "D", rank = 4, name = "D"},
	}
	_ = ui_order_rows(&order, base, tick_at(0), 600*time.Second, context.temp_allocator)

	remaining := []Ui_Row{
		{kind = .Group, key = "C", rank = 1, name = "C"},
		{kind = .Process, key = "C", pid = 3, rank = 1, name = "c1"},
		{kind = .Group, key = "A", rank = 2, name = "A"},
		{kind = .Process, key = "A", pid = 1, rank = 1, name = "a1"},
	}
	// First tick without B/D records their absence; past grace they compact out.
	_ = ui_order_rows(&order, remaining, tick_at(10), 600*time.Second, context.temp_allocator)
	ordered := ui_order_rows(&order, remaining, tick_at(1200), 600*time.Second, context.temp_allocator)

	testing.expect_value(t, len(order.groups), 2)
	testing.expect_value(t, order.groups[0].name, "A")
	testing.expect_value(t, order.groups[1].name, "C")
	testing.expect_value(t, ordered[0].key, "A")
	testing.expect_value(t, ordered[1].pid, i32(1))
	testing.expect_value(t, ordered[2].key, "C")
	testing.expect_value(t, ordered[3].pid, i32(3))
}

@(test)
test_settings_key_ignores_command_and_control_shortcuts :: proc(t: ^testing.T) {
	testing.expect(t, settings_text_input_blocked(AK.EventModifierFlags{.Command}), "Cmd+V/C/X must not insert text")
	testing.expect(t, settings_text_input_blocked(AK.EventModifierFlags{.Control}), "Ctrl shortcuts must not insert text")
	testing.expect(t, settings_text_input_blocked(AK.EventModifierFlags{.Command, .Shift}), "Cmd+Shift shortcuts must not insert text")
	testing.expect(t, !settings_text_input_blocked(AK.EventModifierFlags{}), "plain typing must insert text")
	testing.expect(t, !settings_text_input_blocked(AK.EventModifierFlags{.Shift}), "shifted typing must insert text")
}

@(test)
test_ui_order_keeps_standalone_notes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	order: Panel_Order
	defer ui_order_destroy(&order)
	rows := []Ui_Row{
		{kind = .Header, name = "header"},
		{kind = .Note, name = "All quiet"},
	}
	ordered := ui_order_rows(&order, rows, tick_at(0), 600*time.Second, context.temp_allocator)
	testing.expect_value(t, len(ordered), 2)
	testing.expect_value(t, ordered[1].name, "All quiet")
}

@(test)
test_snapshot_round_trip_frees_cleanly :: proc(t: ^testing.T) {
	samples := []Process_Sample{
		{pid = 10, name = "hw_clay", cpu_fraction = 0.8, memory_bytes = 512 << 20},
		{pid = 20, name = "Brave Browser", cpu_fraction = 0.3, memory_bytes = 256 << 20},
	}
	groups := group_samples(samples)
	options := test_options(42, len(samples), test_display())
	rows := ui_build_rows(groups, samples, nil, options, context.allocator)
	snapshot := new(Ui_Snapshot, context.allocator)
	snapshot^ = {
		allocator     = context.allocator,
		total_percent = options.total_percent,
		process_count = options.process_count,
		config        = options.config,
		rows          = rows,
	}
	ui_snapshot_destroy(snapshot)
}

@(test)
test_snapshot_round_trip_quiet_state :: proc(t: ^testing.T) {
	rows := ui_build_rows(nil, nil, nil, test_options(0, 12, test_display()), context.allocator)
	snapshot := new(Ui_Snapshot, context.allocator)
	snapshot^ = {allocator = context.allocator, rows = rows}
	ui_snapshot_destroy(snapshot)
}

@(test)
test_ui_rows_keep_process_rows_once_shown :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := test_display()
	options := test_options(10, 3, state)
	options.config.row_order = .Stable

	// Two members earn rows on their footprint, a third stays below both floors.
	first := []Process_Sample{
		{pid = 10, name = "helper", cpu_fraction = 0.001, memory_bytes = 600 << 20},
		{pid = 30, name = "helper", cpu_fraction = 0.001, memory_bytes = 1500 << 20},
		{pid = 40, name = "helper", cpu_fraction = 0.001, memory_bytes = 100 << 20},
	}
	rows := ui_build_rows(group_samples(first), first, nil, options, context.temp_allocator)
	testing.expect_value(t, len(rows), 4) // header, group, two rows
	testing.expect_value(t, rows[2].pid, i32(30)) // ranked by footprint
	testing.expect_value(t, rows[3].pid, i32(10))

	// pid 10 goes quiet: its row stays.
	second := []Process_Sample{
		{pid = 10, name = "helper", cpu_fraction = 0.001, memory_bytes = 400 << 20},
		{pid = 30, name = "helper", cpu_fraction = 0.001, memory_bytes = 1500 << 20},
		{pid = 40, name = "helper", cpu_fraction = 0.001, memory_bytes = 100 << 20},
	}
	rows = ui_build_rows(group_samples(second), second, nil, options, context.temp_allocator)
	testing.expect_value(t, len(rows), 4)
	testing.expect_value(t, rows[3].pid, i32(10))

	// pid 10 exits: the group keeps two rows, filled by the next-ranked member.
	third := []Process_Sample{
		{pid = 30, name = "helper", cpu_fraction = 0.001, memory_bytes = 1500 << 20},
		{pid = 40, name = "helper", cpu_fraction = 0.001, memory_bytes = 100 << 20},
	}
	rows = ui_build_rows(group_samples(third), third, nil, options, context.temp_allocator)
	testing.expect_value(t, len(rows), 4)
	testing.expect_value(t, rows[2].pid, i32(30))
	testing.expect_value(t, rows[3].pid, i32(40))
}

@(test)
test_ui_rows_note_stays_once_shown :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := test_display()
	options := test_options(60, 6, state)
	options.config.row_order = .Stable

	busy := make([]Process_Sample, 6, context.temp_allocator)
	for index in 0 ..< 6 {
		busy[index] = {pid = i32(100 + index), name = "worker", cpu_fraction = 0.05, memory_bytes = 600 << 20}
	}
	rows := ui_build_rows(group_samples(busy), busy, nil, options, context.temp_allocator)
	testing.expect_value(t, len(rows), 7) // header, group, four rows, note
	testing.expect_value(t, rows[6].kind, Ui_Row_Kind.Note)
	testing.expect_value(t, rows[6].name, "    … and 2 more")

	// Only one member is busy now: the four rows stay (sticky) and so does the
	// note, so the list keeps its height.
	quiet := make([]Process_Sample, 6, context.temp_allocator)
	for index in 0 ..< 6 {
		quiet[index] = {pid = i32(100 + index), name = "worker", cpu_fraction = 0.001, memory_bytes = 100 << 20}
	}
	quiet[0].memory_bytes = 1500 << 20
	rows = ui_build_rows(group_samples(quiet), quiet, nil, options, context.temp_allocator)
	testing.expect_value(t, len(rows), 7)
	testing.expect_value(t, rows[6].kind, Ui_Row_Kind.Note)
	testing.expect_value(t, rows[6].name, "")
}

@(test)
test_ui_display_prunes_a_group_after_the_window :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := test_display()
	options := test_options(10, 1, state)

	samples := []Process_Sample {
		{pid = 10, name = "helper", cpu_fraction = 0.2, memory_bytes = 600 << 20},
	}
	_ = ui_build_rows(group_samples(samples), samples, nil, options, context.temp_allocator)
	testing.expect_value(t, len(state.groups), 1)

	// A build with the group gone and the window elapsed drops its entry, key
	// and all.
	options.now = time.tick_add(options.now, time.Duration(options.config.window_seconds*f64(time.Second)) + time.Second)
	_ = ui_build_rows(nil, nil, nil, options, context.temp_allocator)
	testing.expect_value(t, len(state.groups), 0)

	// A group still present keeps its entry, so its sticky rows survive.
	_ = ui_build_rows(group_samples(samples), samples, nil, options, context.temp_allocator)
	testing.expect_value(t, len(state.groups), 1)
	options.now = time.tick_add(options.now, time.Duration(options.config.window_seconds*f64(time.Second)) + time.Second)
	_ = ui_build_rows(group_samples(samples), samples, nil, options, context.temp_allocator)
	testing.expect_value(t, len(state.groups), 1)

	ui_display_destroy(state)
	free(state)
}

@(test)
test_ui_stat_ranks_rank_each_column_independently :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := test_display()
	defer {
		ui_display_destroy(state)
		free(state)
	}
	// Group "mem_heavy" wins overall rank via memory, while "cpu_heavy" wins CPU.
	// Zero GPU stays unranked (0). Process rows are ranked across all groups.
	samples := []Process_Sample{
		{pid = 10, name = "mem_heavy", cpu_fraction = 0.02, memory_bytes = 3000 << 20},
		{pid = 11, name = "mem_heavy", cpu_fraction = 0.01, memory_bytes = 600 << 20},
		{pid = 20, name = "cpu_heavy", cpu_fraction = 0.54, memory_bytes = 150 << 20},
		{pid = 30, name = "mid", cpu_fraction = 0.20, memory_bytes = 900 << 20},
	}
	trends := []Group_Trend{
		{name = "mem_heavy", cpu_avg = 3.0, memory_growth = 10 << 20},
		{name = "cpu_heavy", cpu_avg = 25.0, memory_growth = 500 << 20},
		{name = "mid", cpu_avg = 15.0, memory_growth = -(50 << 20)},
	}
	rows := ui_build_rows(group_samples(samples), samples, trends, test_options(30, len(samples), state), context.temp_allocator)

	find_group :: proc(rs: []Ui_Row, key: string) -> Ui_Row {
		for r in rs {
			if r.kind == .Group && r.key == key {
				return r
			}
		}
		return {}
	}
	find_proc :: proc(rs: []Ui_Row, pid: i32) -> Ui_Row {
		for r in rs {
			if r.kind == .Process && r.pid == pid {
				return r
			}
		}
		return {}
	}

	g_mem := find_group(rows, "mem_heavy")
	g_cpu := find_group(rows, "cpu_heavy")
	g_mid := find_group(rows, "mid")

	// Independent group column ranks
	testing.expect_value(t, g_mem.memory_rank, 1)
	testing.expect_value(t, g_mid.memory_rank, 2)
	testing.expect_value(t, g_cpu.memory_rank, 3)

	testing.expect_value(t, g_cpu.cpu_rank, 1)
	testing.expect_value(t, g_mid.cpu_rank, 2)
	testing.expect_value(t, g_mem.cpu_rank, 3)

	testing.expect_value(t, g_cpu.window_cpu_rank, 1)
	testing.expect_value(t, g_mid.window_cpu_rank, 2)
	testing.expect_value(t, g_mem.window_cpu_rank, 3)

	testing.expect_value(t, g_cpu.window_memory_rank, 1)
	testing.expect_value(t, g_mem.window_memory_rank, 2)
	testing.expect_value(t, g_mid.window_memory_rank, 0) // negative growth stays unranked

	testing.expect_value(t, g_mem.gpu_rank, 0) // 0.0% GPU stays unranked

	// Independent process column ranks across all groups
	p10 := find_proc(rows, 10)
	p20 := find_proc(rows, 20)
	p30 := find_proc(rows, 30)
	testing.expect_value(t, p10.memory_rank, 1)
	testing.expect_value(t, p30.memory_rank, 2)
	testing.expect_value(t, p20.cpu_rank, 1)
	testing.expect_value(t, p30.cpu_rank, 2)
}

@(test)
test_ui_rows_keep_sticky_processes_at_per_group_limit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := test_display()
	defer {
		ui_display_destroy(state)
		free(state)
	}
	order: Panel_Order
	defer ui_order_destroy(&order)

	// Six eligible processes in one group: first build picks the top 4 (100..103).
	first := []Process_Sample{
		{pid = 100, name = "browser", cpu_fraction = 0.50, memory_bytes = 600 << 20},
		{pid = 101, name = "browser", cpu_fraction = 0.40, memory_bytes = 600 << 20},
		{pid = 102, name = "browser", cpu_fraction = 0.30, memory_bytes = 600 << 20},
		{pid = 103, name = "browser", cpu_fraction = 0.20, memory_bytes = 600 << 20},
		{pid = 104, name = "browser", cpu_fraction = 0.10, memory_bytes = 600 << 20},
		{pid = 105, name = "browser", cpu_fraction = 0.05, memory_bytes = 600 << 20},
	}
	options := test_options(50, len(first), state)
	options.config.row_order = .Stable
	rows := ui_build_rows(group_samples(first), first, nil, options, context.temp_allocator)
	ui_order_adopt(&order, rows)
	ordered := ui_order_rows(&order, rows, tick_at(0), 600*time.Second, context.temp_allocator)
	testing.expect_value(t, ordered[2].pid, i32(100))
	testing.expect_value(t, ordered[3].pid, i32(101))
	testing.expect_value(t, ordered[4].pid, i32(102))
	testing.expect_value(t, ordered[5].pid, i32(103))

	// A 5th process (104) spikes above all four shown processes, and 103 jumps
	// ahead of 100: the four living sticky rows must stay in their locked order.
	second := []Process_Sample{
		{pid = 100, name = "browser", cpu_fraction = 0.10, memory_bytes = 600 << 20},
		{pid = 101, name = "browser", cpu_fraction = 0.20, memory_bytes = 600 << 20},
		{pid = 102, name = "browser", cpu_fraction = 0.30, memory_bytes = 600 << 20},
		{pid = 103, name = "browser", cpu_fraction = 0.40, memory_bytes = 600 << 20},
		{pid = 104, name = "browser", cpu_fraction = 0.90, memory_bytes = 600 << 20},
		{pid = 105, name = "browser", cpu_fraction = 0.05, memory_bytes = 600 << 20},
	}
	rows = ui_build_rows(group_samples(second), second, nil, options, context.temp_allocator)
	ordered = ui_order_rows(&order, rows, tick_at(5), 600*time.Second, context.temp_allocator)
	testing.expect_value(t, ordered[2].pid, i32(100))
	testing.expect_value(t, ordered[3].pid, i32(101))
	testing.expect_value(t, ordered[4].pid, i32(102))
	testing.expect_value(t, ordered[5].pid, i32(103))
	// Ranks still update even though rows stay put.
	testing.expect_value(t, ordered[5].rank, 1)
	testing.expect_value(t, ordered[2].rank, 4)

	// Once pid 102 exits, 104 fills the freed slot and is appended after the
	// remaining locked rows.
	third := []Process_Sample{
		{pid = 100, name = "browser", cpu_fraction = 0.10, memory_bytes = 600 << 20},
		{pid = 101, name = "browser", cpu_fraction = 0.20, memory_bytes = 600 << 20},
		{pid = 103, name = "browser", cpu_fraction = 0.40, memory_bytes = 600 << 20},
		{pid = 104, name = "browser", cpu_fraction = 0.90, memory_bytes = 600 << 20},
		{pid = 105, name = "browser", cpu_fraction = 0.05, memory_bytes = 600 << 20},
	}
	rows = ui_build_rows(group_samples(third), third, nil, options, context.temp_allocator)
	ordered = ui_order_rows(&order, rows, tick_at(10), 600*time.Second, context.temp_allocator)
	testing.expect_value(t, ordered[2].pid, i32(100))
	testing.expect_value(t, ordered[3].pid, i32(101))
	testing.expect_value(t, ordered[4].pid, i32(103))
	testing.expect_value(t, ordered[5].pid, i32(104))
}

@(test)
test_ui_rows_keep_sticky_groups_at_group_limit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := test_display()
	defer {
		ui_display_destroy(state)
		free(state)
	}
	order: Panel_Order
	defer ui_order_destroy(&order)

	names := [UI_GROUP_LIMIT + 2]string{
		"g01", "g02", "g03", "g04", "g05", "g06",
		"g07", "g08", "g09", "g10", "g11", "g12",
	}
	first := make([]Process_Sample, len(names), context.temp_allocator)
	for name, idx in names {
		first[idx] = {
			pid          = i32(200 + idx),
			name         = name,
			cpu_fraction = f64(len(names)-idx) * 0.05,
			memory_bytes = 1200 << 20,
		}
	}
	options := test_options(50, len(first), state)
	options.config.row_order = .Stable
	rows := ui_build_rows(group_samples(first), first, nil, options, context.temp_allocator)
	ui_order_adopt(&order, rows)
	ordered := ui_order_rows(&order, rows, tick_at(0), 600*time.Second, context.temp_allocator)

	initial_groups := make([dynamic]string, 0, UI_GROUP_LIMIT, context.temp_allocator)
	for row in ordered {
		if row.kind == .Group {
			append(&initial_groups, row.key)
		}
	}
	testing.expect_value(t, len(initial_groups), UI_GROUP_LIMIT)
	testing.expect_value(t, initial_groups[0], "g01")
	testing.expect_value(t, initial_groups[UI_GROUP_LIMIT-1], "g10")

	// g11 spikes above every shown group: the 10 already-shown active groups
	// stay put instead of swapping g10 out for g11.
	second := make([]Process_Sample, len(names), context.temp_allocator)
	copy(second, first)
	second[UI_GROUP_LIMIT].cpu_fraction = 2.0
	rows = ui_build_rows(group_samples(second), second, nil, options, context.temp_allocator)
	ordered = ui_order_rows(&order, rows, tick_at(5), 600*time.Second, context.temp_allocator)

	next_groups := make([dynamic]string, 0, UI_GROUP_LIMIT, context.temp_allocator)
	for row in ordered {
		if row.kind == .Group {
			append(&next_groups, row.key)
		}
	}
	testing.expect_value(t, len(next_groups), UI_GROUP_LIMIT)
	for idx in 0 ..< UI_GROUP_LIMIT {
		testing.expect_value(t, next_groups[idx], initial_groups[idx])
	}
}

@(test)
test_ui_rows_live_order_admits_spiking_groups_and_processes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := test_display()
	defer {
		ui_display_destroy(state)
		free(state)
	}

	names := [UI_GROUP_LIMIT + 2]string{
		"g01", "g02", "g03", "g04", "g05", "g06",
		"g07", "g08", "g09", "g10", "g11", "g12",
	}
	first := make([]Process_Sample, len(names), context.temp_allocator)
	for name, idx in names {
		first[idx] = {
			pid          = i32(300 + idx),
			name         = name,
			cpu_fraction = f64(len(names)-idx) * 0.05,
			memory_bytes = 1200 << 20,
		}
	}
	options := test_options(50, len(first), state)
	testing.expect_value(t, options.config.row_order, Row_Order.Live)
	_ = ui_build_rows(group_samples(first), first, nil, options, context.temp_allocator)

	// In Live order, g11 spiking above every shown group must immediately
	// displace g10 and take rank 1.
	second := make([]Process_Sample, len(names), context.temp_allocator)
	copy(second, first)
	second[UI_GROUP_LIMIT].cpu_fraction = 2.0
	rows := ui_build_rows(group_samples(second), second, nil, options, context.temp_allocator)

	live_groups := make([dynamic]string, 0, UI_GROUP_LIMIT, context.temp_allocator)
	for row in rows {
		if row.kind == .Group {
			append(&live_groups, row.key)
		}
	}
	testing.expect_value(t, len(live_groups), UI_GROUP_LIMIT)
	testing.expect_value(t, live_groups[0], "g11")

	// Within a group, a spiking 5th process must immediately enter the top 4.
	proc_first := []Process_Sample{
		{pid = 400, name = "browser", cpu_fraction = 0.50, memory_bytes = 600 << 20},
		{pid = 401, name = "browser", cpu_fraction = 0.40, memory_bytes = 600 << 20},
		{pid = 402, name = "browser", cpu_fraction = 0.30, memory_bytes = 600 << 20},
		{pid = 403, name = "browser", cpu_fraction = 0.20, memory_bytes = 600 << 20},
		{pid = 404, name = "browser", cpu_fraction = 0.10, memory_bytes = 600 << 20},
	}
	_ = ui_build_rows(group_samples(proc_first), proc_first, nil, options, context.temp_allocator)

	proc_second := []Process_Sample{
		{pid = 400, name = "browser", cpu_fraction = 0.10, memory_bytes = 600 << 20},
		{pid = 401, name = "browser", cpu_fraction = 0.20, memory_bytes = 600 << 20},
		{pid = 402, name = "browser", cpu_fraction = 0.30, memory_bytes = 600 << 20},
		{pid = 403, name = "browser", cpu_fraction = 0.40, memory_bytes = 600 << 20},
		{pid = 404, name = "browser", cpu_fraction = 0.90, memory_bytes = 600 << 20},
	}
	proc_rows := ui_build_rows(group_samples(proc_second), proc_second, nil, options, context.temp_allocator)
	testing.expect_value(t, proc_rows[2].pid, i32(404))
	testing.expect_value(t, proc_rows[3].pid, i32(403))
}

@(test)
test_ui_rows_include_disk_write_heavy_idle_group :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	samples := []Process_Sample{
		{pid = 1, name = "busy", cpu_fraction = 0.5, disk_write_bps = 0},
		{pid = 2, name = "dumper", cpu_fraction = 0.001, memory_bytes = 32 << 20, disk_write_bps = 100 * f64(1 << 20)},
	}
	groups := group_samples(samples)
	rows := ui_build_rows(groups, samples, nil, test_options(10, 2, test_display()), context.temp_allocator)

	// 100 MB/s against 50 MB/s budget gives urgency 2.0, ranking above 50% CPU (0.83).
	testing.expect_value(t, len(rows), 5)
	testing.expect_value(t, rows[1].kind, Ui_Row_Kind.Group)
	testing.expect_value(t, rows[1].name, "dumper ×1")
	testing.expect_value(t, rows[1].disk_write, "100.0 MB/s")
	testing.expect_value(t, rows[1].disk_write_rank, 1)
	testing.expect_value(t, rows[2].kind, Ui_Row_Kind.Process)
	testing.expect_value(t, rows[2].disk_write, "100.0 MB/s")
	testing.expect_value(t, rows[2].disk_write_rank, 1)
	testing.expect_value(t, rows[3].disk_write, "0 KB/s")
	testing.expect_value(t, rows[3].disk_write_rank, 0)

	text := ui_groups_text(groups, samples, nil, config_defaults(), context.temp_allocator)
	testing.expect(t, strings.contains(text, "disk write 100.0 MB/s"), "diagnostics text includes disk write rate")
}
