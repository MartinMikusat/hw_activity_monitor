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
	has_font := false
	for item in hw_interface.controls(scene) {
		if item.id == hw_interface.Id(Panel_Control_Id.Settings_Save) {
			has_save = true
		}
		if item.id == hw_interface.Id(Panel_Control_Id.Settings_Theme_Light) {
			has_theme = true
		}
		if item.id == hw_interface.Id(Panel_Control_Id.Settings_Font_Down) {
			has_font = true
		}
	}
	testing.expect(t, has_save, "Settings Save button must be registered")
	testing.expect(t, has_theme, "Settings Theme segmented control must be registered")
	testing.expect(t, has_font, "Settings Font size control must be registered")
}

@(test)
panel_stat_rank_colors_highlight_top_four :: proc(t: ^testing.T) {
	for dark in ([2]bool{false, true}) {
		theme := panel_theme_for(dark)
		for rank in ([2]int{0, 5}) {
			fg, _, has_bg := panel_stat_rank_colors(rank, theme)
			testing.expect_value(t, fg, theme.ink)
			testing.expect_value(t, has_bg, false)
		}

		fg1, bg1, has_bg1 := panel_stat_rank_colors(1, theme)
		testing.expect(t, has_bg1, "rank 1 must have highlight background")
		testing.expect(t, fg1 != theme.ink, "rank 1 must use distinct foreground color")
		testing.expect(t, bg1.a > 0 && bg1.a < 0.3, "rank 1 background must be a subtle tint")

		for rank in ([3]int{2, 3, 4}) {
			fg, bg, has_bg := panel_stat_rank_colors(rank, theme)
			testing.expect(t, has_bg, "ranks 2..4 must have highlight background")
			testing.expect(t, fg != theme.ink && fg != fg1, "ranks 2..4 must use orange foreground distinct from ink and rank 1")
			testing.expect(t, bg.a > 0 && bg.a < 0.3, "ranks 2..4 background must be a subtle tint")
		}
	}
}
