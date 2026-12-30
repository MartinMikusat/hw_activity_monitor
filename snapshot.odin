// Offscreen Metal snapshot renderer for visual verification of popover,
// maximized dashboard, and settings modal scenes in light and dark modes.

package activity_monitor

import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import stbi "vendor:stb/image"
import "hw_interface:."

SNAPSHOT_SCALE :: f32(2)

run_snapshot :: proc(out_dir: string) -> bool {
	if err := os.make_directory_all(out_dir); err != nil && err != .Exist {
		fmt.eprintln("[snapshot] could not create output directory:", out_dir, err)
		return false
	}
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("[snapshot] no Metal device available")
		return false
	}
	defer device->release()
	queue := device->newCommandQueue()
	if queue == nil {
		fmt.eprintln("[snapshot] could not create Metal command queue")
		return false
	}
	defer queue->release()

	renderer := new(hw_interface.Renderer)
	defer free(renderer)
	if !hw_interface.renderer_init(renderer, device, .BGRA8Unorm, UI_METALLIB) {
		fmt.eprintln("[snapshot] neo renderer_init failed")
		return false
	}
	defer hw_interface.renderer_destroy(renderer)

	scene := new(hw_interface.Scene)
	defer {
		hw_interface.scene_destroy(scene)
		free(scene)
	}

	rows := snapshot_sample_rows()
	m := panel_metrics_for(f32(FONT_SIZE_DEFAULT))

	// Popover light & dark (full + scrolled to show scrollbar)
	popover_h := panel_popover_height_for_rows(rows, m)
	panel.scroll = hw_interface.scroll_area_init()
	if !snapshot_render_scene(device, queue, renderer, scene, {m.panel_width, popover_h}, rows, .Popover, false, fmt.tprintf("%s/popover_light.png", out_dir)) {
		return false
	}
	panel.scroll = hw_interface.scroll_area_init()
	if !snapshot_render_scene(device, queue, renderer, scene, {m.panel_width, popover_h}, rows, .Popover, true, fmt.tprintf("%s/popover_dark.png", out_dir)) {
		return false
	}
	panel.scroll = hw_interface.scroll_area_init()
	if !snapshot_render_scene(device, queue, renderer, scene, {m.panel_width, 200}, rows, .Popover, false, fmt.tprintf("%s/popover_scroll_light.png", out_dir)) {
		return false
	}
	panel.scroll = hw_interface.scroll_area_init()
	if !snapshot_render_scene(device, queue, renderer, scene, {m.panel_width, 200}, rows, .Popover, true, fmt.tprintf("%s/popover_scroll_dark.png", out_dir)) {
		return false
	}

	// Maximized light & dark (Live)
	panel.scroll = hw_interface.scroll_area_init()
	if !snapshot_render_scene(device, queue, renderer, scene, {1200, 680}, rows, .Maximized, false, fmt.tprintf("%s/maximized_light.png", out_dir)) {
		return false
	}
	panel.scroll = hw_interface.scroll_area_init()
	if !snapshot_render_scene(device, queue, renderer, scene, {1200, 680}, rows, .Maximized, true, fmt.tprintf("%s/maximized_dark.png", out_dir)) {
		return false
	}

	// Maximized light & dark (8h overview)
	rollup_rows := snapshot_sample_rollup_rows()
	rollup_header := "8h Overview · 4 groups (2 active, 2 exited) · 7h 45m recorded"
	panel.scroll = hw_interface.scroll_area_init()
	panel_range_motion = {}
	if !snapshot_render_scene(device, queue, renderer, scene, {1200, 680}, rows, .Maximized, false, fmt.tprintf("%s/maximized_8h_light.png", out_dir), rollup_rows, rollup_header, .Hours_8) {
		return false
	}
	panel.scroll = hw_interface.scroll_area_init()
	panel_range_motion = {}
	if !snapshot_render_scene(device, queue, renderer, scene, {1200, 680}, rows, .Maximized, true, fmt.tprintf("%s/maximized_8h_dark.png", out_dir), rollup_rows, rollup_header, .Hours_8) {
		return false
	}

	// Popover light & dark (8h overview)
	popover_8h_h := panel_popover_height_for_data_rows(len(rollup_rows) * 2, m)
	panel.scroll = hw_interface.scroll_area_init()
	panel_range_motion = {}
	if !snapshot_render_scene(device, queue, renderer, scene, {m.panel_width, popover_8h_h}, rows, .Popover, false, fmt.tprintf("%s/popover_8h_light.png", out_dir), rollup_rows, rollup_header, .Hours_8) {
		return false
	}
	panel.scroll = hw_interface.scroll_area_init()
	panel_range_motion = {}
	if !snapshot_render_scene(device, queue, renderer, scene, {m.panel_width, popover_8h_h}, rows, .Popover, true, fmt.tprintf("%s/popover_8h_dark.png", out_dir), rollup_rows, rollup_header, .Hours_8) {
		return false
	}

	// Popover with frozen orphans banner light & dark
	orphans := snapshot_sample_orphans()
	popover_orphans_h := panel_popover_height_for_rows(rows, m, true)
	panel.scroll = hw_interface.scroll_area_init()
	panel_range_motion = {}
	if !snapshot_render_scene(device, queue, renderer, scene, {m.panel_width, popover_orphans_h}, rows, .Popover, false, fmt.tprintf("%s/popover_orphans_light.png", out_dir), orphans = orphans) {
		return false
	}
	panel.scroll = hw_interface.scroll_area_init()
	panel_range_motion = {}
	if !snapshot_render_scene(device, queue, renderer, scene, {m.panel_width, popover_orphans_h}, rows, .Popover, true, fmt.tprintf("%s/popover_orphans_dark.png", out_dir), orphans = orphans) {
		return false
	}

	// Settings light & dark
	settings.open = true
	settings.draft = config_defaults()
	settings.texts[.Window] = "10"
	settings.texts[.Interval] = "5"
	defer {
		settings.open = false
		settings.texts[.Window] = ""
		settings.texts[.Interval] = ""
	}
	settings.draft.theme = .Light
	settings.theme_motion = {}
	if !snapshot_render_scene(device, queue, renderer, scene, {m.panel_width, m.settings_height}, nil, .Popover, false, fmt.tprintf("%s/settings_light.png", out_dir)) {
		return false
	}
	settings.draft.theme = .Dark
	settings.theme_motion = {}
	if !snapshot_render_scene(device, queue, renderer, scene, {m.panel_width, m.settings_height}, nil, .Popover, true, fmt.tprintf("%s/settings_dark.png", out_dir)) {
		return false
	}

	fmt.printf("[snapshot] wrote 14 PNGs to %s\n", out_dir)
	return true
}

@(private="file")
snapshot_render_scene :: proc(
	device: ^MTL.Device,
	queue: ^MTL.CommandQueue,
	renderer: ^hw_interface.Renderer,
	scene: ^hw_interface.Scene,
	size: hw_interface.Point,
	rows: []Ui_Row,
	mode: Panel_Mode,
	dark: bool,
	path: string,
	rollup_rows: []Ui_Rollup_Row = nil,
	rollup_header: string = "",
	range: Panel_Range = .Live,
	orphans: Orphan_Stopped_Summary = {},
) -> bool {
	_ = NS.scoped_autoreleasepool()
	defer free_all(context.temp_allocator)
	panel_compose_scene(scene, size, rows, mode, dark, now_s = 1.0, font_size = f32(FONT_SIZE_DEFAULT), rollup_rows = rollup_rows, rollup_header = rollup_header, range = range, orphans = orphans)
	if scene.overflow {
		fmt.eprintln("[snapshot] scene overflowed for", path)
		return false
	}

	w := max(1, int(math.round(f64(size.x * SNAPSHOT_SCALE))))
	h := max(1, int(math.round(f64(size.y * SNAPSHOT_SCALE))))

	desc := MTL.TextureDescriptor_texture2DDescriptorWithPixelFormat(
		.BGRA8Unorm,
		NS.UInteger(w),
		NS.UInteger(h),
		false,
	)
	MTL.TextureDescriptor_setStorageMode(desc, .Shared)
	MTL.TextureDescriptor_setUsage(desc, {.RenderTarget, .ShaderRead})
	tex := MTL.Device_newTextureWithDescriptor_(device, desc)
	if tex == nil {
		fmt.eprintln("[snapshot] could not create render target texture")
		return false
	}
	defer tex->release()

	cmd := queue->commandBuffer()
	if cmd == nil {
		return false
	}
	pass := MTL.RenderPassDescriptor.renderPassDescriptor()
	att := pass->colorAttachments()->object(0)
	att->setTexture(tex)
	att->setLoadAction(.Clear)
	att->setStoreAction(.Store)
	att->setClearColor({0, 0, 0, 0})

	encoder := cmd->renderCommandEncoderWithDescriptor(pass)
	if encoder == nil {
		return false
	}
	ok := hw_interface.encode(renderer, scene, encoder, SNAPSHOT_SCALE, target_pixels = {uint(w), uint(h)})
	encoder->endEncoding()
	cmd->commit()
	cmd->waitUntilCompleted()
	if !ok {
		fmt.eprintln("[snapshot] hw_interface.encode failed for", path)
		return false
	}

	bytes_per_row := w * 4
	pixels := make([]u8, h * bytes_per_row, context.temp_allocator)
	region := MTL.Region{
		origin = {0, 0, 0},
		size   = {NS.UInteger(w), NS.UInteger(h), 1},
	}
	tex->getBytes(raw_data(pixels), NS.UInteger(bytes_per_row), region, 0)

	// BGRA -> RGBA in place
	for i := 0; i < len(pixels); i += 4 {
		pixels[i], pixels[i + 2] = pixels[i + 2], pixels[i]
	}

	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	written := stbi.write_png(cpath, i32(w), i32(h), 4, raw_data(pixels), c.ptrdiff_t(bytes_per_row))
	if written == 0 {
		fmt.eprintln("[snapshot] stbi.write_png failed for", path)
		return false
	}
	return true
}

@(private="file")
SNAPSHOT_CPU_1 := [?]f32{18, 24, 35, 52, 74, 96, 118, 134, 142, 128, 115, 132, 148, 139, 126, 121}
@(private="file")
SNAPSHOT_MEM_1 := [?]f32{2.1e9, 2.2e9, 2.3e9, 2.4e9, 2.6e9, 2.8e9, 2.9e9, 3.0e9, 3.1e9, 3.15e9, 3.2e9, 3.25e9}
@(private="file")
SNAPSHOT_CPU_2 := [?]f32{12, 18, 22, 19, 31, 45, 38, 29, 34, 41, 36, 33, 28, 30, 35, 32}
@(private="file")
SNAPSHOT_MEM_2 := [?]f32{1.4e9, 1.42e9, 1.45e9, 1.48e9, 1.50e9, 1.55e9, 1.53e9, 1.58e9, 1.60e9, 1.62e9}
@(private="file")
SNAPSHOT_CPU_3 := [?]f32{4, 6, 5, 9, 14, 12, 8, 7, 11, 10, 9, 8}
@(private="file")
SNAPSHOT_MEM_3 := [?]f32{620e6, 625e6, 630e6, 628e6, 635e6, 640e6, 638e6, 642e6}

@(private="file")
snapshot_sample_orphans :: proc() -> Orphan_Stopped_Summary {
	processes := make([]Orphan_Stopped_Process, 3)
	processes[0] = {pid = 8123, ppid = 1, name = "python3", detail = "python3 worker.py", memory_bytes = 1_100_000_000, start_unix = 1_700_000_000, age_seconds = 4 * 3600 + 12 * 60}
	processes[1] = {pid = 8150, ppid = 1, name = "node", detail = "node server.js", memory_bytes = 800_000_000, start_unix = 1_700_000_600, age_seconds = 3 * 3600 + 40 * 60}
	processes[2] = {pid = 8199, ppid = 1, name = "Chrome Helper", detail = "Chrome Helper (Renderer)", memory_bytes = 500_000_000, start_unix = 1_700_001_200, age_seconds = 2 * 3600 + 5 * 60}
	return {
		count = 3,
		total_memory_bytes = u64(2.4e9),
		oldest_age_seconds = 4 * 3600 + 12 * 60,
		processes = processes,
	}
}

@(private="file")
snapshot_sample_rows :: proc() -> []Ui_Row {
	rows := make([]Ui_Row, 10)
	rows[0] = {kind = .Header, name = "CPU 48% · 412 processes"}
	rows[1] = {
		kind = .Group, key = "Google Chrome", rank = 1, name = "Google Chrome (6)",
		cpu = "35%", memory = "4.8 GB", disk_write = "4.2 MB/s", window_cpu = "118%", window_memory = "+480 MB",
		cpu_rank = 2, memory_rank = 1, disk_write_rank = 2, window_cpu_rank = 1, window_memory_rank = 2,
		spark = SNAPSHOT_CPU_1[:], spark_memory = SNAPSHOT_MEM_1[:], cpu_peak = 148, memory_peak = 4_800_000_000,
	}
	rows[2] = {
		kind = .Process, key = "Google Chrome", pid = 1042, rank = 1, name = "Renderer — github.com",
		cpu = "12%", memory = "2.4 GB", disk_write = "1.8 MB/s",
		cpu_rank = 3, memory_rank = 1, disk_write_rank = 2,
	}
	rows[3] = {
		kind = .Process, key = "Google Chrome", pid = 1088, rank = 2, name = "GPU Process",
		cpu = "19%", memory = "890 MB", disk_write = "120 KB/s",
		cpu_rank = 2, memory_rank = 3, disk_write_rank = 3,
	}
	rows[4] = {
		kind = .Note, key = "Google Chrome", name = "… and 4 more",
	}
	rows[5] = {
		kind = .Group, key = "odin", rank = 2, name = "odin (2)",
		cpu = "142%", memory = "2.6 GB", disk_write = "18.6 MB/s", window_cpu = "31%", window_memory = "+1.2 GB",
		cpu_rank = 1, memory_rank = 2, disk_write_rank = 1, window_cpu_rank = 2, window_memory_rank = 1,
		spark = SNAPSHOT_CPU_2[:], spark_memory = SNAPSHOT_MEM_2[:], cpu_peak = 142, memory_peak = 2_620_000_000,
	}
	rows[6] = {
		kind = .Process, key = "odin", pid = 2410, rank = 1, name = "build hw_activity_monitor",
		cpu = "94%", memory = "1.3 GB", disk_write = "18.6 MB/s",
		cpu_rank = 1, memory_rank = 2, disk_write_rank = 1,
	}
	rows[7] = {
		kind = .Group, key = "WindowServer", rank = 3, name = "WindowServer",
		cpu = "14%", memory = "642 MB", disk_write = "0 KB/s", window_cpu = "10%", window_memory = "+180 MB",
		cpu_rank = 3, memory_rank = 3, disk_write_rank = 0, window_cpu_rank = 3, window_memory_rank = 3,
		spark = SNAPSHOT_CPU_3[:], spark_memory = SNAPSHOT_MEM_3[:], cpu_peak = 14, memory_peak = 642_000_000,
	}
	rows[8] = {
		kind = .Group, key = "Ghostty", rank = 4, name = "Ghostty",
		cpu = "6.2%", memory = "418 MB", disk_write = "48 KB/s", window_cpu = "5.4%", window_memory = "-320 MB",
		cpu_rank = 4, memory_rank = 4, disk_write_rank = 3, window_cpu_rank = 4, window_memory_rank = 0,
		spark = SNAPSHOT_CPU_3[:], spark_memory = SNAPSHOT_MEM_3[:], cpu_peak = 9, memory_peak = 418_000_000,
	}
	rows[9] = {
		kind = .Group, key = "Finder", rank = 5, name = "Finder",
		cpu = "1.4%", memory = "184 MB", disk_write = "12 KB/s", window_cpu = "1.2%", window_memory = "+12 MB",
		cpu_rank = 5, memory_rank = 5, disk_write_rank = 4, window_cpu_rank = 5, window_memory_rank = 4,
		spark = SNAPSHOT_CPU_3[:], spark_memory = SNAPSHOT_MEM_3[:], cpu_peak = 3, memory_peak = 184_000_000,
	}
	return rows
}

@(private="file")
SNAPSHOT_8H_CPU_1 := [ROLLUP_CHART_POINTS]f32{
	12, 18, 25, 42, 64, 88, 112, 148, 126, 94, 72, 68, 54, 48, 62, 74,
	85, 92, 78, 64, 52, 46, 58, 72, 88, 96, 84, 76, 62, 54, 48, 35,
}
@(private="file")
SNAPSHOT_8H_MEM_1 := [ROLLUP_CHART_POINTS]f32{
	2.1e9, 2.2e9, 2.4e9, 2.7e9, 3.0e9, 3.3e9, 3.6e9, 4.1e9, 4.2e9, 4.0e9, 3.8e9, 3.7e9, 3.6e9, 3.7e9, 3.9e9, 4.0e9,
	4.2e9, 4.4e9, 4.3e9, 4.1e9, 4.0e9, 4.1e9, 4.3e9, 4.5e9, 4.7e9, 4.8e9, 4.7e9, 4.6e9, 4.5e9, 4.6e9, 4.7e9, 4.8e9,
}
@(private="file")
SNAPSHOT_8H_CPU_2 := [ROLLUP_CHART_POINTS]f32{
	0, 0, 0, 0, 0, 0, 120, 280, 310, 240, 180, 0, 0, 0, 0, 0,
	0, 0, 95, 220, 190, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
}
@(private="file")
SNAPSHOT_8H_MEM_2 := [ROLLUP_CHART_POINTS]f32{
	0, 0, 0, 0, 0, 0, 1.4e9, 2.2e9, 2.6e9, 2.1e9, 1.8e9, 0, 0, 0, 0, 0,
	0, 0, 1.2e9, 1.9e9, 1.6e9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
}
@(private="file")
SNAPSHOT_8H_CPU_3 := [ROLLUP_CHART_POINTS]f32{
	8, 9, 11, 10, 12, 14, 15, 16, 12, 10, 9, 8, 10, 11, 13, 12,
	11, 10, 12, 14, 13, 11, 10, 12, 15, 14, 12, 11, 10, 12, 13, 14,
}
@(private="file")
SNAPSHOT_8H_MEM_3 := [ROLLUP_CHART_POINTS]f32{
	580e6, 590e6, 600e6, 605e6, 610e6, 620e6, 625e6, 630e6, 625e6, 620e6, 615e6, 610e6, 615e6, 620e6, 625e6, 630e6,
	635e6, 640e6, 638e6, 635e6, 632e6, 630e6, 634e6, 638e6, 642e6, 640e6, 638e6, 636e6, 638e6, 640e6, 641e6, 642e6,
}
@(private="file")
SNAPSHOT_8H_CPU_4 := [ROLLUP_CHART_POINTS]f32{
	0, 0, 45, 92, 118, 84, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
}
@(private="file")
SNAPSHOT_8H_MEM_4 := [ROLLUP_CHART_POINTS]f32{
	0, 0, 900e6, 1.4e9, 1.8e9, 1.5e9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
}

@(private="file")
snapshot_sample_rollup_rows :: proc() -> []Ui_Rollup_Row {
	rows := make([]Ui_Rollup_Row, 4)
	rows[0] = {
		rank = 1, name = "Google Chrome", active = true, active_count = 6,
		status_text = "Active · 6 proc · 7h 45m",
		cpu_time_text = "4h 52m", cpu_avg_text = "64%", cpu_peak_text = "148%",
		mem_avg_text = "3.9 GB", mem_peak_text = "4.8 GB", disk_write_text = "1.84 GB",
		cpu_time_rank = 1, cpu_avg_rank = 3, cpu_peak_rank = 2, mem_avg_rank = 1, mem_peak_rank = 1, disk_write_rank = 2,
		spark = SNAPSHOT_8H_CPU_1[:], spark_memory = SNAPSHOT_8H_MEM_1[:],
	}
	rows[1] = {
		rank = 2, name = "odin", active = false,
		status_text = "Exited · 2h 45m ago · ran 1h 12m",
		cpu_time_text = "2h 18m", cpu_avg_text = "192%", cpu_peak_text = "310%",
		mem_avg_text = "1.8 GB", mem_peak_text = "2.6 GB", disk_write_text = "4.62 GB",
		cpu_time_rank = 2, cpu_avg_rank = 1, cpu_peak_rank = 1, mem_avg_rank = 2, mem_peak_rank = 2, disk_write_rank = 1,
		spark = SNAPSHOT_8H_CPU_2[:], spark_memory = SNAPSHOT_8H_MEM_2[:],
	}
	rows[2] = {
		rank = 3, name = "WindowServer", active = true, active_count = 1,
		status_text = "Active · 7h 45m",
		cpu_time_text = "54m", cpu_avg_text = "11%", cpu_peak_text = "16%",
		mem_avg_text = "624 MB", mem_peak_text = "642 MB", disk_write_text = "12.4 MB",
		cpu_time_rank = 3, cpu_avg_rank = 4, cpu_peak_rank = 4, mem_avg_rank = 4, mem_peak_rank = 4, disk_write_rank = 4,
		spark = SNAPSHOT_8H_CPU_3[:], spark_memory = SNAPSHOT_8H_MEM_3[:],
	}
	rows[3] = {
		rank = 4, name = "python3", active = false,
		status_text = "Exited · 6h 15m ago · ran 48m",
		cpu_time_text = "41m", cpu_avg_text = "85%", cpu_peak_text = "118%",
		mem_avg_text = "1.4 GB", mem_peak_text = "1.8 GB", disk_write_text = "640.0 MB",
		cpu_time_rank = 4, cpu_avg_rank = 2, cpu_peak_rank = 3, mem_avg_rank = 3, mem_peak_rank = 3, disk_write_rank = 3,
		spark = SNAPSHOT_8H_CPU_4[:], spark_memory = SNAPSHOT_8H_MEM_4[:],
	}
	return rows
}

parse_f32_arg :: proc(text: string) -> (f32, bool) {
	v, ok := strconv.parse_f64(text)
	if !ok {
		return 0, false
	}
	return f32(v), true
}

@(private="file")
dev_compose_view :: proc(scene: ^hw_interface.Scene, view: string, dark: bool) -> (size: hw_interface.Point, ok: bool) {
	hw_interface.dev_enable_tracking(scene, true)
	m := panel_metrics_for(f32(FONT_SIZE_DEFAULT))
	rows := snapshot_sample_rows()
	rollup_rows := snapshot_sample_rollup_rows()
	rollup_header := "8h Overview · 4 groups (2 active, 2 exited) · 7h 45m recorded"
	panel.scroll = hw_interface.scroll_area_init()
	panel_range_motion = {}
	settings.open = false

	switch view {
	case "", "popover":
		size = {m.panel_width, panel_popover_height_for_rows(rows, m)}
		panel_compose_scene(scene, size, rows, .Popover, dark, now_s = 1.0, font_size = f32(FONT_SIZE_DEFAULT))
	case "popover_orphans":
		size = {m.panel_width, panel_popover_height_for_rows(rows, m, true)}
		panel_compose_scene(scene, size, rows, .Popover, dark, now_s = 1.0, font_size = f32(FONT_SIZE_DEFAULT), orphans = snapshot_sample_orphans())
	case "maximized":
		size = {1200, 680}
		panel_compose_scene(scene, size, rows, .Maximized, dark, now_s = 1.0, font_size = f32(FONT_SIZE_DEFAULT))
	case "maximized_8h":
		size = {1200, 680}
		panel_compose_scene(scene, size, rows, .Maximized, dark, now_s = 1.0, font_size = f32(FONT_SIZE_DEFAULT), rollup_rows = rollup_rows, rollup_header = rollup_header, range = .Hours_8)
	case "popover_8h":
		h := panel_popover_height_for_data_rows(len(rollup_rows) * 2, m)
		size = {m.panel_width, h}
		panel_compose_scene(scene, size, rows, .Popover, dark, now_s = 1.0, font_size = f32(FONT_SIZE_DEFAULT), rollup_rows = rollup_rows, rollup_header = rollup_header, range = .Hours_8)
	case "settings":
		settings.open = true
		settings.draft = config_defaults()
		settings.draft.theme = .Dark if dark else .Light
		settings.texts[.Window] = "10"
		settings.texts[.Interval] = "5"
		settings.theme_motion = {}
		size = {m.panel_width, m.settings_height}
		panel_compose_scene(scene, size, nil, .Popover, dark, now_s = 1.0, font_size = f32(FONT_SIZE_DEFAULT))
		settings.open = false
		settings.texts[.Window] = ""
		settings.texts[.Interval] = ""
	case:
		fmt.eprintln("[dev-capture] unknown view:", view)
		return {}, false
	}
	if scene.overflow {
		fmt.eprintln("[dev-capture] scene overflowed for view:", view)
		return {}, false
	}
	return size, true
}

@(private="file")
dev_sanitize_filename :: proc(id: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for i in 0 ..< len(id) {
		ch := id[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.' {
			strings.write_byte(&b, ch)
		} else {
			strings.write_byte(&b, '_')
		}
	}
	if strings.builder_len(b) == 0 {
		strings.write_string(&b, "full")
	}
	return strings.to_string(b)
}

run_dev_list_ids :: proc(view: string, dark: bool) -> bool {
	scene := new(hw_interface.Scene)
	defer {
		hw_interface.scene_destroy(scene)
		free(scene)
	}
	if _, ok := dev_compose_view(scene, view, dark); !ok {
		return false
	}
	json_text := hw_interface.dev_list_components_json(scene)
	defer delete(json_text)
	fmt.println(json_text)
	return true
}

run_dev_capture :: proc(spec, out_dir, view: string, dark: bool, pad_pt, scale: f32, apply_edits: string = "", dev_overlay_id: string = "") -> bool {
	target_dir := out_dir if out_dir != "" else "/tmp/hw_activity_monitor_capture"
	if err := os.make_directory_all(target_dir); err != nil && err != .Exist {
		fmt.eprintln("[dev-capture] could not create output dir:", target_dir, err)
		return false
	}
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("[dev-capture] no Metal device available")
		return false
	}
	defer device->release()
	queue := device->newCommandQueue()
	if queue == nil {
		fmt.eprintln("[dev-capture] could not create Metal command queue")
		return false
	}
	defer queue->release()
	renderer := new(hw_interface.Renderer)
	defer free(renderer)
	if !hw_interface.renderer_init(renderer, device, .BGRA8Unorm, UI_METALLIB) {
		fmt.eprintln("[dev-capture] renderer_init failed")
		return false
	}
	defer hw_interface.renderer_destroy(renderer)

	scene := new(hw_interface.Scene)
	defer {
		hw_interface.scene_destroy(scene)
		free(scene)
	}
	if apply_edits != "" {
		if _, loaded_ok := hw_interface.dev_load_overrides_file(scene, apply_edits); !loaded_ok {
			fmt.eprintln("[dev-capture] failed to load edits file:", apply_edits)
			return false
		}
	}
	if dev_overlay_id != "" {
		hw_interface.dev_set_active(scene, true)
		scene.dev.selected_id = dev_overlay_id
	}
	if _, ok := dev_compose_view(scene, view, dark); !ok {
		return false
	}

	requests := make([dynamic]hw_interface.Dev_Capture_Request, context.temp_allocator)
	if spec == "all" || spec == "full" {
		out_path := fmt.tprintf("%s/%s_%s.png", target_dir, view if view != "" else "popover", "dark" if dark else "light")
		append(&requests, hw_interface.Dev_Capture_Request{target_id = "", out_path = out_path, pad_pt = 0})
	} else {
		for raw_id in strings.split(spec, ",", context.temp_allocator) {
			id := strings.trim_space(raw_id)
			if id == "" {
				continue
			}
			fname := dev_sanitize_filename(id)
			out_path := fmt.tprintf("%s/%s.png", target_dir, fname)
			append(&requests, hw_interface.Dev_Capture_Request{target_id = id, out_path = out_path, pad_pt = pad_pt})
		}
	}
	if len(requests) == 0 {
		fmt.eprintln("[dev-capture] no valid capture targets in:", spec)
		return false
	}
	captured, ok := hw_interface.dev_capture_batch(device, queue, renderer, scene, requests[:], scale)
	if !ok || captured == 0 {
		fmt.eprintln("[dev-capture] capture failed (captured=", captured, "of", len(requests), ")")
		return false
	}
	fmt.printf("[dev-capture] captured %d PNG(s) to %s\n", captured, target_dir)
	return true
}
