// Offscreen Metal snapshot renderer for visual verification of popover,
// maximized dashboard, and settings modal scenes in light and dark modes.

package activity_monitor

import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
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
	queue := device->newCommandQueue()
	if queue == nil {
		fmt.eprintln("[snapshot] could not create Metal command queue")
		return false
	}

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

	// Maximized light & dark
	panel.scroll = hw_interface.scroll_area_init()
	if !snapshot_render_scene(device, queue, renderer, scene, {1200, 680}, rows, .Maximized, false, fmt.tprintf("%s/maximized_light.png", out_dir)) {
		return false
	}
	panel.scroll = hw_interface.scroll_area_init()
	if !snapshot_render_scene(device, queue, renderer, scene, {1200, 680}, rows, .Maximized, true, fmt.tprintf("%s/maximized_dark.png", out_dir)) {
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

	fmt.printf("[snapshot] wrote 6 PNGs to %s\n", out_dir)
	return true
}

@(private="file")
panel_popover_height_for_rows :: proc(rows: []Ui_Row, m: Panel_Metrics) -> f32 {
	data_rows := 0
	for row in rows {
		if row.kind != .Header {
			data_rows += 1
		}
	}
	if data_rows == 0 {
		data_rows = 1
	}
	chrome := m.header_height + m.labels_height + m.pad_y * 2 + 12
	return clamp(chrome + f32(data_rows) * m.row_stride, m.min_height, m.max_height)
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
) -> bool {
	defer free_all(context.temp_allocator)
	panel_compose_scene(scene, size, rows, mode, dark, now_s = 1.0, font_size = f32(FONT_SIZE_DEFAULT))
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
snapshot_sample_rows :: proc() -> []Ui_Row {
	cfg := config_defaults()
	rows := make([]Ui_Row, 10)
	rows[0] = {kind = .Header, name = "CPU 48% · 412 processes"}
	rows[1] = {
		kind = .Group, key = "Google Chrome", rank = 1, name = "Google Chrome (6)",
		cpu = "142%", memory = "4.8 GB", window_cpu = "118%", window_memory = "+1.2 GB",
		cpu_tone = ui_cpu_tone(142, cfg), memory_tone = ui_memory_tone(4800 << 20, cfg),
		window_cpu_tone = ui_cpu_tone(118, cfg), window_memory_tone = ui_memory_delta_tone(1200 << 20, cfg),
		spark = SNAPSHOT_CPU_1[:], spark_memory = SNAPSHOT_MEM_1[:], cpu_peak = 148, memory_peak = 4_800_000_000,
	}
	rows[2] = {
		kind = .Process, key = "Google Chrome", pid = 1042, rank = 1, name = "Renderer — github.com",
		cpu = "76%", memory = "2.4 GB",
		cpu_tone = ui_cpu_tone(76, cfg), memory_tone = ui_memory_tone(2400 << 20, cfg),
	}
	rows[3] = {
		kind = .Process, key = "Google Chrome", pid = 1088, rank = 2, name = "GPU Process",
		cpu = "41%", memory = "890 MB",
		cpu_tone = ui_cpu_tone(41, cfg), memory_tone = ui_memory_tone(890 << 20, cfg),
	}
	rows[4] = {
		kind = .Note, key = "Google Chrome", name = "… and 4 more",
	}
	rows[5] = {
		kind = .Group, key = "odin", rank = 2, name = "odin (2)",
		cpu = "35%", memory = "2.6 GB", window_cpu = "31%", window_memory = "+480 MB",
		cpu_tone = ui_cpu_tone(35, cfg), memory_tone = ui_memory_tone(2600 << 20, cfg),
		window_cpu_tone = ui_cpu_tone(31, cfg), window_memory_tone = ui_memory_delta_tone(480 << 20, cfg),
		spark = SNAPSHOT_CPU_2[:], spark_memory = SNAPSHOT_MEM_2[:], cpu_peak = 45, memory_peak = 2_620_000_000,
	}
	rows[6] = {
		kind = .Process, key = "odin", pid = 2410, rank = 1, name = "build hw_activity_monitor",
		cpu = "31%", memory = "1.3 GB",
		cpu_tone = ui_cpu_tone(31, cfg), memory_tone = ui_memory_tone(1300 << 20, cfg),
	}
	rows[7] = {
		kind = .Group, key = "WindowServer", rank = 3, name = "WindowServer",
		cpu = "14%", memory = "642 MB", window_cpu = "10%", window_memory = "+180 MB",
		cpu_tone = ui_cpu_tone(14, cfg), memory_tone = ui_memory_tone(642 << 20, cfg),
		window_cpu_tone = ui_cpu_tone(10, cfg), window_memory_tone = ui_memory_delta_tone(180 << 20, cfg),
		spark = SNAPSHOT_CPU_3[:], spark_memory = SNAPSHOT_MEM_3[:], cpu_peak = 14, memory_peak = 642_000_000,
	}
	rows[8] = {
		kind = .Group, key = "Ghostty", rank = 4, name = "Ghostty",
		cpu = "6.2%", memory = "418 MB", window_cpu = "5.4%", window_memory = "-320 MB",
		cpu_tone = ui_cpu_tone(6.2, cfg), memory_tone = ui_memory_tone(418 << 20, cfg),
		window_cpu_tone = ui_cpu_tone(5.4, cfg), window_memory_tone = ui_memory_delta_tone(-(320 << 20), cfg),
		spark = SNAPSHOT_CPU_3[:], spark_memory = SNAPSHOT_MEM_3[:], cpu_peak = 9, memory_peak = 418_000_000,
	}
	rows[9] = {
		kind = .Group, key = "Finder", rank = 5, name = "Finder",
		cpu = "1.4%", memory = "184 MB", window_cpu = "1.2%", window_memory = "0 MB",
		cpu_tone = ui_cpu_tone(1.4, cfg), memory_tone = ui_memory_tone(184 << 20, cfg),
		window_cpu_tone = ui_cpu_tone(1.2, cfg), window_memory_tone = ui_memory_delta_tone(0, cfg),
		spark = SNAPSHOT_CPU_3[:], spark_memory = SNAPSHOT_MEM_3[:], cpu_peak = 3, memory_peak = 184_000_000,
	}
	return rows
}
