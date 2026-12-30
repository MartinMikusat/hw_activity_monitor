// The panel surface: hw_interface layout and components rendered into
// the panel's CAMetalLayer at native backing scale.
//
// All layout dimensions, typography, button sizes, and theme radii/borders are
// computed as functions of the configured font size (default 10 pt) so resizing
// stays razor-sharp with no fractional texture scaling.

package activity_monitor

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"
import text_input "hw_interface:text_input"
import "hw_interface:."
import QC "vendor:darwin/QuartzCore"
import MTL "vendor:darwin/Metal"

// Reference dimensions at the default 10 pt font size (used for initial window
// creation and tests; live layout always derives from Panel_Metrics).
PANEL_WIDTH :: 725
PANEL_MIN_HEIGHT :: 150
PANEL_MAX_HEIGHT :: 544
PANEL_PROCESS_RANK_CHARS :: 6

// Maximized dashboard constants.
PANEL_CHART_MIN_ROWS :: 4
PANEL_MAXIMIZED_MARGIN :: f64(16)

// Downsampling caps so sparklines and maximized charts never approach hw_interface.MAX_DRAWS (1536).
PANEL_SPARK_MAX_POINTS :: 20
PANEL_CHART_MAX_POINTS :: 32

// Display limits shared with ui.odin.
UI_GROUP_LIMIT :: 10
UI_GROUP_MIN_PERCENT :: 0.5
UI_GROUP_MEMORY_MIN_MB :: 1024
UI_GROUP_DISK_WRITE_MIN_KBS :: 100
UI_PROCESS_LIMIT_PER_GROUP :: 4
UI_PROCESS_MIN_PERCENT :: 1.0
UI_PROCESS_MEMORY_MIN_MB :: 512
UI_PROCESS_DISK_WRITE_MIN_KBS :: 100

// Panel_Metrics derives every layout and typography measurement from font_size
// so changing the font size rescales the entire UI cleanly in integer points.
Panel_Metrics :: struct {
	font_size:        f32,
	font_header:      f32,
	font_label:       f32,
	font_settings:    f32,
	unit:             f32,
	panel_width:      f32,
	min_height:       f32,
	max_height:       f32,
	header_height:    f32,
	labels_height:    f32,
	row_height:       f32,
	row_stride:       f32,
	row_gap:          f32,
	pad_x:            f32,
	pad_y:            f32,
	rank_w:           f32,
	process_rank_w:   f32,
	cpu_w:               f32,
	gpu_w:               f32,
	memory_w:            f32,
	disk_write_w:        f32,
	window_cpu_w:        f32,
	spark_w:             f32,
	window_memory_w:     f32,
	rollup_cpu_time_w:   f32,
	rollup_cpu_avg_w:    f32,
	rollup_cpu_peak_w:   f32,
	rollup_mem_avg_w:    f32,
	rollup_mem_peak_w:   f32,
	rollup_disk_write_w: f32,
	range_seg_w:       f32,
	chart_axis_h:     f32,
	chart_gap:        f32,
	chart_label_w:    f32,
	block_pad:        f32,
	block_gap:        f32,
	btn_h:            f32,
	settings_pad_x:   f32,
	settings_field_w: f32,
	settings_field_h: f32,
	settings_seg_w:   f32,
	settings_seg_h:   f32,
	settings_check_h: f32,
	settings_btn_h:   f32,
	settings_height:  f32,
	orphan_banner_height: f32,
}

panel_metrics_for :: proc(font_size: f32) -> Panel_Metrics {
	fs := clamp(font_size, f32(FONT_SIZE_MIN), f32(FONT_SIZE_MAX))
	u := fs / f32(FONT_SIZE_DEFAULT)
	row_h := math.round(20 * u)
	header_h := math.round(36 * u)
	field_h := math.round(26 * u)
	seg_h := math.round(28 * u)
	check_h := math.round(22 * u)
	btn_h := math.round(26 * u)
	row_sp := math.round(8 * u)
	sec_sp := math.round(12 * u)
	check_sp := math.round(3 * u)
	pad_v := math.round(12 * u)
	// Exact height for all settings rows + footer + shadow depth.
	settings_h := header_h + pad_v +
		field_h + row_sp +
		field_h + sec_sp +
		seg_h + row_sp +
		seg_h + row_sp +
		btn_h + sec_sp +
		math.round(18 * u) + math.round(4 * u) +
		6 * check_h + 5 * check_sp +
		check_h + check_sp + math.round(18 * u) + math.round(4 * u) + check_h +
		sec_sp + btn_h + pad_v + max(2, math.round(2.5 * u))

	return {
		font_size        = fs,
		font_header      = max(9, math.round(fs * 1.15)),
		font_label       = max(8, math.round(fs * 0.92)),
		font_settings    = max(9, math.round(fs * 1.10)),
		unit             = u,
		panel_width      = math.round(f32(PANEL_WIDTH) * u),
		min_height       = math.round(f32(PANEL_MIN_HEIGHT) * u),
		max_height       = math.round(f32(PANEL_MAX_HEIGHT) * u),
		header_height    = header_h,
		labels_height    = math.round(20 * u),
		row_height       = row_h,
		row_stride       = row_h + 2,
		row_gap          = max(3, math.round(5 * u)),
		pad_x            = max(6, math.round(8 * u)),
		pad_y            = max(4, math.round(6 * u)),
		rank_w           = math.round(20 * u),
		process_rank_w   = math.round(30 * u),
		cpu_w               = math.round(38 * u),
		gpu_w               = math.round(38 * u),
		memory_w            = math.round(54 * u),
		disk_write_w        = math.round(60 * u),
		window_cpu_w        = math.round(40 * u),
		spark_w             = math.round(52 * u),
		window_memory_w     = math.round(62 * u),
		rollup_cpu_time_w   = math.round(58 * u),
		rollup_cpu_avg_w    = math.round(50 * u),
		rollup_cpu_peak_w   = math.round(54 * u),
		rollup_mem_avg_w    = math.round(60 * u),
		rollup_mem_peak_w   = math.round(64 * u),
		rollup_disk_write_w = math.round(58 * u),
		range_seg_w       = math.round(92 * u),
		chart_axis_h      = math.round(15 * u),
		chart_gap        = math.round(8 * u),
		chart_label_w    = math.round(156 * u),
		block_pad        = math.round(6 * u),
		block_gap        = math.round(6 * u),
		btn_h            = math.round(24 * u),
		settings_pad_x   = math.round(14 * u),
		settings_field_w = math.round(86 * u),
		settings_field_h = field_h,
		settings_seg_w   = math.round(210 * u),
		settings_seg_h   = seg_h,
		settings_check_h = check_h,
		settings_btn_h   = btn_h,
		settings_height  = settings_h,
		orphan_banner_height = math.round(28 * u),
	}
}

panel_font_size :: proc() -> f32 {
	raw := FONT_SIZE_DEFAULT
	if settings.open {
		raw = settings.draft.font_size
	} else if ui_state.snapshot != nil {
		raw = ui_state.snapshot.config.font_size
	}
	if raw <= 0 {
		return f32(FONT_SIZE_DEFAULT)
	}
	return f32(clamp(raw, FONT_SIZE_MIN, FONT_SIZE_MAX))
}

panel_metrics :: proc() -> Panel_Metrics {
	return panel_metrics_for(panel_font_size())
}

Panel_Control_Id :: enum u64 {
	None = 0,
	Copy,
	Sort,
	Dock,
	Maximize,
	Restore,
	Range_Group,
	Range_Live,
	Range_8h,
	Settings,
	Kill_Orphans,
	List_Viewport,
	List_Scroll_H,
	List_Scroll_V,
	Settings_Window,
	Settings_Interval,
	Settings_Theme_Group,
	Settings_Theme_System,
	Settings_Theme_Light,
	Settings_Theme_Dark,
	Settings_Order_Group,
	Settings_Order_Live,
	Settings_Order_Stable,
	Settings_Font_Down,
	Settings_Font_Reset,
	Settings_Font_Up,
	Settings_Check_Cpu,
	Settings_Check_Gpu,
	Settings_Check_Memory,
	Settings_Check_Disk_Write,
	Settings_Check_Window_Cpu,
	Settings_Check_Window_Memory,
	Settings_Check_Auto_Reap_Orphans,
	Settings_Cancel,
	Settings_Save,
}

LIST_SCROLL_IDS :: hw_interface.Scroll_Area_Ids{
	viewport   = hw_interface.Id(Panel_Control_Id.List_Viewport),
	horizontal = hw_interface.Id(Panel_Control_Id.List_Scroll_H),
	vertical   = hw_interface.Id(Panel_Control_Id.List_Scroll_V),
}

Panel_Mode :: enum {
	Popover,
	Maximized,
}

Panel_Range :: enum {
	Live,
	Hours_8,
}

panel_mode: Panel_Mode = .Popover
panel_range: Panel_Range = .Live
panel_range_motion: hw_interface.Segment_Motion

Panel_Layout :: enum {
	Popover,
	Settings,
	Maximized,
}

panel_sized_for: Panel_Layout = .Popover
panel_sized_font: f32 = f32(FONT_SIZE_DEFAULT)
panel_sized_range: Panel_Range = .Live

Panel :: struct {
	window:         ^AK.Panel,
	view:           ^AK.View,
	layer:          ^QC.MetalLayer,
	device:         ^MTL.Device,
	queue:          ^MTL.CommandQueue,
	scene:          hw_interface.Scene,
	renderer:       hw_interface.Renderer,
	scroll:         hw_interface.Scroll_Area,
	width:          f32,
	height:         f32,
	header_bar:     hw_interface.Rect,
	draw_dirty:     bool,
	drawing:        bool,
	draw_scheduled: bool,
}

panel: Panel

// Pure column geometry for one row/labels strip so labels and values always
// align and panel_test.odin can verify them without a window.
Panel_Columns :: struct {
	rank:          hw_interface.Rect,
	name:          hw_interface.Rect,
	cpu:           hw_interface.Rect,
	gpu:           hw_interface.Rect,
	memory:        hw_interface.Rect,
	disk_write:    hw_interface.Rect,
	window_cpu:    hw_interface.Rect,
	spark:         hw_interface.Rect,
	window_memory: hw_interface.Rect,
}

// Pure column geometry for one 8-hour rollup row/labels strip.
Panel_Rollup_Columns :: struct {
	rank:       hw_interface.Rect,
	name:       hw_interface.Rect,
	cpu_time:   hw_interface.Rect,
	cpu_avg:    hw_interface.Rect,
	cpu_peak:   hw_interface.Rect,
	mem_avg:    hw_interface.Rect,
	mem_peak:   hw_interface.Rect,
	disk_write: hw_interface.Rect,
}

// Pure maximized block geometry for one group card.
Panel_Block_Layout :: struct {
	card:       hw_interface.Rect,
	rows_col:   hw_interface.Rect,
	labels_col: hw_interface.Rect,
	label_cpu:  hw_interface.Rect,
	label_mem:  hw_interface.Rect,
	label_axis: hw_interface.Rect,
	chart_col:  hw_interface.Rect,
	chart_body: hw_interface.Rect,
	chart_axis: hw_interface.Rect,
	block_rows: int,
}

panel_process_rank_text :: proc(rank: int) -> string {
	if rank <= 0 {
		return ""
	}
	return fmt.tprintf("    %d", rank)
}

// --------------------------------------------------------------- setup

panel_setup_renderer :: proc(layer: ^QC.MetalLayer, device: ^MTL.Device, queue: ^MTL.CommandQueue) -> bool {
	if layer == nil || device == nil || queue == nil {
		return false
	}
	m := panel_metrics()
	panel.layer = layer
	panel.device = device
	panel.queue = queue
	panel.width = m.panel_width
	panel.height = m.min_height
	panel.scene.theme = panel_theme_for(panel_is_dark(), m.font_size)
	panel.scroll = hw_interface.scroll_area_init()

	if !hw_interface.renderer_init(&panel.renderer, device, .BGRA8Unorm, UI_METALLIB) {
		fmt.eprintln("[panel] neo renderer_init failed")
		return false
	}
	panel_sync_layer(panel.width, panel.height)
	return true
}

panel_rows :: proc() -> []Ui_Row {
	if ui_state.snapshot == nil {
		return nil
	}
	return ui_state.snapshot.rows
}

panel_rollup_rows :: proc() -> []Ui_Rollup_Row {
	if ui_state.snapshot == nil {
		return nil
	}
	return ui_state.snapshot.rollup_rows
}

panel_rollup_header :: proc() -> string {
	if ui_state.snapshot == nil {
		return ""
	}
	return ui_state.snapshot.rollup_header
}

panel_stats :: proc() -> Stat_Selection {
	if ui_state.snapshot == nil {
		return {cpu = true, memory = true, disk_write = true, window_cpu = true, window_memory = true}
	}
	return config_stat_selection(ui_state.snapshot.config)
}

panel_name_chars :: proc(stats: Stat_Selection) -> int {
	m := panel_metrics_for(f32(FONT_SIZE_DEFAULT))
	fixed := m.rank_w
	columns := 0
	if stats.cpu {
		fixed += m.cpu_w
		columns += 1
	}
	if stats.gpu {
		fixed += m.gpu_w
		columns += 1
	}
	if stats.memory {
		fixed += m.memory_w
		columns += 1
	}
	if stats.disk_write {
		fixed += m.disk_write_w
		columns += 1
	}
	if stats.window_cpu {
		fixed += m.window_cpu_w + m.spark_w
		columns += 2
	}
	if stats.window_memory {
		fixed += m.window_memory_w
		columns += 1
	}
	gaps := f32(columns + 1) * m.row_gap
	// Reserve padding, shadow depth, and scrollbar gutter so elided names never
	// collide with the stat columns.
	usable := m.panel_width - m.pad_x * 2 - hw_interface.SCROLL_GUTTER - 12 - 3 - fixed - gaps
	return max(12, int(usable / (m.font_size * 0.5)) - 1)
}

// --------------------------------------------------------------- pure layout

panel_chart_column_width :: proc(content_width: f32) -> f32 {
	return max(120, content_width / 3)
}

panel_block_rows :: proc(row_count: int) -> int {
	return max(PANEL_CHART_MIN_ROWS, row_count)
}

panel_compute_columns :: proc(bounds: hw_interface.Rect, stats: Stat_Selection, show_spark: bool, m: Panel_Metrics) -> Panel_Columns {
	cols: Panel_Columns
	right := bounds.x + bounds.w
	if stats.window_memory {
		right -= m.window_memory_w
		cols.window_memory = {right, bounds.y, m.window_memory_w, bounds.h}
		right -= m.row_gap
	}
	if stats.window_cpu {
		if show_spark {
			right -= m.spark_w
			cols.spark = {right, bounds.y, m.spark_w, bounds.h}
			right -= m.row_gap
		}
		right -= m.window_cpu_w
		cols.window_cpu = {right, bounds.y, m.window_cpu_w, bounds.h}
		right -= m.row_gap
	}
	if stats.disk_write {
		right -= m.disk_write_w
		cols.disk_write = {right, bounds.y, m.disk_write_w, bounds.h}
		right -= m.row_gap
	}
	if stats.memory {
		right -= m.memory_w
		cols.memory = {right, bounds.y, m.memory_w, bounds.h}
		right -= m.row_gap
	}
	if stats.gpu {
		right -= m.gpu_w
		cols.gpu = {right, bounds.y, m.gpu_w, bounds.h}
		right -= m.row_gap
	}
	if stats.cpu {
		right -= m.cpu_w
		cols.cpu = {right, bounds.y, m.cpu_w, bounds.h}
		right -= m.row_gap
	}

	cols.rank = {bounds.x, bounds.y, m.rank_w, bounds.h}
	name_x := cols.rank.x + cols.rank.w + m.row_gap
	cols.name = {name_x, bounds.y, max(24, right - name_x), bounds.h}
	return cols
}

panel_compute_rollup_columns :: proc(bounds: hw_interface.Rect, m: Panel_Metrics) -> Panel_Rollup_Columns {
	cols: Panel_Rollup_Columns
	right := bounds.x + bounds.w

	right -= m.rollup_disk_write_w
	cols.disk_write = {right, bounds.y, m.rollup_disk_write_w, bounds.h}
	right -= m.row_gap

	right -= m.rollup_mem_peak_w
	cols.mem_peak = {right, bounds.y, m.rollup_mem_peak_w, bounds.h}
	right -= m.row_gap

	right -= m.rollup_mem_avg_w
	cols.mem_avg = {right, bounds.y, m.rollup_mem_avg_w, bounds.h}
	right -= m.row_gap

	right -= m.rollup_cpu_peak_w
	cols.cpu_peak = {right, bounds.y, m.rollup_cpu_peak_w, bounds.h}
	right -= m.row_gap

	right -= m.rollup_cpu_avg_w
	cols.cpu_avg = {right, bounds.y, m.rollup_cpu_avg_w, bounds.h}
	right -= m.row_gap

	right -= m.rollup_cpu_time_w
	cols.cpu_time = {right, bounds.y, m.rollup_cpu_time_w, bounds.h}
	right -= m.row_gap

	cols.rank = {bounds.x, bounds.y, m.rank_w, bounds.h}
	name_x := cols.rank.x + cols.rank.w + m.row_gap
	cols.name = {name_x, bounds.y, max(24, right - name_x), bounds.h}
	return cols
}

panel_compute_block_layout :: proc(x, y, width: f32, row_count: int, m: Panel_Metrics) -> Panel_Block_Layout {
	block_rows := panel_block_rows(row_count)
	inner_height := f32(block_rows) * m.row_height
	card_height := inner_height + m.block_pad * 2
	inner_x := x + m.block_pad
	inner_y := y + m.block_pad
	inner_w := max(1, width - m.block_pad * 2)

	chart_w := panel_chart_column_width(inner_w)
	label_w := m.chart_label_w
	rows_w := max(120, inner_w - chart_w - label_w - m.chart_gap * 2)

	rows_col := hw_interface.Rect{inner_x, inner_y, rows_w, inner_height}
	labels_col := hw_interface.Rect{rows_col.x + rows_col.w + m.chart_gap, inner_y, label_w, inner_height}
	chart_col := hw_interface.Rect{labels_col.x + labels_col.w + m.chart_gap, inner_y, chart_w, inner_height}

	body_h := max(4, inner_height - m.chart_axis_h)
	half_h := body_h / 2

	return {
		card       = {x, y, width, card_height},
		rows_col   = rows_col,
		labels_col = labels_col,
		label_cpu  = {labels_col.x, inner_y, label_w, half_h},
		label_mem  = {labels_col.x, inner_y + half_h, label_w, half_h},
		label_axis = {labels_col.x, inner_y + body_h, label_w, m.chart_axis_h},
		chart_col  = chart_col,
		chart_body = {chart_col.x, inner_y, chart_w, body_h},
		chart_axis = {chart_col.x, inner_y + body_h, chart_w, m.chart_axis_h},
		block_rows = block_rows,
	}
}

panel_window_text :: proc(seconds: f64) -> string {
	switch {
	case seconds >= 3600:
		return fmt.tprintf("%.0fh", seconds / 3600)
	case seconds >= 60:
		return fmt.tprintf("%.0fm", seconds / 60)
	case:
		return fmt.tprintf("%.0fs", seconds)
	}
}

panel_window_seconds :: proc() -> f64 {
	if ui_state.snapshot != nil {
		return ui_state.snapshot.config.window_seconds
	}
	return 600
}

// --------------------------------------------------------------- sizing

panel_current_layout :: proc() -> Panel_Layout {
	switch {
	case panel_mode == .Maximized:
		return .Maximized
	case settings.open:
		return .Settings
	}
	return .Popover
}

// panel_target_popover_height decides the popover height for the current row
// count. When already visible in popover mode at the same font size, it only
// grows (never shrinks) so startup or newly busy processes expand the panel to
// full height without jittering as transient rows come and go.
panel_target_popover_height :: proc(
	needed_height: f32,
	current_height: f32,
	visible: bool,
	same_layout: bool,
	same_font: bool,
) -> (height: f32, should_resize: bool) {
	if !visible || !same_layout || !same_font {
		return needed_height, true
	}
	if needed_height > current_height + 0.5 {
		return needed_height, true
	}
	return current_height, false
}

panel_sync_size :: proc(force := false) {
	layout := panel_current_layout()
	m := panel_metrics()
	same_layout := layout == panel_sized_for && panel_range == panel_sized_range
	same_font := abs(m.font_size - panel_sized_font) < 0.01

	switch layout {
	case .Maximized:
		if !force && panel_window.visible && same_layout && same_font {
			return
		}
		panel_sized_for = layout
		panel_sized_font = m.font_size
		panel_sized_range = panel_range
		panel_set_size(panel_maximized_width(), panel_maximized_height())
	case .Settings:
		if !force && panel_window.visible && same_layout && same_font {
			return
		}
		panel_sized_for = layout
		panel_sized_font = m.font_size
		panel_sized_range = panel_range
		panel_set_size(m.panel_width, m.settings_height)
	case .Popover:
		needed := panel_popover_height(m)
		target_h, should_resize := panel_target_popover_height(
			needed,
			panel.height,
			panel_window.visible && !force,
			same_layout,
			same_font,
		)
		if !should_resize {
			return
		}
		panel_sized_for = layout
		panel_sized_font = m.font_size
		panel_sized_range = panel_range
		panel_set_size(m.panel_width, target_h)
	}
}

panel_content_changed :: proc() {
	panel_sync_size()
	panel_draw()
	panel_check_geometry("content_changed")
}

panel_screen_visible_frame :: proc() -> NS.Rect {
	screen := AK.Screen.mainScreen()
	if screen == nil {
		return panel_ns(0, 0, 1440, 900)
	}
	return screen->visibleFrame()
}

panel_maximized_width :: proc() -> f32 {
	frame := panel_screen_visible_frame()
	return f32(f64(frame.size.width) - PANEL_MAXIMIZED_MARGIN * 2)
}

panel_maximized_height :: proc() -> f32 {
	frame := panel_screen_visible_frame()
	return f32(f64(frame.size.height) - PANEL_MAXIMIZED_MARGIN * 2)
}

panel_popover_height_for_data_rows :: proc(data_rows: int, m: Panel_Metrics, has_orphans := false) -> f32 {
	rows := data_rows == 0 ? 1 : data_rows
	chrome := m.header_height + m.labels_height + m.pad_y * 2 + 12 + (m.orphan_banner_height + 4 if has_orphans else 0)
	return clamp(
		chrome + f32(rows) * m.row_stride,
		m.min_height,
		m.max_height,
	)
}

panel_popover_height_for_rows :: proc(rows: []Ui_Row, m: Panel_Metrics, has_orphans := false) -> f32 {
	data_rows := 0
	for row in rows {
		if row.kind != .Header {
			data_rows += 1
		}
	}
	return panel_popover_height_for_data_rows(data_rows, m, has_orphans)
}

panel_popover_height :: proc(m: Panel_Metrics) -> f32 {
	data_rows := 0
	if panel_range == .Hours_8 {
		data_rows = len(panel_rollup_rows()) * 2
	} else {
		rows := panel_rows()
		for row in rows {
			if row.kind != .Header {
				data_rows += 1
			}
		}
	}
	return panel_popover_height_for_data_rows(data_rows, m, panel_orphaned_stopped().count > 0)
}

panel_settings_resized :: proc() {
	m := panel_metrics()
	panel_sized_for = .Settings
	panel_sized_font = m.font_size
	panel_set_size(m.panel_width, m.settings_height)
	panel_draw()
}

panel_begin_mode_switch :: proc(mode: Panel_Mode) {
	if panel_mode == mode {
		return
	}
	panel_mode = mode
	panel.scroll = hw_interface.scroll_area_init()
	panel_content_changed()
	panel_window_position()
	panel_mark_dirty()
}

panel_set_size :: proc(width, height: f32) {
	assert(width > 0 && height > 0)
	if panel.width == width && panel.height == height {
		return
	}
	panel.width = width
	panel.height = height
	panel_window_set_frame(width, height)
}

panel_sync_layer :: proc(width, height: f32) {
	if panel.layer == nil {
		return
	}
	scale := f32(1)
	if panel.window != nil {
		scale = f32(panel.window->backingScaleFactor())
	}
	panel.layer->setContentsScale(NS.Float(scale))
	panel.layer->setFrame({{0, 0}, {NS.Float(width), NS.Float(height)}})
	panel.layer->setDrawableSize({NS.Float(width * scale), NS.Float(height * scale)})
}

panel_mark_dirty :: proc() {
	if panel.drawing {
		panel.draw_dirty = true
		return
	}
	if panel.draw_scheduled {
		return
	}
	panel.draw_scheduled = true
	dispatch_async_f(&_dispatch_main_q, nil, panel_draw_deferred_c)
}

panel_draw_deferred_c :: proc "c" (data: rawptr) {
	context = runtime.default_context()
	panel.draw_scheduled = false
	if !panel_window.visible {
		return
	}
	panel_draw()
}

// --------------------------------------------------------------- geometry check

Panel_Geometry :: struct {
	valid:           bool,
	tag:             string,
	height:          f32,
	window_height:   f32,
	drawable_height: f32,
}

panel_geometry_last: Panel_Geometry

panel_check_geometry :: proc(tag: string) {
	window_height: f32
	scale := f32(1)
	if panel.window != nil {
		frame := panel.window->frame()
		window_height = f32(frame.size.height)
		scale = f32(panel.window->backingScaleFactor())
	}
	drawable_height: f32
	if panel.layer != nil {
		size := panel.layer->drawableSize()
		drawable_height = f32(size.height)
	}
	window_mismatch := abs(window_height - panel.height) > 0.5
	drawable_mismatch := abs(drawable_height - panel.height * scale) > 1
	if !window_mismatch && !drawable_mismatch {
		panel_geometry_last = {valid = true, tag = tag, height = panel.height}
		return
	}
	if panel_geometry_last.valid &&
	   panel_geometry_last.tag == tag &&
	   panel_geometry_last.height == panel.height &&
	   panel_geometry_last.window_height == window_height &&
	   panel_geometry_last.drawable_height == drawable_height {
		return
	}
	panel_geometry_last = {
		valid           = true,
		tag             = tag,
		height          = panel.height,
		window_height   = window_height,
		drawable_height = drawable_height,
	}
	log_event(monitor.log, "panel_geometry", fmt.tprintf(
		"\"tag\":%s,\"panel_height\":%.0f,\"window_height\":%.0f,\"drawable_height\":%.0f,\"visible\":%v,\"settings\":%v",
		log_string(tag),
		panel.height,
		window_height,
		drawable_height,
		panel_window.visible,
		settings.open,
	))
}

// --------------------------------------------------------------- input routing

panel_point_in_header_drag_area :: proc(point: hw_interface.Point) -> bool {
	if !hw_interface.contains(panel.header_bar, point) {
		return false
	}
	for item in hw_interface.controls(&panel.scene) {
		if hw_interface.contains(item.bounds, point) {
			return false
		}
	}
	return true
}

panel_handle_scroll :: proc(point, delta: hw_interface.Point) {
	if settings.open {
		return
	}
	viewport_clip := hw_interface.Rect{0, 0, panel.width, panel.height}
	_ = hw_interface.scroll_area_wheel(&panel.scroll, viewport_clip, point, delta)
	panel_mark_dirty()
}

panel_handle_neo_event :: proc(event: hw_interface.Event, window_blurred := false) {
	if !panel_window.visible {
		return
	}
	now := panel_now_s()
	if event.kind == .Key_Down && !settings.open {
		if hw_interface.scroll_area_key(&panel.scene, &panel.scroll, LIST_SCROLL_IDS, event.key) {
			panel_mark_dirty()
			return
		}
	}
	activated := hw_interface.handle_event(&panel.scene, event, now_s = now, window_blurred = window_blurred)
	if change := hw_interface.slider_change(&panel.scene); change.id != 0 {
		_ = hw_interface.scroll_area_change(&panel.scroll, LIST_SCROLL_IDS, change.id, change.value)
	}
	if activated != 0 {
		panel_activate_control(activated)
	}
	panel_mark_dirty()
}

panel_set_range :: proc(range: Panel_Range) {
	if panel_range == range {
		return
	}
	panel_range = range
	panel.scroll = hw_interface.scroll_area_init()
	panel_content_changed()
}

panel_activate_control :: proc(id: hw_interface.Id) {
	if settings_activate(id) {
		return
	}
	#partial switch Panel_Control_Id(id) {
	case .Copy:
		ui_copy_diagnostics()
	case .Sort:
		ui_sort_now()
		panel_mark_dirty()
	case .Dock:
		panel_toggle_docked()
	case .Maximize:
		panel_begin_mode_switch(.Maximized)
	case .Restore:
		panel_begin_mode_switch(.Popover)
	case .Range_Live:
		panel_set_range(.Live)
	case .Range_8h:
		panel_set_range(.Hours_8)
	case .Settings:
		settings_open()
	case .Kill_Orphans:
		monitor_request_reap_orphaned_stopped()
	}
}

// --------------------------------------------------------------- drawing

panel_draw :: proc(force := false) {
	if !panel_window.visible && !force {
		return
	}
	if panel.layer == nil || panel.queue == nil {
		return
	}
	_ = NS.scoped_autoreleasepool()
	defer free_all(context.temp_allocator)
	panel.drawing = true
	defer panel.drawing = false

	panel_sync_layer(panel.width, panel.height)
	scale := f32(1)
	if panel.window != nil {
		scale = f32(panel.window->backingScaleFactor())
	}
	drawable := panel.layer->nextDrawable()
	if drawable == nil {
		return
	}

	rows := panel_rows()
	now := panel_now_s()
	panel_compose_scene(
		&panel.scene,
		{panel.width, panel.height},
		rows,
		panel_mode,
		panel_is_dark(),
		now,
		panel_font_size(),
		panel_rollup_rows(),
		panel_rollup_header(),
		panel_range,
	)

	command_buffer := panel.queue->commandBuffer()
	if command_buffer == nil {
		return
	}
	pass := MTL.RenderPassDescriptor.renderPassDescriptor()
	color_attachment := pass->colorAttachments()->object(0)
	color_attachment->setTexture(drawable->texture())
	color_attachment->setLoadAction(.Clear)
	color_attachment->setStoreAction(.Store)
	color_attachment->setClearColor({0, 0, 0, 0})

	encoder := command_buffer->renderCommandEncoderWithDescriptor(pass)
	if encoder == nil {
		return
	}
	drawable_size := panel.layer->drawableSize()
	target_px := [2]uint{max(1, uint(math.round(f64(drawable_size.width)))), max(1, uint(math.round(f64(drawable_size.height))))}
	if !hw_interface.encode(&panel.renderer, &panel.scene, encoder, scale, target_pixels = target_px) {
		fmt.eprintln("[panel] neo encode failed (overflow=%v, draws=%d, items=%d)\n", panel.scene.overflow, panel.scene.draw_count, panel.scene.item_count)
	}
	encoder->endEncoding()
	command_buffer->presentDrawable(drawable)
	command_buffer->commit()
	panel.draw_dirty = false

	if hw_interface.animations_active(&panel.scene) {
		panel_window_wake_display_link()
	}
	panel_check_geometry("draw")
}

// panel_compose_scene builds one complete hw_interface.Scene frame at native points for
// the given font_size.
panel_compose_scene :: proc(
	scene: ^hw_interface.Scene,
	size: hw_interface.Point,
	rows: []Ui_Row,
	mode: Panel_Mode,
	dark: bool,
	now_s: f64,
	font_size: f32 = f32(FONT_SIZE_DEFAULT),
	rollup_rows: []Ui_Rollup_Row = nil,
	rollup_header: string = "",
	range: Panel_Range = .Live,
	orphans: Orphan_Stopped_Summary = {},
) {
	m := panel_metrics_for(font_size)
	scene.theme = panel_theme_for(dark, m.font_size)
	t := scene.theme
	hw_interface.begin_frame(scene, size, {0, 0, 0, 0}, animation_time_s = now_s)

	// Outer Swiss Grid frame: sharp 0-radius surface with 1px hairline border.
	card := hw_interface.Rect{0, 0, max(1, size.x), max(1, size.y)}
	hw_interface.panel(scene, card, t.canvas, raised = false)

	if settings.open && mode == .Popover {
		s_scope := hw_interface.dev_begin(scene, "panel.settings", "Settings view")
		panel_draw_settings_view(scene, card, m)
		hw_interface.dev_end(scene, s_scope)
	} else {
		effective_orphans := orphans
		if effective_orphans.count == 0 {
			effective_orphans = panel_orphaned_stopped()
		}
		panel_draw_monitor_view(scene, card, rows, mode, now_s, m, rollup_rows, rollup_header, range, effective_orphans)
	}

	_ = hw_interface.end_frame(scene)
}

panel_header_title :: proc(rows: []Ui_Row) -> string {
	for row in rows {
		if row.kind == .Header && row.name != "" {
			return row.name
		}
	}
	return "Activity Monitor"
}

// panel_button draws a flat Swiss Grid button face with crisp Host Grotesk label.
panel_button :: proc(
	scene: ^hw_interface.Scene,
	id: hw_interface.Id,
	bounds: hw_interface.Rect,
	title: string,
	fill: hw_interface.Color,
	font_size: f32,
	disabled := false,
	accent_bar := false,
	loc := #caller_location,
) {
	t := scene.theme
	if face, ok := hw_interface.button_face(scene, id, bounds, title, fill, disabled = disabled, loc = loc); ok {
		ink := t.disabled_ink if disabled else hw_interface.swiss_ink_for_fill(t, fill)
		caption := hw_interface.Rect{face.x + 4, face.y, max(1, face.w - 8), face.h}
		hw_interface.label(scene, caption, title, font_size, ink, hw_interface.control_label_weight(t), .Center, fit = true)
		if accent_bar && !disabled {
			bar_h := max(2, math.round(2 * (font_size / f32(FONT_SIZE_DEFAULT))))
			hw_interface.rounded_rect(scene, {bounds.x, bounds.y + bounds.h - bar_h, bounds.w, bar_h}, t.accent)
		}
	}
}

panel_theme_is_dark :: proc(t: hw_interface.Theme) -> bool {
	return t.canvas.r < 0.5
}

panel_rule_color :: proc(t: hw_interface.Theme, subtle := false) -> hw_interface.Color {
	base := hw_interface.swiss_rule_color(t)
	if panel_theme_is_dark(t) {
		return hw_interface.with_opacity(base, 0.30 if subtle else 0.55)
	}
	return hw_interface.with_opacity(base, 0.55) if subtle else base
}

panel_orphaned_stopped :: proc() -> Orphan_Stopped_Summary {
	if ui_state.snapshot != nil {
		return ui_state.snapshot.orphaned_stopped
	}
	return {}
}

panel_row_order :: proc() -> Row_Order {
	if settings.open {
		return settings.draft.row_order
	}
	if ui_state.snapshot != nil {
		return ui_state.snapshot.config.row_order
	}
	return .Live
}

panel_draw_header_bar :: proc(scene: ^hw_interface.Scene, card: hw_interface.Rect, title: string, mode: Panel_Mode, show_controls: bool, m: Panel_Metrics, range: Panel_Range = .Live) {
	hdr_span := hw_interface.dev_begin(scene, "panel.header", "Header bar")
	defer hw_interface.dev_end(scene, hdr_span)
	t := scene.theme
	border := hw_interface.theme_border(t)
	bar := hw_interface.Rect{card.x + border, card.y + border, max(1, card.w - border * 2), max(1, m.header_height - border - 1)}
	panel.header_bar = bar

	hw_interface.rounded_rect(scene, bar, t.canvas)
	hw_interface.swiss_rule_hairline(scene, card.x + border, card.y + m.header_height - 1, max(1, card.w - border * 2), panel_rule_color(t))

	btn_h := m.btn_h
	btn_y := bar.y + (bar.h - btn_h) / 2
	gap := max(4, math.round(5 * m.unit))
	right := bar.x + bar.w - m.pad_x
	btn_font := m.font_size

	if show_controls {
		ctrl_span := hw_interface.dev_begin(scene, "panel.header.controls", "Header controls")
		defer hw_interface.dev_end(scene, ctrl_span)
		if mode == .Popover {
			settings_w := math.round(62 * m.unit)
			right -= settings_w
			panel_button(scene, hw_interface.Id(Panel_Control_Id.Settings), {right, btn_y, settings_w, btn_h}, "Settings", t.paper, btn_font)
			right -= gap

			max_w := math.round(66 * m.unit)
			right -= max_w
			panel_button(scene, hw_interface.Id(Panel_Control_Id.Maximize), {right, btn_y, max_w, btn_h}, "Maximize", t.paper, btn_font)
			right -= gap
		} else {
			restore_w := math.round(62 * m.unit)
			right -= restore_w
			panel_button(scene, hw_interface.Id(Panel_Control_Id.Restore), {right, btn_y, restore_w, btn_h}, "Restore", t.paper, btn_font)
			right -= gap
		}

		dock_w := math.round(56 * m.unit)
		right -= dock_w
		dock_label := "Docked" if panel_docked else "Dock"
		dock_fill := t.inverted_fill if panel_docked else t.paper
		panel_button(scene, hw_interface.Id(Panel_Control_Id.Dock), {right, btn_y, dock_w, btn_h}, dock_label, dock_fill, btn_font, accent_bar = panel_docked)
		right -= gap

		sort_w := math.round(44 * m.unit)
		right -= sort_w
		sort_disabled := range == .Hours_8 || panel_row_order() == .Live
		panel_button(scene, hw_interface.Id(Panel_Control_Id.Sort), {right, btn_y, sort_w, btn_h}, "Sort", t.paper, btn_font, disabled = sort_disabled)
		right -= gap

		copy_w := math.round(46 * m.unit)
		right -= copy_w
		panel_button(scene, hw_interface.Id(Panel_Control_Id.Copy), {right, btn_y, copy_w, btn_h}, "Copy", t.paper, btn_font)
		right -= gap

		right -= m.range_seg_w
		range_options := [2]hw_interface.Segment{
			{id = hw_interface.Id(Panel_Control_Id.Range_Live), title = "Live"},
			{id = hw_interface.Id(Panel_Control_Id.Range_8h), title = "8h"},
		}
		selected_range := hw_interface.Id(Panel_Control_Id.Range_8h) if range == .Hours_8 else hw_interface.Id(Panel_Control_Id.Range_Live)
		hw_interface.segmented(
			scene,
			hw_interface.Id(Panel_Control_Id.Range_Group),
			{right, btn_y, m.range_seg_w, btn_h},
			range_options[:],
			selected_range,
			motion = &panel_range_motion,
			config = {title = "Range"},
		)
		right -= gap
	}

	title_rect := hw_interface.Rect{bar.x + m.pad_x, bar.y, max(40, right - (bar.x + m.pad_x)), bar.h}
	title_span := hw_interface.dev_begin(scene, "panel.header.title", "Header title")
	hw_interface.label(scene, title_rect, title, m.font_header, t.ink, .Bold, .Left, fit = true)
	hw_interface.dev_end(scene, title_span)
}

panel_draw_scrollbar_track :: proc(scene: ^hw_interface.Scene, bounds: hw_interface.Rect, state: hw_interface.Scrollbar_Draw_State, data: rawptr) {
	t := scene.theme
	fill := hw_interface.mix_color(t.canvas, t.track, 0.45)
	outline := panel_rule_color(t, subtle = true)
	hw_interface.rounded_rect(scene, bounds, fill, state.radius, outline, state.border)
}

panel_draw_scrollbar_thumb :: proc(scene: ^hw_interface.Scene, bounds: hw_interface.Rect, state: hw_interface.Scrollbar_Draw_State, data: rawptr) {
	t := scene.theme
	resting := hw_interface.mix_color(t.canvas, t.outline, 0.40)
	drag := max(state.press, f32(1) if state.dragging else f32(0))
	fill := hw_interface.mix_color(hw_interface.mix_color(resting, t.muted, 0.55 * state.hover), t.muted, 0.85 * drag)
	hw_interface.rounded_rect(scene, bounds, fill, state.radius)
}

// panel_stable_viewport reserves the vertical scrollbar gutter unconditionally
// so table headers, columns, and rows never shift horizontally when auto
// scrollbars appear or disappear as row counts change.
panel_stable_viewport :: proc(list_bounds, scroll_viewport: hw_interface.Rect, gutter: f32) -> hw_interface.Rect {
	stable_w := max(44, list_bounds.w - gutter) if list_bounds.w > gutter else list_bounds.w
	return {scroll_viewport.x, scroll_viewport.y, min(scroll_viewport.w, stable_w), scroll_viewport.h}
}

panel_draw_monitor_view :: proc(
	scene: ^hw_interface.Scene,
	card: hw_interface.Rect,
	rows: []Ui_Row,
	mode: Panel_Mode,
	now_s: f64,
	m: Panel_Metrics,
	rollup_rows: []Ui_Rollup_Row = nil,
	rollup_header: string = "",
	range: Panel_Range = .Live,
	orphans: Orphan_Stopped_Summary = {},
) {
	t := scene.theme
	stats := panel_stats()
	show_rollup := range == .Hours_8
	title := panel_header_title(rows)
	if show_rollup {
		if mode == .Popover {
			if len(rollup_rows) == 0 {
				title = "8h Overview"
			} else {
				active_count := 0
				for r in rollup_rows {
					if r.active {
						active_count += 1
					}
				}
				title = fmt.tprintf("8h · %d groups (%d active)", len(rollup_rows), active_count)
			}
		} else {
			title = rollup_header if rollup_header != "" else "8h Overview · no history yet"
		}
	}
	panel_draw_header_bar(scene, card, title, mode, show_controls = true, m = m, range = range)

	has_orphans := orphans.count > 0
	if has_orphans {
		banner_y := card.y + m.header_height + 4
		banner_span := hw_interface.dev_begin(scene, "panel.orphans", "Frozen orphans banner")
		banner := hw_interface.Rect{card.x + m.pad_x, banner_y, max(44, card.w - m.pad_x * 2), m.orphan_banner_height}
		fill := hw_interface.mix_color(t.canvas, t.invalid, 0.14)
		hw_interface.rounded_rect(scene, banner, fill, 0, panel_rule_color(t), 1)
		hw_interface.rounded_rect(scene, {banner.x, banner.y, 3, banner.h}, t.invalid)
		btn_w := math.round(104 * m.unit)
		btn_h := min(m.btn_h, max(1, banner.h - math.round(4 * m.unit)))
		btn_x := banner.x + banner.w - btn_w - math.round(6 * m.unit)
		btn_y := banner.y + (banner.h - btn_h) / 2
		label_rect := hw_interface.Rect{banner.x + math.round(10 * m.unit), banner.y, max(40, btn_x - banner.x - math.round(10 * m.unit) - math.round(8 * m.unit)), banner.h}
		hw_interface.label(scene, label_rect, fmt.tprintf("Frozen orphans: %d · %s · oldest %s", orphans.count, format_bytes(orphans.total_memory_bytes), format_duration_short(f64(orphans.oldest_age_seconds))), m.font_size, t.ink, .Mono, .Left, fit = true)
		panel_button(scene, hw_interface.Id(Panel_Control_Id.Kill_Orphans), {btn_x, btn_y, btn_w, btn_h}, "Kill Frozen", t.invalid, m.font_size)
		hw_interface.dev_end(scene, banner_span)
	}

	labels_y := card.y + m.header_height + 4 + (m.orphan_banner_height + 4 if has_orphans else 0)
	list_bounds := hw_interface.Rect{
		card.x + m.pad_x,
		labels_y + m.labels_height + 4,
		max(44, card.w - m.pad_x * 2),
		max(44, card.y + card.h - (labels_y + m.labels_height + 4) - m.pad_y),
	}

	content_height: f32
	if show_rollup {
		content_height = panel_measure_rollup_height(rollup_rows, m) if mode == .Maximized else panel_measure_rollup_popover_height(rollup_rows, m, has_orphans)
	} else {
		content_height = panel_measure_list_height(rows, mode, m)
	}
	// Width 0 disables horizontal scrolling so a vertical scrollbar never triggers a horizontal one.
	hw_interface.scroll_area_layout(scene, &panel.scroll, list_bounds, {0, content_height}, scrollbars = .Auto)
	table_viewport := panel_stable_viewport(list_bounds, panel.scroll.viewport, hw_interface.scroll_gutter(t))

	labels_strip := hw_interface.Rect{table_viewport.x, labels_y, table_viewport.w, m.labels_height}
	cols_span := hw_interface.dev_begin(scene, "panel.columns", "Column headers")
	hw_interface.rounded_rect(scene, labels_strip, t.track)
	hw_interface.swiss_rule_hairline(scene, labels_strip.x, labels_strip.y + labels_strip.h - 1, labels_strip.w, panel_rule_color(t))
	if show_rollup && mode == .Maximized {
		sample_block := panel_compute_block_layout(labels_strip.x, labels_strip.y, labels_strip.w, PANEL_CHART_MIN_ROWS, m)
		row_labels_rect := panel_row_content_rect({sample_block.rows_col.x, labels_strip.y, sample_block.rows_col.w, labels_strip.h})
		panel_draw_rollup_labels(scene, row_labels_rect, m)
		trend_lbl := hw_interface.swiss_upper_string(scene, "8h CPU / Memory timeline")
		hw_interface.label(scene, {sample_block.chart_col.x, labels_strip.y, sample_block.chart_col.w, labels_strip.h}, trend_lbl, m.font_label, t.muted, .Bold, .Center, tracking = 0.09)
	} else if show_rollup {
		inner_labels := panel_row_content_rect(labels_strip)
		panel_draw_rollup_labels(scene, inner_labels, m)
	} else if mode == .Maximized {
		sample_block := panel_compute_block_layout(labels_strip.x, labels_strip.y, labels_strip.w, PANEL_CHART_MIN_ROWS, m)
		row_labels_rect := panel_row_content_rect({sample_block.rows_col.x, labels_strip.y, sample_block.rows_col.w, labels_strip.h})
		panel_draw_stat_labels(scene, row_labels_rect, stats, show_spark = false, m = m)
		trend_lbl := hw_interface.swiss_upper_string(scene, "CPU / Memory trend")
		hw_interface.label(scene, {sample_block.chart_col.x, labels_strip.y, sample_block.chart_col.w, labels_strip.h}, trend_lbl, m.font_label, t.muted, .Bold, .Center, tracking = 0.09)
	} else {
		inner_labels := panel_row_content_rect(labels_strip)
		panel_draw_stat_labels(scene, inner_labels, stats, show_spark = true, m = m)
	}
	hw_interface.dev_end(scene, cols_span)

	scroll_appearance := hw_interface.Scroll_Area_Appearance{
		scrollbar = {
			draw_track = panel_draw_scrollbar_track,
			draw_thumb = panel_draw_scrollbar_thumb,
		},
	}
	hw_interface.scroll_area_surface(scene, &panel.scroll, LIST_SCROLL_IDS, "Process list", now_s = now_s, appearance = scroll_appearance)
	list_span := hw_interface.dev_begin(scene, "panel.list", "Process list")
	hw_interface.begin_clip(scene, table_viewport)
	if show_rollup && mode == .Maximized {
		panel_draw_rollup_blocks(scene, table_viewport, panel.scroll.offset.y, rollup_rows, m)
	} else if show_rollup {
		panel_draw_rollup_popover_rows(scene, table_viewport, panel.scroll.offset.y, rollup_rows, m)
	} else if mode == .Maximized {
		panel_draw_maximized_blocks(scene, table_viewport, panel.scroll.offset.y, rows, stats, m)
	} else {
		panel_draw_popover_rows(scene, table_viewport, panel.scroll.offset.y, rows, stats, m)
	}
	hw_interface.end_clip(scene)
	hw_interface.dev_end(scene, list_span)
}

panel_measure_rollup_popover_height :: proc(rows: []Ui_Rollup_Row, m: Panel_Metrics, has_orphans := false) -> f32 {
	extra := m.orphan_banner_height + 4 if has_orphans else 0
	if len(rows) == 0 {
		return m.row_stride * 2 + extra
	}
	return f32(len(rows) * 2) * m.row_stride + extra
}

panel_draw_rollup_popover_rows :: proc(
	scene: ^hw_interface.Scene,
	viewport: hw_interface.Rect,
	scroll_y: f32,
	rows: []Ui_Rollup_Row,
	m: Panel_Metrics,
) {
	t := scene.theme
	if len(rows) == 0 {
		hw_interface.label(
			scene,
			{viewport.x, viewport.y + m.row_stride * 0.4, viewport.w, m.row_stride},
			"Collecting 1-minute rollups — 8-hour history will appear after the first sample.",
			m.font_size,
			t.muted,
			.Regular,
			.Center,
			fit = true,
		)
		return
	}

	y := viewport.y - scroll_y
	for row in rows {
		entry_h := m.row_stride * 2
		entry_rect := hw_interface.Rect{viewport.x, y, viewport.w, entry_h}
		y += entry_h
		if entry_rect.y + entry_rect.h < viewport.y || entry_rect.y > viewport.y + viewport.h {
			continue
		}

		row0 := hw_interface.Rect{entry_rect.x, entry_rect.y, entry_rect.w, m.row_stride}
		row1 := hw_interface.Rect{entry_rect.x, entry_rect.y + m.row_stride, entry_rect.w, m.row_stride}

		fill := t.track if row.rank == 1 else t.paper
		hw_interface.rounded_rect(scene, row0, fill)
		hw_interface.swiss_rule_hairline(scene, row0.x, row0.y + row0.h - 1, row0.w, panel_rule_color(t, subtle = true))
		hw_interface.swiss_rule_hairline(scene, row1.x, row1.y + row1.h - 1, row1.w, panel_rule_color(t))
		switch row.rank {
		case 1:
			hw_interface.rounded_rect(scene, {entry_rect.x, entry_rect.y, 3, entry_rect.h}, t.accent)
		case 2, 3, 4:
			hw_interface.rounded_rect(scene, {entry_rect.x, entry_rect.y, 3, entry_rect.h}, t.orange)
		}

		inner0 := hw_interface.Rect{row0.x + 6, row0.y, max(1, row0.w - 12), row0.h}
		cols := panel_compute_rollup_columns(inner0, m)

		rank_color := t.muted
		switch row.rank {
		case 1:
			rank_color = t.accent
		case 2, 3, 4:
			rank_color = t.orange
		}
		if row.rank > 0 {
			hw_interface.label(scene, cols.rank, fmt.tprintf("%d", row.rank), m.font_size, rank_color, .Bold, .Right)
		}
		name_color := t.ink if row.active else t.muted
		hw_interface.label(scene, cols.name, row.name, m.font_size, name_color, .Bold, .Left)
		if row.cpu_time_text != "" {
			panel_draw_stat_cell(scene, cols.cpu_time, row.cpu_time_text, row.cpu_time_rank, m)
		}
		if row.cpu_avg_text != "" {
			panel_draw_stat_cell(scene, cols.cpu_avg, row.cpu_avg_text, row.cpu_avg_rank, m)
		}
		if row.cpu_peak_text != "" {
			panel_draw_stat_cell(scene, cols.cpu_peak, row.cpu_peak_text, row.cpu_peak_rank, m)
		}
		if row.mem_avg_text != "" {
			panel_draw_stat_cell(scene, cols.mem_avg, row.mem_avg_text, row.mem_avg_rank, m)
		}
		if row.mem_peak_text != "" {
			panel_draw_stat_cell(scene, cols.mem_peak, row.mem_peak_text, row.mem_peak_rank, m)
		}
		if row.disk_write_text != "" {
			panel_draw_stat_cell(scene, cols.disk_write, row.disk_write_text, row.disk_write_rank, m)
		}

		status_rect := hw_interface.Rect{cols.name.x, row1.y, max(24, inner0.x + inner0.w - cols.name.x), row1.h}
		status_color := t.ink if row.active else t.muted
		hw_interface.label(scene, status_rect, row.status_text, m.font_label, status_color, .Mono, .Left)
	}
}

panel_measure_rollup_height :: proc(rows: []Ui_Rollup_Row, m: Panel_Metrics) -> f32 {
	if len(rows) == 0 {
		return m.row_height * 2
	}
	card_h := f32(panel_block_rows(2)) * m.row_height + m.block_pad * 2
	return f32(len(rows)) * card_h + f32(len(rows) - 1) * m.block_gap
}

panel_draw_rollup_labels :: proc(scene: ^hw_interface.Scene, bounds: hw_interface.Rect, m: Panel_Metrics) {
	t := scene.theme
	cols := panel_compute_rollup_columns(bounds, m)
	hw_interface.label(scene, cols.rank, "#", m.font_label, t.muted, .Bold, .Right, tracking = 0.09)
	hw_interface.label(scene, cols.name, hw_interface.swiss_upper_string(scene, "Process"), m.font_label, t.muted, .Bold, .Left, tracking = 0.09)
	hw_interface.label(scene, cols.cpu_time, hw_interface.swiss_upper_string(scene, "CPU time"), m.font_label, t.muted, .Bold, .Right, fit = true, tracking = 0.09)
	hw_interface.label(scene, cols.cpu_avg, hw_interface.swiss_upper_string(scene, "Avg CPU"), m.font_label, t.muted, .Bold, .Right, fit = true, tracking = 0.09)
	hw_interface.label(scene, cols.cpu_peak, hw_interface.swiss_upper_string(scene, "Peak CPU"), m.font_label, t.muted, .Bold, .Right, fit = true, tracking = 0.09)
	hw_interface.label(scene, cols.mem_avg, hw_interface.swiss_upper_string(scene, "Avg mem"), m.font_label, t.muted, .Bold, .Right, fit = true, tracking = 0.09)
	hw_interface.label(scene, cols.mem_peak, hw_interface.swiss_upper_string(scene, "Peak mem"), m.font_label, t.muted, .Bold, .Right, fit = true, tracking = 0.09)
	hw_interface.label(scene, cols.disk_write, hw_interface.swiss_upper_string(scene, "Written"), m.font_label, t.muted, .Bold, .Right, fit = true, tracking = 0.09)
}

panel_draw_rollup_blocks :: proc(
	scene: ^hw_interface.Scene,
	viewport: hw_interface.Rect,
	scroll_y: f32,
	rows: []Ui_Rollup_Row,
	m: Panel_Metrics,
) {
	t := scene.theme
	if len(rows) == 0 {
		hw_interface.label(
			scene,
			{viewport.x, viewport.y + m.row_height * 0.5, viewport.w, m.row_height},
			"Collecting 1-minute rollups — 8-hour history will appear after the first sample.",
			m.font_size,
			t.muted,
			.Regular,
			.Center,
		)
		return
	}

	y := viewport.y - scroll_y
	for row in rows {
		block := panel_compute_block_layout(viewport.x, y, viewport.w, 2, m)
		y += block.card.h + m.block_gap

		if block.card.y + block.card.h < viewport.y || block.card.y > viewport.y + viewport.h {
			continue
		}

		hw_interface.panel(scene, block.card, t.paper, raised = false)
		switch row.rank {
		case 1:
			hw_interface.rounded_rect(scene, {block.card.x, block.card.y, 3, block.card.h}, t.accent)
		case 2, 3, 4:
			hw_interface.rounded_rect(scene, {block.card.x, block.card.y, 3, block.card.h}, t.orange)
		}

		// Row 0: rank, process group name, and 8-hour stat columns.
		row0 := hw_interface.Rect{block.rows_col.x, block.rows_col.y, block.rows_col.w, m.row_height}
		if row.rank == 1 {
			hw_interface.rounded_rect(scene, row0, t.track)
		}
		hw_interface.swiss_rule_hairline(scene, row0.x, row0.y + row0.h - 1, row0.w, panel_rule_color(t))
		inner0 := hw_interface.Rect{row0.x + 6, row0.y, max(1, row0.w - 12), row0.h}
		cols := panel_compute_rollup_columns(inner0, m)

		rank_color := t.muted
		switch row.rank {
		case 1:
			rank_color = t.accent
		case 2, 3, 4:
			rank_color = t.orange
		}
		if row.rank > 0 {
			hw_interface.label(scene, cols.rank, fmt.tprintf("%d", row.rank), m.font_size, rank_color, .Bold, .Right)
		}
		name_color := t.ink if row.active else t.muted
		hw_interface.label(scene, cols.name, row.name, m.font_size, name_color, .Bold, .Left)
		if row.cpu_time_text != "" {
			panel_draw_stat_cell(scene, cols.cpu_time, row.cpu_time_text, row.cpu_time_rank, m)
		}
		if row.cpu_avg_text != "" {
			panel_draw_stat_cell(scene, cols.cpu_avg, row.cpu_avg_text, row.cpu_avg_rank, m)
		}
		if row.cpu_peak_text != "" {
			panel_draw_stat_cell(scene, cols.cpu_peak, row.cpu_peak_text, row.cpu_peak_rank, m)
		}
		if row.mem_avg_text != "" {
			panel_draw_stat_cell(scene, cols.mem_avg, row.mem_avg_text, row.mem_avg_rank, m)
		}
		if row.mem_peak_text != "" {
			panel_draw_stat_cell(scene, cols.mem_peak, row.mem_peak_text, row.mem_peak_rank, m)
		}
		if row.disk_write_text != "" {
			panel_draw_stat_cell(scene, cols.disk_write, row.disk_write_text, row.disk_write_rank, m)
		}

		// Row 1: active/exited status and recorded duration.
		row1_y := block.rows_col.y + m.row_height
		status_rect := hw_interface.Rect{cols.name.x, row1_y, max(24, inner0.x + inner0.w - cols.name.x), m.row_height}
		status_color := t.ink if row.active else t.muted
		hw_interface.label(scene, status_rect, row.status_text, m.font_label, status_color, .Mono, .Left)

		// Vertical Swiss hairline rules separating rows, labels, and chart columns.
		sep1_x := block.rows_col.x + block.rows_col.w + m.chart_gap * 0.5
		sep2_x := block.labels_col.x + block.labels_col.w + m.chart_gap * 0.5
		hw_interface.swiss_rule_vertical(scene, sep1_x, block.rows_col.y, block.rows_col.h, color = panel_rule_color(t))
		hw_interface.swiss_rule_vertical(scene, sep2_x, block.labels_col.y, block.labels_col.h, color = panel_rule_color(t))

		cpu_lbl := fmt.tprintf("CPU avg %s", row.cpu_avg_text) if row.cpu_avg_text != "" else "CPU -"
		cpu_pk := fmt.tprintf("peak %s", row.cpu_peak_text) if row.cpu_peak_text != "" else ""
		mem_lbl := fmt.tprintf("MEM avg %s", row.mem_avg_text) if row.mem_avg_text != "" else "MEM -"
		mem_pk := fmt.tprintf("peak %s", row.mem_peak_text) if row.mem_peak_text != "" else ""
		panel_draw_chart_label(scene, block.label_cpu, cpu_lbl, cpu_pk, t.ink, m)
		panel_draw_chart_label(scene, block.label_mem, mem_lbl, mem_pk, t.accent, m)

		hw_interface.rounded_rect(scene, block.chart_body, t.track, 0, panel_rule_color(t), 1)
		half_h := block.chart_body.h / 2
		cpu_band := hw_interface.Rect{block.chart_body.x + 4, block.chart_body.y + 3, max(1, block.chart_body.w - 8), max(2, half_h - 4)}
		mem_band := hw_interface.Rect{block.chart_body.x + 4, block.chart_body.y + half_h + 2, max(1, block.chart_body.w - 8), max(2, half_h - 5)}
		panel_draw_series(scene, cpu_band, row.spark, t.ink, PANEL_CHART_MAX_POINTS, show_baseline = true, show_peak_dot = true)
		panel_draw_series(scene, mem_band, row.spark_memory, t.accent, PANEL_CHART_MAX_POINTS, show_baseline = true, show_peak_dot = true)

		hw_interface.label(scene, block.chart_axis, "-8h", m.font_label, t.muted, .Mono, .Left)
		hw_interface.label(scene, block.chart_axis, "-4h", m.font_label, t.muted, .Mono, .Center)
		hw_interface.label(scene, block.chart_axis, "now", m.font_label, t.muted, .Mono, .Right)
	}
}

panel_measure_list_height :: proc(rows: []Ui_Row, mode: Panel_Mode, m: Panel_Metrics) -> f32 {
	if mode == .Popover {
		count := 0
		for row in rows {
			if row.kind != .Header {
				count += 1
			}
		}
		return max(m.row_height, f32(count) * m.row_stride)
	}
	total: f32 = 0
	index := 0
	blocks := 0
	for index < len(rows) {
		if rows[index].kind != .Group {
			index += 1
			continue
		}
		end := index + 1
		for end < len(rows) && rows[end].kind != .Group && rows[end].kind != .Header {
			end += 1
		}
		block_rows := panel_block_rows(end - index)
		if blocks > 0 {
			total += m.block_gap
		}
		total += f32(block_rows) * m.row_height + m.block_pad * 2
		blocks += 1
		index = end
	}
	return max(m.row_height, total)
}

panel_draw_stat_labels :: proc(scene: ^hw_interface.Scene, bounds: hw_interface.Rect, stats: Stat_Selection, show_spark: bool, m: Panel_Metrics) {
	t := scene.theme
	cols := panel_compute_columns(bounds, stats, show_spark, m)
	window := panel_window_text(panel_window_seconds())
	hw_interface.label(scene, cols.rank, "#", m.font_label, t.muted, .Bold, .Right, tracking = 0.09)
	hw_interface.label(scene, cols.name, hw_interface.swiss_upper_string(scene, "Process"), m.font_label, t.muted, .Bold, .Left, tracking = 0.09)
	if stats.cpu {
		hw_interface.label(scene, cols.cpu, "CPU", m.font_label, t.muted, .Bold, .Right, tracking = 0.09)
	}
	if stats.gpu {
		hw_interface.label(scene, cols.gpu, "GPU", m.font_label, t.muted, .Bold, .Right, tracking = 0.09)
	}
	if stats.memory {
		hw_interface.label(scene, cols.memory, hw_interface.swiss_upper_string(scene, "Memory"), m.font_label, t.muted, .Bold, .Right, tracking = 0.09)
	}
	if stats.disk_write {
		hw_interface.label(scene, cols.disk_write, hw_interface.swiss_upper_string(scene, "Write"), m.font_label, t.muted, .Bold, .Right, tracking = 0.09)
	}
	if stats.window_cpu {
		win_lbl := hw_interface.swiss_upper_string(scene, fmt.tprintf("%s CPU", window))
		hw_interface.label(scene, cols.window_cpu, win_lbl, m.font_label, t.muted, .Bold, .Right, fit = true, tracking = 0.09)
		if show_spark {
			hw_interface.label(scene, cols.spark, hw_interface.swiss_upper_string(scene, "Trend"), m.font_label, t.muted, .Bold, .Center, tracking = 0.09)
		}
	}
	if stats.window_memory {
		hw_interface.label(scene, cols.window_memory, hw_interface.swiss_upper_string(scene, "Mem change"), m.font_label, t.muted, .Bold, .Right, fit = true, tracking = 0.09)
	}
}

panel_rank_row_fill :: proc(row: Ui_Row, t: hw_interface.Theme) -> (fill: hw_interface.Color, has_fill: bool, accent_bar: hw_interface.Color, has_bar: bool) {
	if row.kind != .Group {
		return {}, false, {}, false
	}
	switch row.rank {
	case 1:
		return t.track, true, t.accent, true
	case 2, 3, 4:
		return t.paper, true, t.orange, true
	case:
		return t.paper, true, {}, false
	}
}

panel_rank_text_color :: proc(row: Ui_Row, t: hw_interface.Theme) -> hw_interface.Color {
	switch row.rank {
	case 1:
		return t.accent
	case 2, 3, 4:
		return t.orange
	case:
		return t.muted
	}
}

panel_stat_rank_color :: proc(rank: int, t: hw_interface.Theme) -> hw_interface.Color {
	switch rank {
	case 1:
		return t.accent
	case 2, 3, 4:
		if panel_theme_is_dark(t) {
			return t.orange
		}
		return hw_interface.rgb(0xC2410C)
	case:
		return t.ink
	}
}

panel_draw_stat_cell :: proc(
	scene: ^hw_interface.Scene,
	bounds: hw_interface.Rect,
	text: string,
	rank: int,
	m: Panel_Metrics,
) {
	fg := panel_stat_rank_color(rank, scene.theme)
	hw_interface.label(scene, bounds, text, m.font_size, fg, .Mono, .Right)
}

panel_draw_popover_rows :: proc(
	scene: ^hw_interface.Scene,
	viewport: hw_interface.Rect,
	scroll_y: f32,
	rows: []Ui_Row,
	stats: Stat_Selection,
	m: Panel_Metrics,
) {
	y := viewport.y - scroll_y
	for row in rows {
		if row.kind == .Header {
			continue
		}
		row_rect := hw_interface.Rect{viewport.x, y, viewport.w, m.row_stride}
		y += m.row_stride
		if row_rect.y + row_rect.h < viewport.y || row_rect.y > viewport.y + viewport.h {
			continue
		}
		panel_draw_data_row(scene, row_rect, row, stats, show_spark = true, m = m)
	}
}

panel_row_content_rect :: proc(bounds: hw_interface.Rect) -> hw_interface.Rect {
	return {bounds.x + 6, bounds.y, max(1, bounds.w - 12), bounds.h}
}

panel_draw_data_row :: proc(
	scene: ^hw_interface.Scene,
	row_rect: hw_interface.Rect,
	row: Ui_Row,
	stats: Stat_Selection,
	show_spark: bool,
	m: Panel_Metrics,
	show_bar := true,
) {
	t := scene.theme
	if fill, has_fill, bar_color, has_bar := panel_rank_row_fill(row, t); has_fill {
		hw_interface.rounded_rect(scene, row_rect, fill)
		hw_interface.swiss_rule_hairline(scene, row_rect.x, row_rect.y + row_rect.h - 1, row_rect.w, panel_rule_color(t))
		if show_bar && has_bar {
			hw_interface.rounded_rect(scene, {row_rect.x, row_rect.y, 3, row_rect.h}, bar_color)
		}
	} else {
		hw_interface.swiss_rule_hairline(scene, row_rect.x, row_rect.y + row_rect.h - 1, row_rect.w, panel_rule_color(t, subtle = true))
	}
	inner := panel_row_content_rect(row_rect)
	cols := panel_compute_columns(inner, stats, show_spark, m)

	rank_color := panel_rank_text_color(row, t)
	if row.kind == .Group && row.rank > 0 {
		hw_interface.label(scene, cols.rank, fmt.tprintf("%d", row.rank), m.font_size, rank_color, .Bold, .Right)
	}

	name_rect := cols.name
	if row.kind == .Process {
		proc_rank := hw_interface.Rect{name_rect.x, name_rect.y, min(m.process_rank_w, name_rect.w), name_rect.h}
		hw_interface.label(scene, proc_rank, panel_process_rank_text(row.rank), m.font_size, rank_color, .Mono, .Right)
		shift := proc_rank.w + m.row_gap
		name_rect = {name_rect.x + shift, name_rect.y, max(8, name_rect.w - shift), name_rect.h}
	}

	name_color := t.muted if row.kind == .Note else t.ink
	name_weight := hw_interface.Weight.Bold if row.kind == .Group else .Regular
	hw_interface.label(scene, name_rect, row.name, m.font_size, name_color, name_weight, .Left)

	if stats.cpu && row.cpu != "" {
		panel_draw_stat_cell(scene, cols.cpu, row.cpu, row.cpu_rank, m)
	}
	if stats.gpu && row.gpu != "" {
		panel_draw_stat_cell(scene, cols.gpu, row.gpu, row.gpu_rank, m)
	}
	if stats.memory && row.memory != "" {
		panel_draw_stat_cell(scene, cols.memory, row.memory, row.memory_rank, m)
	}
	if stats.disk_write && row.disk_write != "" {
		panel_draw_stat_cell(scene, cols.disk_write, row.disk_write, row.disk_write_rank, m)
	}
	if stats.window_cpu {
		if row.window_cpu != "" {
			panel_draw_stat_cell(scene, cols.window_cpu, row.window_cpu, row.window_cpu_rank, m)
		}
		if show_spark && len(row.spark) >= 2 {
			spark_box := hw_interface.Rect{cols.spark.x, row_rect.y, cols.spark.w, max(4, row_rect.h - 1)}
			spark_rule := panel_rule_color(t)
			hw_interface.rounded_rect(scene, spark_box, t.track)
			hw_interface.swiss_rule_vertical(scene, spark_box.x, spark_box.y, spark_box.h, color = spark_rule)
			hw_interface.swiss_rule_vertical(scene, spark_box.x + spark_box.w - 1, spark_box.y, spark_box.h, color = spark_rule)
			spark_color := t.ink
			switch row.rank {
			case 1:
				spark_color = t.accent
			case 2, 3, 4:
				spark_color = t.orange
			}
			panel_draw_series(scene, {spark_box.x + 2, spark_box.y + 2, max(1, spark_box.w - 4), max(2, spark_box.h - 4)}, row.spark, spark_color, PANEL_SPARK_MAX_POINTS, show_baseline = false, show_peak_dot = false)
		}
	}
	if stats.window_memory && row.window_memory != "" {
		panel_draw_stat_cell(scene, cols.window_memory, row.window_memory, row.window_memory_rank, m)
	}
}

// --------------------------------------------------------------- maximized dashboard

panel_draw_maximized_blocks :: proc(
	scene: ^hw_interface.Scene,
	viewport: hw_interface.Rect,
	scroll_y: f32,
	rows: []Ui_Row,
	stats: Stat_Selection,
	m: Panel_Metrics,
) {
	t := scene.theme
	y := viewport.y - scroll_y
	index := 0
	for index < len(rows) {
		if rows[index].kind != .Group {
			index += 1
			continue
		}
		end := index + 1
		for end < len(rows) && rows[end].kind != .Group && rows[end].kind != .Header {
			end += 1
		}
		group_rows := rows[index:end]
		block := panel_compute_block_layout(viewport.x, y, viewport.w, len(group_rows), m)
		y += block.card.h + m.block_gap
		index = end

		if block.card.y + block.card.h < viewport.y || block.card.y > viewport.y + viewport.h {
			continue
		}

		hw_interface.panel(scene, block.card, t.paper, raised = false)
		if _, _, bar_color, has_bar := panel_rank_row_fill(group_rows[0], t); has_bar {
			hw_interface.rounded_rect(scene, {block.card.x, block.card.y, 3, block.card.h}, bar_color)
		}

		for row, offset in group_rows {
			row_rect := hw_interface.Rect{
				block.rows_col.x,
				block.rows_col.y + f32(offset) * m.row_height,
				block.rows_col.w,
				m.row_height,
			}
			panel_draw_data_row(scene, row_rect, row, stats, show_spark = false, m = m, show_bar = false)
		}

		// Vertical Swiss hairline rules separating rows, labels, and chart columns.
		sep1_x := block.rows_col.x + block.rows_col.w + m.chart_gap * 0.5
		sep2_x := block.labels_col.x + block.labels_col.w + m.chart_gap * 0.5
		hw_interface.swiss_rule_vertical(scene, sep1_x, block.rows_col.y, block.rows_col.h, color = panel_rule_color(t))
		hw_interface.swiss_rule_vertical(scene, sep2_x, block.labels_col.y, block.labels_col.h, color = panel_rule_color(t))

		group_row := group_rows[0]
		panel_draw_chart_label(scene, block.label_cpu, panel_chart_cpu_text(group_row), panel_chart_peak_cpu_text(group_row), t.ink, m)
		panel_draw_chart_label(scene, block.label_mem, panel_chart_memory_text(group_row), panel_chart_peak_memory_text(group_row), t.accent, m)

		hw_interface.rounded_rect(scene, block.chart_body, t.track, 0, panel_rule_color(t), 1)
		half_h := block.chart_body.h / 2
		cpu_band := hw_interface.Rect{block.chart_body.x + 4, block.chart_body.y + 3, max(1, block.chart_body.w - 8), max(2, half_h - 4)}
		mem_band := hw_interface.Rect{block.chart_body.x + 4, block.chart_body.y + half_h + 2, max(1, block.chart_body.w - 8), max(2, half_h - 5)}
		panel_draw_series(scene, cpu_band, group_row.spark, t.ink, PANEL_CHART_MAX_POINTS, show_baseline = true, show_peak_dot = true)
		panel_draw_series(scene, mem_band, group_row.spark_memory, t.accent, PANEL_CHART_MAX_POINTS, show_baseline = true, show_peak_dot = true)

		hw_interface.label(scene, block.chart_axis, panel_window_text(panel_window_seconds()), m.font_label, t.muted, .Mono, .Left)
		hw_interface.label(scene, block.chart_axis, "now", m.font_label, t.muted, .Mono, .Right)
	}
}

panel_draw_chart_label :: proc(scene: ^hw_interface.Scene, bounds: hw_interface.Rect, value, peak: string, color: hw_interface.Color, m: Panel_Metrics) {
	text := fmt.tprintf("%s  %s", value, peak) if peak != "" else value
	hw_interface.label(scene, bounds, text, m.font_label, color, .Mono, .Right, fit = true)
}

panel_chart_cpu_text :: proc(row: Ui_Row) -> string {
	if len(row.spark) == 0 {
		return "CPU -"
	}
	return fmt.tprintf("CPU %s", percent_text(f64(row.spark[len(row.spark) - 1])))
}

panel_chart_memory_text :: proc(row: Ui_Row) -> string {
	if len(row.spark_memory) == 0 {
		return "MEM -"
	}
	return fmt.tprintf("MEM %s", format_bytes(u64(row.spark_memory[len(row.spark_memory) - 1])))
}

panel_chart_peak_cpu_text :: proc(row: Ui_Row) -> string {
	if row.cpu_peak <= 0 {
		return ""
	}
	return fmt.tprintf("peak %s", percent_text(row.cpu_peak))
}

panel_chart_peak_memory_text :: proc(row: Ui_Row) -> string {
	if row.memory_peak == 0 {
		return ""
	}
	return fmt.tprintf("peak %s", format_bytes(row.memory_peak))
}

panel_downsample_series :: proc(series: []f32, out: []f32) -> []f32 {
	if len(series) == 0 || len(out) == 0 {
		return nil
	}
	if len(series) <= len(out) {
		copy(out[:len(series)], series)
		return out[:len(series)]
	}
	count := len(out)
	for i in 0 ..< count {
		start := i * len(series) / count
		end := (i + 1) * len(series) / count
		if end <= start {
			end = start + 1
		}
		if end > len(series) {
			end = len(series)
		}
		bucket_max := series[start]
		for j in start + 1 ..< end {
			bucket_max = max(bucket_max, series[j])
		}
		out[i] = bucket_max
	}
	return out[:count]
}

panel_draw_series :: proc(
	scene: ^hw_interface.Scene,
	bounds: hw_interface.Rect,
	series: []f32,
	color: hw_interface.Color,
	max_points: int,
	show_baseline: bool,
	show_peak_dot: bool,
) {
	if len(series) < 2 || bounds.w <= 1 || bounds.h <= 2 {
		return
	}
	t := scene.theme
	if show_baseline {
		hw_interface.swiss_rule_hairline(scene, bounds.x, bounds.y + bounds.h - 1, bounds.w)
	}
	buf: [PANEL_CHART_MAX_POINTS]f32
	cap_points := min(max_points, len(buf))
	sampled := panel_downsample_series(series, buf[:cap_points])
	if len(sampled) < 2 {
		return
	}
	peak: f32
	peak_index := 0
	for value, index in sampled {
		if value > peak {
			peak = value
			peak_index = index
		}
	}
	if peak <= 0 {
		return
	}
	scale := (bounds.h - 2) / peak
	prev := hw_interface.Point{bounds.x, bounds.y + bounds.h - 1 - sampled[0] * scale}
	for index in 1 ..< len(sampled) {
		x := bounds.x + bounds.w * f32(index) / f32(len(sampled) - 1)
		y := bounds.y + bounds.h - 1 - sampled[index] * scale
		next := hw_interface.Point{x, y}
		if next != prev {
			hw_interface.stroke_line(scene, prev, next, color, 1.4)
		}
		prev = next
	}
	if show_peak_dot {
		dot_x := bounds.x + bounds.w * f32(peak_index) / f32(len(sampled) - 1)
		dot_y := bounds.y + bounds.h - 1 - sampled[peak_index] * scale
		hw_interface.rounded_rect(scene, {dot_x - 2, dot_y - 2, 4, 4}, color)
	}
}

// --------------------------------------------------------------- settings modal

panel_draw_settings_view :: proc(scene: ^hw_interface.Scene, card: hw_interface.Rect, m: Panel_Metrics) {
	t := scene.theme
	panel_draw_header_bar(scene, card, "Settings", .Popover, show_controls = false, m = m)

	x := card.x + m.settings_pad_x
	w := max(1, card.w - m.settings_pad_x * 2)
	row_sp := math.round(8 * m.unit)
	sec_sp := math.round(12 * m.unit)
	check_sp := math.round(3 * m.unit)
	pad_v := math.round(12 * m.unit)
	y := card.y + m.header_height + pad_v

	// History window (minutes)
	hw_interface.label(scene, {x, y, w - m.settings_field_w - 10, m.settings_field_h}, "History window (minutes)", m.font_settings, t.ink, .Semibold, .Left)
	panel_draw_settings_field(
		scene,
		hw_interface.Id(Panel_Control_Id.Settings_Window),
		{x + w - m.settings_field_w, y, m.settings_field_w, m.settings_field_h},
		"History window (minutes)",
		.Window,
		m,
	)
	y += m.settings_field_h + row_sp

	// Sample interval (seconds)
	hw_interface.label(scene, {x, y, w - m.settings_field_w - 10, m.settings_field_h}, "Sample interval (seconds)", m.font_settings, t.ink, .Semibold, .Left)
	panel_draw_settings_field(
		scene,
		hw_interface.Id(Panel_Control_Id.Settings_Interval),
		{x + w - m.settings_field_w, y, m.settings_field_w, m.settings_field_h},
		"Sample interval (seconds)",
		.Interval,
		m,
	)
	y += m.settings_field_h + sec_sp

	// Theme segmented control
	hw_interface.label(scene, {x, y, w - m.settings_seg_w - 10, m.settings_seg_h}, "Theme", m.font_settings, t.ink, .Semibold, .Left)
	theme_options := [3]hw_interface.Segment{
		{id = hw_interface.Id(Panel_Control_Id.Settings_Theme_System), title = "System"},
		{id = hw_interface.Id(Panel_Control_Id.Settings_Theme_Light), title = "Light"},
		{id = hw_interface.Id(Panel_Control_Id.Settings_Theme_Dark), title = "Dark"},
	}
	selected_theme_id := hw_interface.Id(Panel_Control_Id.Settings_Theme_System)
	switch settings.draft.theme {
	case .System: selected_theme_id = hw_interface.Id(Panel_Control_Id.Settings_Theme_System)
	case .Light:  selected_theme_id = hw_interface.Id(Panel_Control_Id.Settings_Theme_Light)
	case .Dark:   selected_theme_id = hw_interface.Id(Panel_Control_Id.Settings_Theme_Dark)
	}
	hw_interface.segmented(
		scene,
		hw_interface.Id(Panel_Control_Id.Settings_Theme_Group),
		{x + w - m.settings_seg_w, y, m.settings_seg_w, m.settings_seg_h},
		theme_options[:],
		selected_theme_id,
		motion = &settings.theme_motion,
		config = {title = "Theme"},
	)
	y += m.settings_seg_h + row_sp

	// Row order segmented control (Live vs Stable)
	hw_interface.label(scene, {x, y, w - m.settings_seg_w - 10, m.settings_seg_h}, "Row order", m.font_settings, t.ink, .Semibold, .Left)
	order_options := [2]hw_interface.Segment{
		{id = hw_interface.Id(Panel_Control_Id.Settings_Order_Live), title = "Live"},
		{id = hw_interface.Id(Panel_Control_Id.Settings_Order_Stable), title = "Stable"},
	}
	selected_order_id := hw_interface.Id(Panel_Control_Id.Settings_Order_Stable) if settings.draft.row_order == .Stable else hw_interface.Id(Panel_Control_Id.Settings_Order_Live)
	hw_interface.segmented(
		scene,
		hw_interface.Id(Panel_Control_Id.Settings_Order_Group),
		{x + w - m.settings_seg_w, y, m.settings_seg_w, m.settings_seg_h},
		order_options[:],
		selected_order_id,
		motion = &settings.row_order_motion,
		config = {title = "Row order"},
	)
	y += m.settings_seg_h + row_sp

	// Font size control (- | 10 pt | +)
	step_w := math.round(28 * m.unit)
	val_w := math.round(62 * m.unit)
	step_gap := max(4, math.round(5 * m.unit))
	font_total_w := step_w * 2 + val_w + step_gap * 2
	font_x := x + w - font_total_w
	hw_interface.label(scene, {x, y, w - font_total_w - 10, m.settings_btn_h}, "Font size", m.font_settings, t.ink, .Semibold, .Left)
	panel_button(
		scene,
		hw_interface.Id(Panel_Control_Id.Settings_Font_Down),
		{font_x, y, step_w, m.settings_btn_h},
		"−",
		t.paper,
		m.font_settings,
		disabled = m.font_size <= f32(FONT_SIZE_MIN) + 0.01,
	)
	panel_button(
		scene,
		hw_interface.Id(Panel_Control_Id.Settings_Font_Reset),
		{font_x + step_w + step_gap, y, val_w, m.settings_btn_h},
		fmt.tprintf("%.0f pt", math.round(f64(m.font_size))),
		t.paper,
		m.font_settings,
	)
	panel_button(
		scene,
		hw_interface.Id(Panel_Control_Id.Settings_Font_Up),
		{font_x + step_w + val_w + step_gap * 2, y, step_w, m.settings_btn_h},
		"+",
		t.paper,
		m.font_settings,
		disabled = m.font_size >= f32(FONT_SIZE_MAX) - 0.01,
	)
	y += m.settings_btn_h + sec_sp

	// Columns section
	_ = hw_interface.swiss_sub_heading(scene, {x, y, w, math.round(18 * m.unit)}, "Columns", rule = true)
	y += math.round(18 * m.unit) + math.round(4 * m.unit)

	hw_interface.checkbox(scene, hw_interface.Id(Panel_Control_Id.Settings_Check_Cpu), {x, y, w, m.settings_check_h}, "CPU", settings.draft.show_cpu)
	y += m.settings_check_h + check_sp
	hw_interface.checkbox(scene, hw_interface.Id(Panel_Control_Id.Settings_Check_Gpu), {x, y, w, m.settings_check_h}, "GPU", settings.draft.show_gpu)
	y += m.settings_check_h + check_sp
	hw_interface.checkbox(scene, hw_interface.Id(Panel_Control_Id.Settings_Check_Memory), {x, y, w, m.settings_check_h}, "Memory", settings.draft.show_memory)
	y += m.settings_check_h + check_sp
	hw_interface.checkbox(scene, hw_interface.Id(Panel_Control_Id.Settings_Check_Disk_Write), {x, y, w, m.settings_check_h}, "Disk writes", settings.draft.show_disk_write)
	y += m.settings_check_h + check_sp
	window_text := panel_window_text(settings.draft.window_seconds)
	hw_interface.checkbox(scene, hw_interface.Id(Panel_Control_Id.Settings_Check_Window_Cpu), {x, y, w, m.settings_check_h}, fmt.tprintf("%s CPU average", window_text), settings.draft.show_window_cpu)
	y += m.settings_check_h + check_sp
	hw_interface.checkbox(scene, hw_interface.Id(Panel_Control_Id.Settings_Check_Window_Memory), {x, y, w, m.settings_check_h}, fmt.tprintf("%s memory change", window_text), settings.draft.show_window_memory)
	y += m.settings_check_h + check_sp

	_ = hw_interface.swiss_sub_heading(scene, {x, y, w, math.round(18 * m.unit)}, "Cleanup", rule = true)
	y += math.round(18 * m.unit) + math.round(4 * m.unit)

	hw_interface.checkbox(scene, hw_interface.Id(Panel_Control_Id.Settings_Check_Auto_Reap_Orphans), {x, y, w, m.settings_check_h}, "Auto-reap frozen orphans", settings.draft.orphan_stopped_auto_reap)

	// Footer: hairline divider + status message + Cancel / Save buttons
	save_w := math.round(70 * m.unit)
	cancel_w := math.round(70 * m.unit)
	btn_y := card.y + card.h - m.settings_btn_h - pad_v
	hw_interface.swiss_rule_hairline(scene, x, btn_y - math.round(6 * m.unit), w)
	save_rect := hw_interface.Rect{x + w - save_w, btn_y, save_w, m.settings_btn_h}
	cancel_rect := hw_interface.Rect{save_rect.x - cancel_w - 8, btn_y, cancel_w, m.settings_btn_h}
	msg_rect := hw_interface.Rect{x, btn_y, max(40, cancel_rect.x - x - 10), m.settings_btn_h}
	if settings.message != "" {
		msg_color := t.invalid if settings.message_is_error else t.muted
		hw_interface.label(scene, msg_rect, settings.message, m.font_size, msg_color, .Semibold, .Left, fit = true)
	}
	panel_button(scene, hw_interface.Id(Panel_Control_Id.Settings_Cancel), cancel_rect, "Cancel", t.paper, m.font_settings)
	panel_button(scene, hw_interface.Id(Panel_Control_Id.Settings_Save), save_rect, "Save", t.accent, m.font_settings)
}

panel_draw_settings_field :: proc(
	scene: ^hw_interface.Scene,
	id: hw_interface.Id,
	bounds: hw_interface.Rect,
	title: string,
	field: Settings_Field,
	m: Panel_Metrics,
) {
	t := scene.theme
	text := settings.texts[field]
	focused := settings.editing.active_field == settings_field_id(field)
	hw_interface.text_field_surface(scene, id, bounds, title, invalid = settings.message_is_error, filled = len(text) > 0)

	inner := hw_interface.Rect{bounds.x + 8, bounds.y, max(1, bounds.w - 16), bounds.h}
	measure_size := hw_interface.swiss_font_size(t, m.font_settings) if hw_interface.is_swiss(t) else m.font_settings
	if focused {
		sel_start, sel_end := text_input.selection_bounds(&settings.editing, text)
		if sel_end > sel_start {
			x0 := hw_interface.label_advance(scene, text[:sel_start], measure_size, .Mono).? or_else 0
			x1 := hw_interface.label_advance(scene, text[:sel_end], measure_size, .Mono).? or_else x0
			hw_interface.rounded_rect(scene, {inner.x + x0, bounds.y + 5, max(2, x1 - x0), bounds.h - 10}, hw_interface.with_opacity(t.accent, 0.22))
		}
		caret := clamp(settings.editing.caret_byte_offset, 0, len(text))
		caret_x := hw_interface.label_advance(scene, text[:caret], measure_size, .Mono).? or_else 0
		hw_interface.rounded_rect(scene, {inner.x + caret_x, bounds.y + 5, 1.5, bounds.h - 10}, t.ink)
	}
	if text != "" {
		hw_interface.label(scene, inner, text, m.font_settings, t.ink, .Mono, .Left)
	}
}

// --------------------------------------------------------------- theme

panel_theme_for :: proc(dark: bool, font_size: f32 = f32(FONT_SIZE_DEFAULT)) -> hw_interface.Theme {
	fs := clamp(font_size, f32(FONT_SIZE_MIN), f32(FONT_SIZE_MAX))
	theme_fs := fs * (hw_interface.DEFAULT_FONT_SIZE / hw_interface.SWISS_FONT_BODY)
	return hw_interface.theme_with_font_size(hw_interface.swiss_theme(dark), theme_fs)
}

panel_theme :: proc() -> Theme {
	if settings.open {
		return settings.draft.theme
	}
	if ui_state.snapshot != nil {
		return ui_state.snapshot.config.theme
	}
	return .System
}

theme_is_dark :: proc(theme: Theme, system_dark: bool) -> bool {
	switch theme {
	case .Light:
		return false
	case .Dark:
		return true
	case .System:
		return system_dark
	}
	return system_dark
}

panel_is_dark :: proc() -> bool {
	return theme_is_dark(panel_theme(), panel_system_is_dark())
}

panel_system_is_dark :: proc() -> bool {
	app := msg_id0(objc_getClass("NSApplication"), sel_registerName("sharedApplication"))
	if app == nil {
		return true
	}
	appearance := msg_id0(app, sel_registerName("effectiveAppearance"))
	if appearance == nil {
		return true
	}
	name := nsstring_to_string(msg_id0(appearance, sel_registerName("name")))
	return strings.contains(name, "Dark")
}
