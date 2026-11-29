// The panel surface: hw_neobrutalism (neo) layout and components rendered into
// the panel's CAMetalLayer.
//
// panel_window.odin owns the window, view, layer, docked-mode window behavior,
// input events, and display-link clock; this file owns the neo.Scene,
// neo.Renderer, layout geometry, and draw call.

package activity_monitor

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"
import text_input "hw_odin_ui_components:text_input"
import neo "neo:."
import QC "vendor:darwin/QuartzCore"
import MTL "vendor:darwin/Metal"

PANEL_WIDTH :: 792
PANEL_MIN_HEIGHT :: 180
PANEL_MAX_HEIGHT :: 680
PANEL_HEADER_HEIGHT :: f32(46)
PANEL_LABELS_HEIGHT :: f32(24)
PANEL_ROW_HEIGHT :: f32(24)
PANEL_ROW_GAP :: f32(6)
PANEL_PADDING_X :: f32(10)
PANEL_PADDING_Y :: f32(8)
PANEL_FONT_SIZE :: f32(12)
PANEL_STAT_CPU_WIDTH :: f32(46)
PANEL_STAT_GPU_WIDTH :: f32(46)
PANEL_STAT_MEMORY_WIDTH :: f32(66)
PANEL_STAT_WINDOW_CPU_WIDTH :: f32(48)
PANEL_STAT_WINDOW_MEMORY_WIDTH :: f32(76)
PANEL_SPARK_WIDTH :: f32(64)
PANEL_RANK_WIDTH :: f32(24)
PANEL_PROCESS_RANK_WIDTH :: f32(36)
PANEL_PROCESS_RANK_CHARS :: 6

// Maximized dashboard geometry.
PANEL_CHART_MIN_ROWS :: 4
PANEL_CHART_AXIS_HEIGHT :: f32(18)
PANEL_CHART_GAP :: f32(10)
PANEL_CHART_LABEL_WIDTH :: f32(190)
PANEL_BLOCK_PADDING :: f32(8)
PANEL_BLOCK_GAP :: f32(8)
PANEL_MAXIMIZED_MARGIN :: f64(16)

// Downsampling caps so sparklines and maximized charts never approach neo.MAX_DRAWS (1536).
PANEL_SPARK_MAX_POINTS :: 20
PANEL_CHART_MAX_POINTS :: 32

// Display limits shared with ui.odin.
UI_GROUP_LIMIT :: 10
UI_GROUP_MIN_PERCENT :: 0.5
UI_GROUP_MEMORY_MIN_MB :: 1024
UI_PROCESS_LIMIT_PER_GROUP :: 4
UI_PROCESS_MIN_PERCENT :: 1.0
UI_PROCESS_MEMORY_MIN_MB :: 512

// Settings modal geometry.
SETTINGS_PANEL_HEIGHT :: f32(498)
SETTINGS_FIELD_WIDTH :: f32(104)
SETTINGS_FIELD_HEIGHT :: f32(32)
SETTINGS_SEGMENT_HEIGHT :: f32(34)
SETTINGS_CHECK_HEIGHT :: f32(26)
SETTINGS_BUTTON_HEIGHT :: f32(32)

Panel_Control_Id :: enum u64 {
	None = 0,
	Copy,
	Sort,
	Dock,
	Maximize,
	Restore,
	Settings,
	List_Viewport,
	List_Scroll_H,
	List_Scroll_V,
	Settings_Window,
	Settings_Interval,
	Settings_Theme_Group,
	Settings_Theme_System,
	Settings_Theme_Light,
	Settings_Theme_Dark,
	Settings_Scale_Down,
	Settings_Scale_Reset,
	Settings_Scale_Up,
	Settings_Check_Cpu,
	Settings_Check_Gpu,
	Settings_Check_Memory,
	Settings_Check_Window_Cpu,
	Settings_Check_Window_Memory,
	Settings_Cancel,
	Settings_Save,
}

LIST_SCROLL_IDS :: neo.Scroll_Area_Ids{
	viewport   = neo.Id(Panel_Control_Id.List_Viewport),
	horizontal = neo.Id(Panel_Control_Id.List_Scroll_H),
	vertical   = neo.Id(Panel_Control_Id.List_Scroll_V),
}

Panel_Mode :: enum {
	Popover,
	Maximized,
}

panel_mode: Panel_Mode = .Popover

Panel_Layout :: enum {
	Popover,
	Settings,
	Maximized,
}

panel_sized_for: Panel_Layout = .Popover
panel_sized_scale: f32 = 1.0

Panel :: struct {
	window:         ^AK.Panel,
	view:           ^AK.View,
	layer:          ^QC.MetalLayer,
	device:         ^MTL.Device,
	queue:          ^MTL.CommandQueue,
	scene:          neo.Scene,
	renderer:       neo.Renderer,
	scroll:         neo.Scroll_Area,
	width:          f32,
	height:         f32,
	header_bar:     neo.Rect,
	draw_dirty:     bool,
	drawing:        bool,
	draw_scheduled: bool,
}

panel: Panel

// Pure column geometry for one row/labels strip so labels and values always
// align and panel_test.odin can verify them without a window.
Panel_Columns :: struct {
	rank:          neo.Rect,
	name:          neo.Rect,
	cpu:           neo.Rect,
	gpu:           neo.Rect,
	memory:        neo.Rect,
	window_cpu:    neo.Rect,
	spark:         neo.Rect,
	window_memory: neo.Rect,
}

// Pure maximized block geometry for one group card.
Panel_Block_Layout :: struct {
	card:        neo.Rect,
	rows_col:    neo.Rect,
	labels_col:  neo.Rect,
	label_cpu:   neo.Rect,
	label_mem:   neo.Rect,
	label_axis:  neo.Rect,
	chart_col:   neo.Rect,
	chart_body:  neo.Rect,
	chart_axis:  neo.Rect,
	block_rows:  int,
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
	panel.layer = layer
	panel.device = device
	panel.queue = queue
	panel.width = PANEL_WIDTH
	panel.height = PANEL_MIN_HEIGHT
	panel.scene.theme = panel_theme_for(panel_is_dark())
	panel.scroll = neo.scroll_area_init()

	if !neo.renderer_init(&panel.renderer, device, .BGRA8Unorm, UI_METALLIB) {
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

panel_stats :: proc() -> Stat_Selection {
	if ui_state.snapshot == nil {
		return {cpu = true, memory = true, window_cpu = true, window_memory = true}
	}
	return config_stat_selection(ui_state.snapshot.config)
}

panel_name_chars :: proc(stats: Stat_Selection) -> int {
	fixed := PANEL_RANK_WIDTH
	columns := 0
	if stats.cpu {
		fixed += PANEL_STAT_CPU_WIDTH
		columns += 1
	}
	if stats.gpu {
		fixed += PANEL_STAT_GPU_WIDTH
		columns += 1
	}
	if stats.memory {
		fixed += PANEL_STAT_MEMORY_WIDTH
		columns += 1
	}
	if stats.window_cpu {
		fixed += PANEL_STAT_WINDOW_CPU_WIDTH + PANEL_SPARK_WIDTH
		columns += 2
	}
	if stats.window_memory {
		fixed += PANEL_STAT_WINDOW_MEMORY_WIDTH
		columns += 1
	}
	gaps := f32(columns + 1) * PANEL_ROW_GAP
	// Reserve padding, shadow depth, and scrollbar gutter so elided names never
	// collide with the stat columns.
	usable := f32(PANEL_WIDTH) - PANEL_PADDING_X * 2 - neo.SCROLL_GUTTER - 12 - 4 - fixed - gaps
	return max(12, int(usable / (PANEL_FONT_SIZE * 0.5)) - 1)
}

// --------------------------------------------------------------- pure layout

panel_chart_column_width :: proc(content_width: f32) -> f32 {
	return max(120, content_width / 3)
}

panel_block_rows :: proc(row_count: int) -> int {
	return max(PANEL_CHART_MIN_ROWS, row_count)
}

panel_compute_columns :: proc(bounds: neo.Rect, stats: Stat_Selection, show_spark: bool) -> Panel_Columns {
	cols: Panel_Columns
	// Place fixed stat columns from the right edge inward; everything between
	// rank and the first stat belongs to Process.
	right := bounds.x + bounds.w
	if stats.window_memory {
		right -= PANEL_STAT_WINDOW_MEMORY_WIDTH
		cols.window_memory = {right, bounds.y, PANEL_STAT_WINDOW_MEMORY_WIDTH, bounds.h}
		right -= PANEL_ROW_GAP
	}
	if stats.window_cpu {
		if show_spark {
			right -= PANEL_SPARK_WIDTH
			cols.spark = {right, bounds.y, PANEL_SPARK_WIDTH, bounds.h}
			right -= PANEL_ROW_GAP
		}
		right -= PANEL_STAT_WINDOW_CPU_WIDTH
		cols.window_cpu = {right, bounds.y, PANEL_STAT_WINDOW_CPU_WIDTH, bounds.h}
		right -= PANEL_ROW_GAP
	}
	if stats.memory {
		right -= PANEL_STAT_MEMORY_WIDTH
		cols.memory = {right, bounds.y, PANEL_STAT_MEMORY_WIDTH, bounds.h}
		right -= PANEL_ROW_GAP
	}
	if stats.gpu {
		right -= PANEL_STAT_GPU_WIDTH
		cols.gpu = {right, bounds.y, PANEL_STAT_GPU_WIDTH, bounds.h}
		right -= PANEL_ROW_GAP
	}
	if stats.cpu {
		right -= PANEL_STAT_CPU_WIDTH
		cols.cpu = {right, bounds.y, PANEL_STAT_CPU_WIDTH, bounds.h}
		right -= PANEL_ROW_GAP
	}

	cols.rank = {bounds.x, bounds.y, PANEL_RANK_WIDTH, bounds.h}
	name_x := cols.rank.x + cols.rank.w + PANEL_ROW_GAP
	cols.name = {name_x, bounds.y, max(24, right - name_x), bounds.h}
	return cols
}

panel_compute_block_layout :: proc(x, y, width: f32, row_count: int) -> Panel_Block_Layout {
	block_rows := panel_block_rows(row_count)
	inner_height := f32(block_rows) * PANEL_ROW_HEIGHT
	card_height := inner_height + PANEL_BLOCK_PADDING * 2
	inner_x := x + PANEL_BLOCK_PADDING
	inner_y := y + PANEL_BLOCK_PADDING
	inner_w := max(1, width - PANEL_BLOCK_PADDING * 2)

	chart_w := panel_chart_column_width(inner_w)
	label_w := PANEL_CHART_LABEL_WIDTH
	rows_w := max(120, inner_w - chart_w - label_w - PANEL_CHART_GAP * 2)

	rows_col := neo.Rect{inner_x, inner_y, rows_w, inner_height}
	labels_col := neo.Rect{rows_col.x + rows_col.w + PANEL_CHART_GAP, inner_y, label_w, inner_height}
	chart_col := neo.Rect{labels_col.x + labels_col.w + PANEL_CHART_GAP, inner_y, chart_w, inner_height}

	body_h := max(4, inner_height - PANEL_CHART_AXIS_HEIGHT)
	half_h := body_h / 2

	return {
		card       = {x, y, width, card_height},
		rows_col   = rows_col,
		labels_col = labels_col,
		label_cpu  = {labels_col.x, inner_y, label_w, half_h},
		label_mem  = {labels_col.x, inner_y + half_h, label_w, half_h},
		label_axis = {labels_col.x, inner_y + body_h, label_w, PANEL_CHART_AXIS_HEIGHT},
		chart_col  = chart_col,
		chart_body = {chart_col.x, inner_y, chart_w, body_h},
		chart_axis = {chart_col.x, inner_y + body_h, chart_w, PANEL_CHART_AXIS_HEIGHT},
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

panel_ui_scale :: proc() -> f32 {
	raw := f64(1.0)
	if settings.open {
		raw = settings.draft.ui_scale
	} else if ui_state.snapshot != nil {
		raw = ui_state.snapshot.config.ui_scale
	}
	if raw <= 0 {
		return 1.0
	}
	return f32(clamp(raw, UI_SCALE_MIN, UI_SCALE_MAX))
}

panel_content_changed :: proc() {
	layout := Panel_Layout.Popover
	switch {
	case panel_mode == .Maximized:
		layout = .Maximized
	case settings.open:
		layout = .Settings
	}
	scale := panel_ui_scale()
	if panel_window.visible && layout == panel_sized_for && abs(scale - panel_sized_scale) < 0.001 {
		panel_draw()
		return
	}
	panel_sized_for = layout
	panel_sized_scale = scale
	switch layout {
	case .Maximized:
		panel_set_size(panel_maximized_width(), panel_maximized_height())
	case .Settings:
		panel_set_size(math.round(f32(PANEL_WIDTH) * scale), math.round(panel_settings_height() * scale))
	case .Popover:
		panel_set_size(math.round(f32(PANEL_WIDTH) * scale), math.round(panel_popover_height() * scale))
	}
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

panel_popover_height :: proc() -> f32 {
	rows := panel_rows()
	data_rows := 0
	for row in rows {
		if row.kind != .Header {
			data_rows += 1
		}
	}
	if data_rows == 0 {
		data_rows = 1
	}
	chrome := PANEL_HEADER_HEIGHT + PANEL_LABELS_HEIGHT + PANEL_PADDING_Y * 2 + 12
	return clamp(
		chrome + f32(data_rows) * (PANEL_ROW_HEIGHT + 2),
		PANEL_MIN_HEIGHT,
		PANEL_MAX_HEIGHT,
	)
}

panel_settings_height :: proc() -> f32 {
	return SETTINGS_PANEL_HEIGHT
}

panel_settings_resized :: proc() {
	scale := panel_ui_scale()
	panel_sized_for = .Settings
	panel_sized_scale = scale
	panel_set_size(math.round(f32(PANEL_WIDTH) * scale), math.round(panel_settings_height() * scale))
	panel_draw()
}

panel_begin_mode_switch :: proc(mode: Panel_Mode) {
	if panel_mode == mode {
		return
	}
	panel_mode = mode
	panel.scroll = neo.scroll_area_init()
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

panel_point_in_header_drag_area :: proc(point: neo.Point) -> bool {
	if !neo.contains(panel.header_bar, point) {
		return false
	}
	for item in neo.controls(&panel.scene) {
		if neo.contains(item.bounds, point) {
			return false
		}
	}
	return true
}

panel_handle_scroll :: proc(point, delta: neo.Point) {
	if settings.open {
		return
	}
	ui := panel_ui_scale()
	viewport_clip := neo.Rect{0, 0, panel.width / ui, panel.height / ui}
	_ = neo.scroll_area_wheel(&panel.scroll, viewport_clip, point, delta)
	panel_mark_dirty()
}

panel_handle_neo_event :: proc(event: neo.Event, window_blurred := false) {
	if !panel_window.visible {
		return
	}
	now := panel_now_s()
	if event.kind == .Key_Down && !settings.open {
		if neo.scroll_area_key(&panel.scene, &panel.scroll, LIST_SCROLL_IDS, event.key) {
			panel_mark_dirty()
			return
		}
	}
	activated := neo.handle_event(&panel.scene, event, now_s = now, window_blurred = window_blurred)
	if change := neo.slider_change(&panel.scene); change.id != 0 {
		_ = neo.scroll_area_change(&panel.scroll, LIST_SCROLL_IDS, change.id, change.value)
	}
	if activated != 0 {
		panel_activate_control(activated)
	}
	panel_mark_dirty()
}

panel_activate_control :: proc(id: neo.Id) {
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
	case .Settings:
		settings_open()
	}
}

// --------------------------------------------------------------- drawing

panel_draw :: proc() {
	if panel.layer == nil || panel.queue == nil {
		return
	}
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
	ui := panel_ui_scale()
	logical_size := neo.Point{max(1, panel.width / ui), max(1, panel.height / ui)}
	panel_compose_scene(&panel.scene, logical_size, rows, panel_mode, panel_is_dark(), now)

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
	if !neo.encode(&panel.renderer, &panel.scene, encoder, scale * ui, target_pixels = target_px) {
		fmt.eprintln("[panel] neo encode failed (overflow=%v, draws=%d, items=%d)\n", panel.scene.overflow, panel.scene.draw_count, panel.scene.item_count)
	}
	encoder->endEncoding()
	command_buffer->presentDrawable(drawable)
	command_buffer->commit()
	panel.draw_dirty = false

	if neo.animations_active(&panel.scene) {
		panel_window_wake_display_link()
	}
	panel_check_geometry("draw")
}

// panel_compose_scene builds one complete neo.Scene frame. Pure wrt Metal/AppKit
// so panel_test.odin can exercise the full scene headlessly.
panel_compose_scene :: proc(
	scene: ^neo.Scene,
	size: neo.Point,
	rows: []Ui_Row,
	mode: Panel_Mode,
	dark: bool,
	now_s: f64,
) {
	scene.theme = panel_theme_for(dark)
	t := scene.theme
	neo.begin_frame(scene, size, {0, 0, 0, 0}, animation_time_s = now_s)

	// Outer neobrutalism card with rounded corners, ink border, and offset shadow.
	card := neo.Rect{0, 0, max(1, size.x - t.depth), max(1, size.y - t.depth)}
	neo.panel(scene, card, t.canvas, raised = true)

	if settings.open && mode == .Popover {
		panel_draw_settings_view(scene, card)
	} else {
		panel_draw_monitor_view(scene, card, rows, mode, now_s)
	}

	_ = neo.end_frame(scene)
}

panel_header_title :: proc(rows: []Ui_Row) -> string {
	for row in rows {
		if row.kind == .Header && row.name != "" {
			return row.name
		}
	}
	return "Activity Monitor"
}

panel_draw_header_bar :: proc(scene: ^neo.Scene, card: neo.Rect, title: string, mode: Panel_Mode, show_controls: bool) {
	t := scene.theme
	bar := neo.Rect{card.x + t.border, card.y + t.border, max(1, card.w - t.border * 2), PANEL_HEADER_HEIGHT - t.border}
	panel.header_bar = bar

	// Top header strip tinted lavender (matching hw_neobrutalism chrome).
	header_fill := t.lavender
	neo.rounded_rect(scene, bar, header_fill, max(0, t.radius - t.border))
	// Square off the bottom corners of the header strip and draw the ink divider.
	square_h := min(t.radius, bar.h / 2)
	neo.rounded_rect(scene, {bar.x, bar.y + bar.h - square_h, bar.w, square_h}, header_fill, 0)
	neo.rounded_rect(scene, {card.x, card.y + PANEL_HEADER_HEIGHT - t.border, card.w, t.border}, t.outline, 0)

	btn_h := f32(28)
	btn_y := bar.y + (bar.h - btn_h) / 2
	gap := f32(6)
	right := bar.x + bar.w - PANEL_PADDING_X

	if show_controls {
		if mode == .Popover {
			settings_w := f32(78)
			right -= settings_w
			neo.button(scene, neo.Id(Panel_Control_Id.Settings), {right, btn_y, settings_w, btn_h}, "Settings", t.peach, fit = true)
			right -= gap

			max_w := f32(82)
			right -= max_w
			neo.button(scene, neo.Id(Panel_Control_Id.Maximize), {right, btn_y, max_w, btn_h}, "Maximize", t.blue, fit = true)
			right -= gap
		} else {
			restore_w := f32(76)
			right -= restore_w
			neo.button(scene, neo.Id(Panel_Control_Id.Restore), {right, btn_y, restore_w, btn_h}, "Restore", t.blue, fit = true)
			right -= gap
		}

		dock_w := f32(70)
		right -= dock_w
		dock_label := "Docked" if panel_docked else "Dock"
		neo.toggle_button(scene, neo.Id(Panel_Control_Id.Dock), {right, btn_y, dock_w, btn_h}, dock_label, panel_docked)
		right -= gap

		sort_w := f32(56)
		right -= sort_w
		neo.button(scene, neo.Id(Panel_Control_Id.Sort), {right, btn_y, sort_w, btn_h}, "Sort", t.paper, fit = true)
		right -= gap

		copy_w := f32(58)
		right -= copy_w
		neo.button(scene, neo.Id(Panel_Control_Id.Copy), {right, btn_y, copy_w, btn_h}, "Copy", t.paper, fit = true)
		right -= gap
	}

	title_rect := neo.Rect{bar.x + PANEL_PADDING_X, bar.y, max(40, right - (bar.x + PANEL_PADDING_X)), bar.h}
	neo.label(scene, title_rect, title, 14, t.ink, .Bold, .Left, fit = true)
}

panel_draw_monitor_view :: proc(
	scene: ^neo.Scene,
	card: neo.Rect,
	rows: []Ui_Row,
	mode: Panel_Mode,
	now_s: f64,
) {
	t := scene.theme
	stats := panel_stats()
	panel_draw_header_bar(scene, card, panel_header_title(rows), mode, show_controls = true)

	// Column labels strip right under the header bar.
	labels_y := card.y + PANEL_HEADER_HEIGHT + 4
	list_bounds := neo.Rect{
		card.x + PANEL_PADDING_X,
		labels_y + PANEL_LABELS_HEIGHT + 4,
		max(44, card.w - PANEL_PADDING_X * 2),
		max(44, card.y + card.h - (labels_y + PANEL_LABELS_HEIGHT + 4) - PANEL_PADDING_Y),
	}

	content_height := panel_measure_list_height(rows, mode)
	// Width 0 disables horizontal scrolling so a vertical scrollbar never triggers a horizontal one.
	neo.scroll_area_layout(scene, &panel.scroll, list_bounds, {0, content_height}, scrollbars = .Auto)

	// Draw labels aligned to the scroll viewport width (so labels line up with
	// rows even when the vertical scrollbar gutter is visible).
	labels_strip := neo.Rect{panel.scroll.viewport.x, labels_y, panel.scroll.viewport.w, PANEL_LABELS_HEIGHT}
	neo.rounded_rect(scene, labels_strip, t.track, 6, t.outline, 1)
	if mode == .Maximized {
		sample_block := panel_compute_block_layout(labels_strip.x, labels_strip.y, labels_strip.w, PANEL_CHART_MIN_ROWS)
		row_labels_rect := neo.Rect{sample_block.rows_col.x, labels_strip.y, sample_block.rows_col.w, labels_strip.h}
		panel_draw_stat_labels(scene, row_labels_rect, stats, show_spark = false)
		neo.label(scene, {sample_block.chart_col.x, labels_strip.y, sample_block.chart_col.w, labels_strip.h}, "CPU / Memory trend", 11, t.muted, .Semibold, .Center)
	} else {
		inner_labels := neo.Rect{labels_strip.x + 6, labels_strip.y, max(1, labels_strip.w - 12), labels_strip.h}
		panel_draw_stat_labels(scene, inner_labels, stats, show_spark = true)
	}

	// Scrollable body.
	neo.scroll_area_surface(scene, &panel.scroll, LIST_SCROLL_IDS, "Process list", now_s = now_s)
	neo.begin_clip(scene, panel.scroll.viewport)
	if mode == .Maximized {
		panel_draw_maximized_blocks(scene, panel.scroll.viewport, panel.scroll.offset.y, rows, stats)
	} else {
		panel_draw_popover_rows(scene, panel.scroll.viewport, panel.scroll.offset.y, rows, stats)
	}
	neo.end_clip(scene)
}

panel_measure_list_height :: proc(rows: []Ui_Row, mode: Panel_Mode) -> f32 {
	if mode == .Popover {
		count := 0
		for row in rows {
			if row.kind != .Header {
				count += 1
			}
		}
		return max(PANEL_ROW_HEIGHT, f32(count) * (PANEL_ROW_HEIGHT + 2))
	}
	// Maximized mode: sum of group block cards.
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
			total += PANEL_BLOCK_GAP
		}
		total += f32(block_rows) * PANEL_ROW_HEIGHT + PANEL_BLOCK_PADDING * 2
		blocks += 1
		index = end
	}
	return max(PANEL_ROW_HEIGHT, total)
}

panel_draw_stat_labels :: proc(scene: ^neo.Scene, bounds: neo.Rect, stats: Stat_Selection, show_spark: bool) {
	t := scene.theme
	cols := panel_compute_columns(bounds, stats, show_spark)
	window := panel_window_text(panel_window_seconds())
	neo.label(scene, cols.rank, "#", 11, t.muted, .Semibold, .Right)
	neo.label(scene, cols.name, "Process", 11, t.muted, .Semibold, .Left)
	if stats.cpu {
		neo.label(scene, cols.cpu, "CPU", 11, t.muted, .Semibold, .Right)
	}
	if stats.gpu {
		neo.label(scene, cols.gpu, "GPU", 11, t.muted, .Semibold, .Right)
	}
	if stats.memory {
		neo.label(scene, cols.memory, "Memory", 11, t.muted, .Semibold, .Right)
	}
	if stats.window_cpu {
		neo.label(scene, cols.window_cpu, fmt.tprintf("%s CPU", window), 11, t.muted, .Semibold, .Right, fit = true)
		if show_spark {
			neo.label(scene, cols.spark, "Trend", 11, t.muted, .Semibold, .Center)
		}
	}
	if stats.window_memory {
		neo.label(scene, cols.window_memory, "Mem change", 11, t.muted, .Semibold, .Right, fit = true)
	}
}

panel_rank_row_fill :: proc(row: Ui_Row, t: neo.Theme) -> (fill: neo.Color, has_fill: bool, border: f32) {
	if row.kind != .Group {
		return {}, false, 0
	}
	switch row.rank {
	case 1:
		return t.danger, true, 1.2
	case 2, 3, 4:
		return t.warning, true, 1.2
	case:
		return t.paper, true, 1.0
	}
}

panel_rank_text_color :: proc(row: Ui_Row, t: neo.Theme) -> neo.Color {
	switch row.rank {
	case 1:
		return t.invalid
	case 2, 3, 4:
		return t.ink
	case:
		return t.muted
	}
}

panel_draw_popover_rows :: proc(
	scene: ^neo.Scene,
	viewport: neo.Rect,
	scroll_y: f32,
	rows: []Ui_Row,
	stats: Stat_Selection,
) {
	y := viewport.y - scroll_y
	stride := PANEL_ROW_HEIGHT + 2
	for row in rows {
		if row.kind == .Header {
			continue
		}
		row_rect := neo.Rect{viewport.x, y, viewport.w, PANEL_ROW_HEIGHT}
		y += stride
		if row_rect.y + row_rect.h < viewport.y || row_rect.y > viewport.y + viewport.h {
			continue
		}
		panel_draw_data_row(scene, row_rect, row, stats, show_spark = true)
	}
}

panel_draw_data_row :: proc(
	scene: ^neo.Scene,
	row_rect: neo.Rect,
	row: Ui_Row,
	stats: Stat_Selection,
	show_spark: bool,
) {
	t := scene.theme
	if fill, has_fill, border := panel_rank_row_fill(row, t); has_fill {
		neo.rounded_rect(scene, row_rect, fill, 6, t.outline, border)
	}
	inner := neo.Rect{row_rect.x + 6, row_rect.y, max(1, row_rect.w - 12), row_rect.h}
	cols := panel_compute_columns(inner, stats, show_spark)

	rank_color := panel_rank_text_color(row, t)
	if row.kind == .Group && row.rank > 0 {
		neo.label(scene, cols.rank, fmt.tprintf("%d", row.rank), PANEL_FONT_SIZE, rank_color, .Bold, .Right)
	}

	name_rect := cols.name
	if row.kind == .Process {
		proc_rank := neo.Rect{name_rect.x, name_rect.y, min(PANEL_PROCESS_RANK_WIDTH, name_rect.w), name_rect.h}
		neo.label(scene, proc_rank, panel_process_rank_text(row.rank), PANEL_FONT_SIZE, rank_color, .Mono, .Right)
		shift := proc_rank.w + PANEL_ROW_GAP
		name_rect = {name_rect.x + shift, name_rect.y, max(8, name_rect.w - shift), name_rect.h}
	}

	name_color := t.muted if row.kind == .Note else t.ink
	name_weight := neo.Weight.Semibold if row.kind == .Group else .Regular
	neo.label(scene, name_rect, row.name, PANEL_FONT_SIZE, name_color, name_weight, .Left)

	if stats.cpu && row.cpu != "" {
		neo.label(scene, cols.cpu, row.cpu, PANEL_FONT_SIZE, t.ink, .Mono, .Right)
	}
	if stats.gpu && row.gpu != "" {
		neo.label(scene, cols.gpu, row.gpu, PANEL_FONT_SIZE, t.ink, .Mono, .Right)
	}
	if stats.memory && row.memory != "" {
		neo.label(scene, cols.memory, row.memory, PANEL_FONT_SIZE, t.ink, .Mono, .Right)
	}
	if stats.window_cpu {
		if row.window_cpu != "" {
			neo.label(scene, cols.window_cpu, row.window_cpu, PANEL_FONT_SIZE, t.ink, .Mono, .Right)
		}
		if show_spark && len(row.spark) >= 2 {
			spark_box := neo.Rect{cols.spark.x, cols.spark.y + 3, cols.spark.w, max(4, cols.spark.h - 6)}
			neo.rounded_rect(scene, spark_box, t.track, 4)
			panel_draw_series(scene, {spark_box.x + 2, spark_box.y + 2, max(1, spark_box.w - 4), max(2, spark_box.h - 4)}, row.spark, t.focus, PANEL_SPARK_MAX_POINTS, show_baseline = false, show_peak_dot = false)
		}
	}
	if stats.window_memory && row.window_memory != "" {
		neo.label(scene, cols.window_memory, row.window_memory, PANEL_FONT_SIZE, t.ink, .Mono, .Right)
	}
}

// --------------------------------------------------------------- maximized dashboard

panel_draw_maximized_blocks :: proc(
	scene: ^neo.Scene,
	viewport: neo.Rect,
	scroll_y: f32,
	rows: []Ui_Row,
	stats: Stat_Selection,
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
		block := panel_compute_block_layout(viewport.x, y, viewport.w, len(group_rows))
		y += block.card.h + PANEL_BLOCK_GAP
		index = end

		if block.card.y + block.card.h < viewport.y || block.card.y > viewport.y + viewport.h {
			continue
		}

		// Neobrutalist card for the group block.
		neo.panel(scene, block.card, t.paper, raised = false)

		// Left column: group and process rows.
		for row, offset in group_rows {
			row_rect := neo.Rect{
				block.rows_col.x,
				block.rows_col.y + f32(offset) * PANEL_ROW_HEIGHT,
				block.rows_col.w,
				PANEL_ROW_HEIGHT,
			}
			panel_draw_data_row(scene, row_rect, row, stats, show_spark = false)
		}

		group_row := group_rows[0]
		// Middle column: CPU and Memory current + peak labels.
		panel_draw_chart_label(scene, block.label_cpu, panel_chart_cpu_text(group_row), panel_chart_peak_cpu_text(group_row))
		panel_draw_chart_label(scene, block.label_mem, panel_chart_memory_text(group_row), panel_chart_peak_memory_text(group_row))

		// Right column: chart surface + two series bands + time axis.
		neo.rounded_rect(scene, block.chart_body, t.track, 6, t.outline, 1)
		half_h := block.chart_body.h / 2
		cpu_band := neo.Rect{block.chart_body.x + 4, block.chart_body.y + 3, max(1, block.chart_body.w - 8), max(2, half_h - 4)}
		mem_band := neo.Rect{block.chart_body.x + 4, block.chart_body.y + half_h + 2, max(1, block.chart_body.w - 8), max(2, half_h - 5)}
		panel_draw_series(scene, cpu_band, group_row.spark, t.ink, PANEL_CHART_MAX_POINTS, show_baseline = true, show_peak_dot = true)
		panel_draw_series(scene, mem_band, group_row.spark_memory, t.focus, PANEL_CHART_MAX_POINTS, show_baseline = true, show_peak_dot = true)

		neo.label(scene, block.chart_axis, panel_window_text(panel_window_seconds()), 11, t.muted, .Mono, .Left)
		neo.label(scene, block.chart_axis, "now", 11, t.muted, .Mono, .Right)
	}
}

panel_draw_chart_label :: proc(scene: ^neo.Scene, bounds: neo.Rect, value, peak: string) {
	t := scene.theme
	text := fmt.tprintf("%s  %s", value, peak) if peak != "" else value
	neo.label(scene, bounds, text, 11, t.ink, .Mono, .Right, fit = true)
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

// panel_downsample_series reduces a series to at most max_points buckets using
// max-pooling so spikes and peak positions are preserved while keeping draw
// command counts bounded well below neo.MAX_DRAWS.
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
	scene: ^neo.Scene,
	bounds: neo.Rect,
	series: []f32,
	color: neo.Color,
	max_points: int,
	show_baseline: bool,
	show_peak_dot: bool,
) {
	if len(series) < 2 || bounds.w <= 1 || bounds.h <= 2 {
		return
	}
	t := scene.theme
	if show_baseline {
		neo.rounded_rect(scene, {bounds.x, bounds.y + bounds.h - 1, bounds.w, 1}, neo.with_opacity(t.outline, 0.25), 0)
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
	prev := neo.Point{bounds.x, bounds.y + bounds.h - 1 - sampled[0] * scale}
	for index in 1 ..< len(sampled) {
		x := bounds.x + bounds.w * f32(index) / f32(len(sampled) - 1)
		y := bounds.y + bounds.h - 1 - sampled[index] * scale
		next := neo.Point{x, y}
		if next != prev {
			neo.stroke_line(scene, prev, next, color, 1.5)
		}
		prev = next
	}
	if show_peak_dot {
		dot_x := bounds.x + bounds.w * f32(peak_index) / f32(len(sampled) - 1)
		dot_y := bounds.y + bounds.h - 1 - sampled[peak_index] * scale
		neo.rounded_rect(scene, {dot_x - 2.5, dot_y - 2.5, 5, 5}, color, 2.5)
	}
}

// --------------------------------------------------------------- settings modal

panel_draw_settings_view :: proc(scene: ^neo.Scene, card: neo.Rect) {
	t := scene.theme
	panel_draw_header_bar(scene, card, "Settings", .Popover, show_controls = false)

	x := card.x + 16
	w := max(1, card.w - 32)
	y := card.y + PANEL_HEADER_HEIGHT + 14

	// History window (minutes)
	neo.label(scene, {x, y, w - SETTINGS_FIELD_WIDTH - 12, SETTINGS_FIELD_HEIGHT}, "History window (minutes)", 14, t.ink, .Semibold, .Left)
	panel_draw_settings_field(
		scene,
		neo.Id(Panel_Control_Id.Settings_Window),
		{x + w - SETTINGS_FIELD_WIDTH, y, SETTINGS_FIELD_WIDTH, SETTINGS_FIELD_HEIGHT},
		"History window (minutes)",
		.Window,
	)
	y += SETTINGS_FIELD_HEIGHT + 10

	// Sample interval (seconds)
	neo.label(scene, {x, y, w - SETTINGS_FIELD_WIDTH - 12, SETTINGS_FIELD_HEIGHT}, "Sample interval (seconds)", 14, t.ink, .Semibold, .Left)
	panel_draw_settings_field(
		scene,
		neo.Id(Panel_Control_Id.Settings_Interval),
		{x + w - SETTINGS_FIELD_WIDTH, y, SETTINGS_FIELD_WIDTH, SETTINGS_FIELD_HEIGHT},
		"Sample interval (seconds)",
		.Interval,
	)
	y += SETTINGS_FIELD_HEIGHT + 14

	// Theme segmented control
	seg_w := f32(252)
	neo.label(scene, {x, y, w - seg_w - 12, SETTINGS_SEGMENT_HEIGHT}, "Theme", 14, t.ink, .Semibold, .Left)
	theme_options := [3]neo.Segment{
		{id = neo.Id(Panel_Control_Id.Settings_Theme_System), title = "System"},
		{id = neo.Id(Panel_Control_Id.Settings_Theme_Light), title = "Light"},
		{id = neo.Id(Panel_Control_Id.Settings_Theme_Dark), title = "Dark"},
	}
	selected_theme_id := neo.Id(Panel_Control_Id.Settings_Theme_System)
	switch settings.draft.theme {
	case .System: selected_theme_id = neo.Id(Panel_Control_Id.Settings_Theme_System)
	case .Light:  selected_theme_id = neo.Id(Panel_Control_Id.Settings_Theme_Light)
	case .Dark:   selected_theme_id = neo.Id(Panel_Control_Id.Settings_Theme_Dark)
	}
	neo.segmented(
		scene,
		neo.Id(Panel_Control_Id.Settings_Theme_Group),
		{x + w - seg_w, y, seg_w, SETTINGS_SEGMENT_HEIGHT},
		theme_options[:],
		selected_theme_id,
		motion = &settings.theme_motion,
		config = {title = "Theme"},
	)
	y += SETTINGS_SEGMENT_HEIGHT + 12

	// Scale control (- | 100% | +)
	scale_cur := panel_ui_scale()
	step_w := f32(34)
	val_w := f32(72)
	scale_gap := f32(6)
	scale_total_w := step_w * 2 + val_w + scale_gap * 2
	scale_x := x + w - scale_total_w
	neo.label(scene, {x, y, w - scale_total_w - 12, SETTINGS_BUTTON_HEIGHT}, "Scale", 14, t.ink, .Semibold, .Left)
	neo.button(
		scene,
		neo.Id(Panel_Control_Id.Settings_Scale_Down),
		{scale_x, y, step_w, SETTINGS_BUTTON_HEIGHT},
		"−",
		t.paper,
		disabled = scale_cur <= f32(UI_SCALE_MIN) + 0.001,
	)
	neo.button(
		scene,
		neo.Id(Panel_Control_Id.Settings_Scale_Reset),
		{scale_x + step_w + scale_gap, y, val_w, SETTINGS_BUTTON_HEIGHT},
		fmt.tprintf("%.0f%%", math.round(f64(scale_cur) * 100)),
		t.paper,
		fit = true,
	)
	neo.button(
		scene,
		neo.Id(Panel_Control_Id.Settings_Scale_Up),
		{scale_x + step_w + val_w + scale_gap * 2, y, step_w, SETTINGS_BUTTON_HEIGHT},
		"+",
		t.paper,
		disabled = scale_cur >= f32(UI_SCALE_MAX) - 0.001,
	)
	y += SETTINGS_BUTTON_HEIGHT + 14

	// Columns section
	neo.label(scene, {x, y, w, 20}, "Columns", 12, t.muted, .Bold, .Left)
	y += 24

	neo.checkbox(scene, neo.Id(Panel_Control_Id.Settings_Check_Cpu), {x, y, w, SETTINGS_CHECK_HEIGHT}, "CPU", settings.draft.show_cpu)
	y += SETTINGS_CHECK_HEIGHT + 4
	neo.checkbox(scene, neo.Id(Panel_Control_Id.Settings_Check_Gpu), {x, y, w, SETTINGS_CHECK_HEIGHT}, "GPU", settings.draft.show_gpu)
	y += SETTINGS_CHECK_HEIGHT + 4
	neo.checkbox(scene, neo.Id(Panel_Control_Id.Settings_Check_Memory), {x, y, w, SETTINGS_CHECK_HEIGHT}, "Memory", settings.draft.show_memory)
	y += SETTINGS_CHECK_HEIGHT + 4
	neo.checkbox(scene, neo.Id(Panel_Control_Id.Settings_Check_Window_Cpu), {x, y, w, SETTINGS_CHECK_HEIGHT}, "10-minute CPU average", settings.draft.show_window_cpu)
	y += SETTINGS_CHECK_HEIGHT + 4
	neo.checkbox(scene, neo.Id(Panel_Control_Id.Settings_Check_Window_Memory), {x, y, w, SETTINGS_CHECK_HEIGHT}, "10-minute memory change", settings.draft.show_window_memory)
	y += SETTINGS_CHECK_HEIGHT + 16

	// Footer: status message + Cancel / Save buttons
	save_w := f32(84)
	cancel_w := f32(84)
	btn_y := card.y + card.h - SETTINGS_BUTTON_HEIGHT - 14
	save_rect := neo.Rect{x + w - save_w, btn_y, save_w, SETTINGS_BUTTON_HEIGHT}
	cancel_rect := neo.Rect{save_rect.x - cancel_w - 8, btn_y, cancel_w, SETTINGS_BUTTON_HEIGHT}
	msg_rect := neo.Rect{x, btn_y, max(40, cancel_rect.x - x - 12), SETTINGS_BUTTON_HEIGHT}
	if settings.message != "" {
		msg_color := t.invalid if settings.message_is_error else t.muted
		neo.label(scene, msg_rect, settings.message, 13, msg_color, .Semibold, .Left, fit = true)
	}
	neo.button(scene, neo.Id(Panel_Control_Id.Settings_Cancel), cancel_rect, "Cancel", t.paper)
	neo.button(scene, neo.Id(Panel_Control_Id.Settings_Save), save_rect, "Save", t.mint)
}

panel_draw_settings_field :: proc(
	scene: ^neo.Scene,
	id: neo.Id,
	bounds: neo.Rect,
	title: string,
	field: Settings_Field,
) {
	t := scene.theme
	text := settings.texts[field]
	focused := settings.editing.active_field == settings_field_id(field)
	neo.text_field_surface(scene, id, bounds, title, invalid = settings.message_is_error, filled = len(text) > 0)

	inner := neo.Rect{bounds.x + 10, bounds.y, max(1, bounds.w - 20), bounds.h}
	if focused {
		// Draw selection highlight if any, then caret.
		sel_start, sel_end := text_input.selection_bounds(&settings.editing, text)
		if sel_end > sel_start {
			x0 := neo.label_advance(scene, text[:sel_start], 14, .Mono).? or_else 0
			x1 := neo.label_advance(scene, text[:sel_end], 14, .Mono).? or_else x0
			neo.rounded_rect(scene, {inner.x + x0, bounds.y + 6, max(2, x1 - x0), bounds.h - 12}, t.blue, 3)
		}
		caret := clamp(settings.editing.caret_byte_offset, 0, len(text))
		caret_x := neo.label_advance(scene, text[:caret], 14, .Mono).? or_else 0
		neo.rounded_rect(scene, {inner.x + caret_x, bounds.y + 6, 1.5, bounds.h - 12}, t.ink, 0)
	}
	if text != "" {
		neo.label(scene, inner, text, 14, t.ink, .Mono, .Left)
	}
}

// --------------------------------------------------------------- theme

panel_theme_for :: proc(dark: bool) -> neo.Theme {
	return neo.dark_theme() if dark else neo.default_theme()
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
