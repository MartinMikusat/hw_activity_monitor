// Tests for the neo-based panel layout, font-size-derived metrics, series
// downsampling, settings scene, and docked mode dismissal behavior.

package activity_monitor

import "core:testing"
import "hw_interface:."

@(test)
panel_block_rows_keeps_the_chart_minimum :: proc(t: ^testing.T) {
	testing.expect_value(t, panel_block_rows(1), PANEL_CHART_MIN_ROWS)
	testing.expect_value(t, panel_block_rows(3), PANEL_CHART_MIN_ROWS)
	testing.expect_value(t, panel_block_rows(4), PANEL_CHART_MIN_ROWS)
	testing.expect_value(t, panel_block_rows(7), 7)
}

@(test)
panel_chart_column_is_a_third_of_the_content :: proc(t: ^testing.T) {
	testing.expect_value(t, panel_chart_column_width(900), f32(300))
	testing.expect_value(t, panel_chart_column_width(1440), f32(480))
}

@(test)
theme_resolves_against_the_system :: proc(t: ^testing.T) {
	testing.expect_value(t, theme_is_dark(.Light, true), false)
	testing.expect_value(t, theme_is_dark(.Light, false), false)
	testing.expect_value(t, theme_is_dark(.Dark, false), true)
	testing.expect_value(t, theme_is_dark(.Dark, true), true)
	testing.expect_value(t, theme_is_dark(.System, true), true)
	testing.expect_value(t, theme_is_dark(.System, false), false)
}

@(test)
panel_window_text_names_the_window :: proc(t: ^testing.T) {
	testing.expect_value(t, panel_window_text(30), "30s")
	testing.expect_value(t, panel_window_text(600), "10m")
	testing.expect_value(t, panel_window_text(3600), "1h")
}

@(test)
panel_docked_mode_prevents_hide_on_resign_key :: proc(t: ^testing.T) {
	testing.expect_value(t, panel_should_hide_on_resign_key(true, false), true)
	testing.expect_value(t, panel_should_hide_on_resign_key(true, true), false)
	testing.expect_value(t, panel_should_hide_on_resign_key(false, false), false)
	testing.expect_value(t, panel_should_hide_on_resign_key(false, true), false)
}

@(test)
panel_popover_expands_when_more_rows_arrive_while_visible :: proc(t: ^testing.T) {
	// Visible popover with more rows arriving expands to full needed height.
	h, resize := panel_target_popover_height(544, 210, visible = true, same_layout = true, same_font = true)
	testing.expect_value(t, h, f32(544))
	testing.expect_value(t, resize, true)

	// Visible popover does not shrink on transient row drops.
	h, resize = panel_target_popover_height(300, 544, visible = true, same_layout = true, same_font = true)
	testing.expect_value(t, h, f32(544))
	testing.expect_value(t, resize, false)

	// Reopening (not visible) or returning from Settings (different layout) adopts exact height.
	h, resize = panel_target_popover_height(300, 544, visible = false, same_layout = true, same_font = true)
	testing.expect_value(t, h, f32(300))
	testing.expect_value(t, resize, true)

	h, resize = panel_target_popover_height(544, 380, visible = true, same_layout = false, same_font = true)
	testing.expect_value(t, h, f32(544))
	testing.expect_value(t, resize, true)
}

@(test)
panel_metrics_scale_monotonically_with_font_size :: proc(t: ^testing.T) {
	small := panel_metrics_for(8)
	base := panel_metrics_for(f32(FONT_SIZE_DEFAULT))
	large := panel_metrics_for(14)
	testing.expect(t, small.panel_width < base.panel_width && base.panel_width < large.panel_width, "panel_width must scale with font_size")
	testing.expect(t, small.row_height < base.row_height && base.row_height < large.row_height, "row_height must scale with font_size")
	testing.expect(t, small.settings_height < base.settings_height && base.settings_height < large.settings_height, "settings_height must scale with font_size")
}

panel_test_rows :: proc() -> []Ui_Row {
	rows := make([]Ui_Row, 7, context.temp_allocator)
	rows[0] = {kind = .Header, name = "Activity"}
	rows[1] = {kind = .Group, key = "one", rank = 1, name = "one", cpu = "1.0%", memory = "10.0 MB"}
	rows[2] = {kind = .Group, key = "two", rank = 2, name = "two"}
	rows[3] = {kind = .Process, key = "two", pid = 10, rank = 1, name = "helper"}
	rows[4] = {kind = .Process, key = "two", pid = 11, rank = 2, name = "worker"}
	rows[5] = {kind = .Process, key = "two", pid = 12, rank = 3, name = "indexer"}
	rows[6] = {kind = .Note, key = "two", name = "… and 2 more"}
	return rows
}

@(test)
panel_maximized_block_spans_its_chart :: proc(t: ^testing.T) {
	m := panel_metrics_for(f32(FONT_SIZE_DEFAULT))
	block_one := panel_compute_block_layout(10, 20, 1200, 1, m)
	block_two := panel_compute_block_layout(10, 20, 1200, 5, m)
	testing.expect_value(t, block_one.rows_col.h, f32(PANEL_CHART_MIN_ROWS) * m.row_height)
	testing.expect_value(t, block_two.rows_col.h, f32(5) * m.row_height)

	inner_w := f32(1200) - m.block_pad * 2
	testing.expect_value(t, block_one.labels_col.w, m.chart_label_w)
	testing.expect_value(t, block_one.chart_col.w, panel_chart_column_width(inner_w))
	testing.expect_value(
		t,
		block_one.rows_col.w + block_one.labels_col.w + block_one.chart_col.w + m.chart_gap * 2,
		inner_w,
	)

	// Label bands align with the two series bands above the axis.
	testing.expect_value(t, block_one.chart_axis.h, m.chart_axis_h)
	testing.expect_value(t, block_one.chart_body.h + block_one.chart_axis.h, block_one.rows_col.h)
	testing.expect_value(t, block_one.label_cpu.y, block_one.chart_body.y)
	testing.expect_value(t, block_one.label_cpu.h, block_one.chart_body.h / 2)
	testing.expect_value(t, block_one.label_mem.y, block_one.chart_body.y + block_one.chart_body.h / 2)
	testing.expect_value(t, block_one.label_mem.h, block_one.chart_body.h / 2)
	testing.expect_value(t, block_one.label_axis.y, block_one.chart_axis.y)
}

@(test)
panel_labels_line_up_with_their_columns :: proc(t: ^testing.T) {
	m := panel_metrics_for(f32(FONT_SIZE_DEFAULT))
	stats := Stat_Selection{cpu = true, gpu = true, memory = true, window_cpu = true, window_memory = true}
	cols := panel_compute_columns({0, 0, m.panel_width, m.row_height}, stats, show_spark = true, m = m)
	testing.expect(t, cols.name.x > cols.rank.x, "Process must follow #")
	testing.expect(t, cols.cpu.x > cols.name.x, "CPU must follow Process")
	testing.expect(t, cols.gpu.x > cols.cpu.x, "GPU must follow CPU")
	testing.expect(t, cols.memory.x > cols.gpu.x, "Memory must follow GPU")
	testing.expect(t, cols.window_cpu.x > cols.memory.x, "window CPU must follow Memory")
	testing.expect(t, cols.spark.x > cols.window_cpu.x, "spark must follow window CPU")
	testing.expect(t, cols.window_memory.x > cols.spark.x, "window memory must follow spark")
}

@(test)
panel_maximized_live_labels_match_data_row_inset :: proc(t: ^testing.T) {
	m := panel_metrics_for(f32(FONT_SIZE_DEFAULT))
	block := panel_compute_block_layout(10, 20, 1200, PANEL_CHART_MIN_ROWS, m)
	labels_rect := hw_interface.Rect{block.rows_col.x, block.rows_col.y, block.rows_col.w, m.labels_height}
	label_content := panel_row_content_rect(labels_rect)
	row_content := panel_row_content_rect({block.rows_col.x, block.rows_col.y, block.rows_col.w, m.row_height})
	testing.expect_value(t, label_content.x, block.rows_col.x + 6)
	testing.expect_value(t, label_content.w, block.rows_col.w - 12)
	testing.expect_value(t, label_content.x, row_content.x)
	testing.expect_value(t, label_content.w, row_content.w)
}

@(test)
panel_downsample_series_preserves_peak :: proc(t: ^testing.T) {
	series: [120]f32
	series[73] = 95.0
	out: [PANEL_CHART_MAX_POINTS]f32
	sampled := panel_downsample_series(series[:], out[:])
	testing.expect_value(t, len(sampled), PANEL_CHART_MAX_POINTS)
	peak: f32
	for v in sampled {
		peak = max(peak, v)
	}
	testing.expect_value(t, peak, f32(95.0))
}

@(test)
panel_neo_scenes_compose_without_overflow :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rows := panel_test_rows()
	long_series: [120]f32
	long_series[60] = 80
	rows[1].spark = long_series[:]
	rows[1].spark_memory = long_series[:]
	rows[1].cpu_peak = 80
	rows[1].memory_peak = 10 << 20

	scene := new(hw_interface.Scene)
	defer {
		hw_interface.scene_destroy(scene)
		free(scene)
	}

	m := panel_metrics_for(f32(FONT_SIZE_DEFAULT))

	// Popover scene
	panel.scroll = hw_interface.scroll_area_init()
	panel_compose_scene(scene, {m.panel_width, 400}, rows, .Popover, dark = false, now_s = 1.0, font_size = m.font_size)
	testing.expect(t, !scene.overflow, "popover scene overflowed")
	testing.expect_value(t, panel.scroll.maximum.x, f32(0))
	has_dock := false
	for item in hw_interface.controls(scene) {
		if item.id == hw_interface.Id(Panel_Control_Id.Dock) {
			has_dock = true
		}
	}
	testing.expect(t, has_dock, "Dock toggle control must be registered")

	// Maximized scene
	panel.scroll = hw_interface.scroll_area_init()
	panel_compose_scene(scene, {1400, 900}, rows, .Maximized, dark = true, now_s = 2.0, font_size = m.font_size)
	testing.expect(t, !scene.overflow, "maximized scene overflowed")

	// Settings modal scene at default and larger font sizes
	settings.open = true
	settings.draft = config_defaults()
	settings.texts[.Window] = "10"
	settings.texts[.Interval] = "5"
	defer {
		settings.open = false
		settings.texts[.Window] = ""
		settings.texts[.Interval] = ""
	}
	panel_compose_scene(scene, {m.panel_width, m.settings_height}, nil, .Popover, dark = false, now_s = 3.0, font_size = m.font_size)
	testing.expect(t, !scene.overflow, "settings scene overflowed")
	has_save := false
	has_theme := false
	has_order := false
	has_font := false
	for item in hw_interface.controls(scene) {
		if item.id == hw_interface.Id(Panel_Control_Id.Settings_Save) {
			has_save = true
		}
		if item.id == hw_interface.Id(Panel_Control_Id.Settings_Theme_Light) {
			has_theme = true
		}
		if item.id == hw_interface.Id(Panel_Control_Id.Settings_Order_Stable) {
			has_order = true
		}
		if item.id == hw_interface.Id(Panel_Control_Id.Settings_Font_Down) {
			has_font = true
		}
	}
	testing.expect(t, has_save, "Settings Save button must be registered")
	testing.expect(t, has_theme, "Settings Theme segmented control must be registered")
	testing.expect(t, has_order, "Settings Row order segmented control must be registered")
	testing.expect(t, has_font, "Settings Font size control must be registered")
}

@(test)
panel_stat_rank_color_highlights_top_four :: proc(t: ^testing.T) {
	for dark in ([2]bool{false, true}) {
		theme := panel_theme_for(dark)
		for rank in ([2]int{0, 5}) {
			testing.expect_value(t, panel_stat_rank_color(rank, theme), theme.ink)
		}

		fg1 := panel_stat_rank_color(1, theme)
		testing.expect_value(t, fg1, theme.accent)

		for rank in ([3]int{2, 3, 4}) {
			fg := panel_stat_rank_color(rank, theme)
			testing.expect(t, fg != theme.ink && fg != fg1, "ranks 2..4 must use orange foreground distinct from ink and rank 1")
		}
	}
}

@(test)
panel_rollup_columns_align_left_to_right :: proc(t: ^testing.T) {
	m := panel_metrics_for(f32(FONT_SIZE_DEFAULT))
	cols := panel_compute_rollup_columns({0, 0, 700, m.row_height}, m)
	testing.expect(t, cols.name.x > cols.rank.x, "Process must follow #")
	testing.expect(t, cols.cpu_time.x > cols.name.x, "CPU time must follow Process")
	testing.expect(t, cols.cpu_avg.x > cols.cpu_time.x, "Avg CPU must follow CPU time")
	testing.expect(t, cols.cpu_peak.x > cols.cpu_avg.x, "Peak CPU must follow Avg CPU")
	testing.expect(t, cols.mem_avg.x > cols.cpu_peak.x, "Avg mem must follow Peak CPU")
	testing.expect(t, cols.mem_peak.x > cols.mem_avg.x, "Peak mem must follow Avg mem")
}

@(test)
panel_rollup_maximized_scene_composes_with_range_toggle :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rows := panel_test_rows()
	spark := [ROLLUP_CHART_POINTS]f32{}
	spark[8] = 120
	spark[9] = 148
	spark_mem := [ROLLUP_CHART_POINTS]f32{}
	spark_mem[8] = 3.2e9
	spark_mem[9] = 4.8e9

	rollup_rows := [2]Ui_Rollup_Row{
		{
			rank          = 1,
			name          = "Google Chrome",
			active        = true,
			active_count  = 6,
			status_text   = "Active · 6 proc · 6h 20m",
			cpu_time_text = "1h 42m",
			cpu_avg_text  = "28%",
			cpu_peak_text = "148%",
			mem_avg_text  = "3.4 GB",
			mem_peak_text = "4.8 GB",
			cpu_time_rank = 1,
			cpu_avg_rank  = 2,
			cpu_peak_rank = 1,
			mem_avg_rank  = 1,
			mem_peak_rank = 1,
			spark         = spark[:],
			spark_memory  = spark_mem[:],
		},
		{
			rank          = 2,
			name          = "odin",
			active        = false,
			status_text   = "Exited · 2h ago · ran 18m",
			cpu_time_text = "36m",
			cpu_avg_text  = "180%",
			cpu_peak_text = "310%",
			mem_avg_text  = "1.8 GB",
			mem_peak_text = "2.6 GB",
			cpu_time_rank = 2,
			cpu_avg_rank  = 1,
			cpu_peak_rank = 2,
			mem_avg_rank  = 2,
			mem_peak_rank = 2,
			spark         = spark[:],
			spark_memory  = spark_mem[:],
		},
	}

	scene := new(hw_interface.Scene)
	defer {
		hw_interface.scene_destroy(scene)
		free(scene)
	}

	m := panel_metrics_for(f32(FONT_SIZE_DEFAULT))
	panel.scroll = hw_interface.scroll_area_init()
	panel_compose_scene(
		scene,
		{1200, 680},
		rows,
		.Maximized,
		dark = false,
		now_s = 1.0,
		font_size = m.font_size,
		rollup_rows = rollup_rows[:],
		rollup_header = "8h Overview · 2 groups (1 active, 1 exited) · 6h 20m recorded",
		range = .Hours_8,
	)
	testing.expect(t, !scene.overflow, "8h maximized scene overflowed")

	has_live := false
	has_8h := false
	for item in hw_interface.controls(scene) {
		if item.id == hw_interface.Id(Panel_Control_Id.Range_Live) {
			has_live = true
		}
		if item.id == hw_interface.Id(Panel_Control_Id.Range_8h) {
			has_8h = true
		}
	}
	testing.expect(t, has_live, "Live segment must be registered in maximized mode")
	testing.expect(t, has_8h, "8h segment must be registered in maximized mode")

	// Popover 8h scene also registers the range toggle and composes without overflow.
	panel.scroll = hw_interface.scroll_area_init()
	panel_compose_scene(
		scene,
		{m.panel_width, 320},
		rows,
		.Popover,
		dark = true,
		now_s = 2.0,
		font_size = m.font_size,
		rollup_rows = rollup_rows[:],
		rollup_header = "8h Overview · 2 groups (1 active, 1 exited) · 6h 20m recorded",
		range = .Hours_8,
	)
	testing.expect(t, !scene.overflow, "8h popover scene overflowed")
	pop_live := false
	pop_8h := false
	for item in hw_interface.controls(scene) {
		if item.id == hw_interface.Id(Panel_Control_Id.Range_Live) {
			pop_live = true
		}
		if item.id == hw_interface.Id(Panel_Control_Id.Range_8h) {
			pop_8h = true
		}
	}
	testing.expect(t, pop_live, "Live segment must be registered in popover mode")
	testing.expect(t, pop_8h, "8h segment must be registered in popover mode")
}

@(test)
panel_disk_write_columns_and_settings_checkbox :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	m := panel_metrics_for(f32(FONT_SIZE_DEFAULT))
	stats := config_stat_selection(config_defaults())
	testing.expect(t, stats.disk_write, "disk_write stat column should be enabled by default")

	cols := panel_compute_columns({0, 0, m.panel_width - m.pad_x * 2 - 12, m.row_height}, stats, show_spark = true, m = m)
	testing.expect(t, cols.disk_write.w == m.disk_write_w, "live disk_write column width")
	testing.expect(t, cols.memory.x + cols.memory.w < cols.disk_write.x, "memory sits left of disk_write")
	testing.expect(t, cols.disk_write.x + cols.disk_write.w < cols.window_cpu.x, "disk_write sits left of window_cpu")

	rcols := panel_compute_rollup_columns({0, 0, m.panel_width - m.pad_x * 2 - 12, m.row_height}, m)
	testing.expect(t, rcols.disk_write.w == m.rollup_disk_write_w, "rollup disk_write column width")
	testing.expect(t, rcols.mem_peak.x + rcols.mem_peak.w < rcols.disk_write.x, "mem_peak sits left of rollup disk_write")

	scene := new(hw_interface.Scene)
	defer {
		hw_interface.scene_destroy(scene)
		free(scene)
	}
	settings.open = true
	settings.draft = config_defaults()
	settings.texts[.Window] = "10"
	settings.texts[.Interval] = "5"
	defer {
		settings.open = false
		settings.texts[.Window] = ""
		settings.texts[.Interval] = ""
	}
	panel_compose_scene(scene, {m.panel_width, m.settings_height}, nil, .Popover, dark = false, now_s = 1.0, font_size = m.font_size)
	testing.expect(t, !scene.overflow, "settings scene with disk writes checkbox must not overflow")
	found_cb := false
	for item in hw_interface.controls(scene) {
		if item.id == hw_interface.Id(Panel_Control_Id.Settings_Check_Disk_Write) {
			found_cb = true
			break
		}
	}
	testing.expect(t, found_cb, "settings scene must register Settings_Check_Disk_Write")
}

@(test)
panel_table_width_is_stable_with_or_without_scrollbar :: proc(t: ^testing.T) {
	list_bounds := hw_interface.Rect{8, 64, 709, 400}
	gutter := f32(18)

	// Without scrollbar: scroll_area_layout leaves viewport.w == list_bounds.w.
	without_bar := panel_stable_viewport(list_bounds, list_bounds, gutter)
	// With vertical scrollbar: scroll_area_layout shrinks viewport.w by gutter.
	with_bar_scroll := hw_interface.Rect{list_bounds.x, list_bounds.y, list_bounds.w - gutter, list_bounds.h}
	with_bar := panel_stable_viewport(list_bounds, with_bar_scroll, gutter)

	testing.expect_value(t, without_bar.w, with_bar.w)
	testing.expect_value(t, without_bar.w, list_bounds.w - gutter)
}

@(test)
panel_rollup_scroll_height_excludes_banner :: proc(t: ^testing.T) {
	m := panel_metrics_for(f32(FONT_SIZE_DEFAULT))
	rows: [3]Ui_Rollup_Row
	testing.expect_value(t, panel_measure_rollup_popover_height(rows[:], m), 6 * m.row_stride)
	testing.expect_value(t, panel_measure_rollup_popover_height(nil, m), 2 * m.row_stride)
}

@(test)
panel_large_font_height_fits_visible_screen :: proc(t: ^testing.T) {
	m := panel_metrics_for(f32(FONT_SIZE_MAX))
	limit := panel_popover_height_limit(600)
	testing.expect(t, limit < m.settings_height)
	testing.expect(t, limit < panel_popover_height_for_data_rows(50, m))
	testing.expect(t, limit + f32(PANEL_SCREEN_MARGIN + PANEL_ANCHOR_GAP) <= 600)
}

@(test)
panel_popover_height_grows_for_orphan_banner :: proc(t: ^testing.T) {
	m := panel_metrics_for(f32(FONT_SIZE_DEFAULT))
	base := panel_popover_height_for_data_rows(5, m)
	grown := panel_popover_height_for_data_rows(5, m, true)
	testing.expect_value(t, grown - base, m.orphan_banner_height + 4)
}

@(test)
panel_orphan_banner_renders_with_kill_frozen_button :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rows := panel_test_rows()
	orphans := Orphan_Stopped_Summary{count = 3, total_memory_bytes = u64(2.4e9), oldest_age_seconds = 4 * 3600 + 12 * 60}
	m := panel_metrics_for(f32(FONT_SIZE_DEFAULT))

	scene := new(hw_interface.Scene)
	defer {
		hw_interface.scene_destroy(scene)
		free(scene)
	}

	panel.scroll = hw_interface.scroll_area_init()
	panel_compose_scene(scene, {m.panel_width, panel_popover_height_for_rows(rows, m, true)}, rows, .Popover, dark = false, now_s = 1.0, font_size = m.font_size, orphans = orphans)
	testing.expect(t, !scene.overflow, "popover scene with orphans banner overflowed")
	has_kill := false
	for item in hw_interface.controls(scene) {
		if item.id == hw_interface.Id(Panel_Control_Id.Kill_Orphans) {
			has_kill = true
		}
	}
	testing.expect(t, has_kill, "orphans banner must register Kill Frozen button")

	// Settings modal registers the auto-reap checkbox.
	settings.open = true
	settings.draft = config_defaults()
	settings.texts[.Window] = "10"
	settings.texts[.Interval] = "5"
	defer {
		settings.open = false
		settings.texts[.Window] = ""
		settings.texts[.Interval] = ""
	}
	panel_compose_scene(scene, {m.panel_width, m.settings_height}, nil, .Popover, dark = false, now_s = 2.0, font_size = m.font_size)
	testing.expect(t, !scene.overflow, "settings scene with auto-reap checkbox overflowed")
	has_reap := false
	for item in hw_interface.controls(scene) {
		if item.id == hw_interface.Id(Panel_Control_Id.Settings_Check_Auto_Reap_Orphans) {
			has_reap = true
		}
	}
	testing.expect(t, has_reap, "settings scene must register Settings_Check_Auto_Reap_Orphans")
}
