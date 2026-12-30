// The panel window: a borderless, non-activating NSPanel whose content view is
// a bare CAMetalLayer. All pixels come from panel.odin (via hw_interface);
// this file owns the surface, the input events, docked-mode window behavior,
// and the display-link clock.
//
// The display link stays paused unless a neo spring animation or scroll is
// active, so an idle panel costs nothing.

package activity_monitor

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:sync"
import "core:time"
import NS "core:sys/darwin/Foundation"
import objc "core:sys/darwin/ObjectiveC"
import AK "vendor:darwin/AppKit"
import "hw_interface:."
import QC "vendor:darwin/QuartzCore"
import MTL "vendor:darwin/Metal"

PANEL_WINDOW_LEVEL_FLOATING :: 3
PANEL_WINDOW_LEVEL_STATUS :: 25
PANEL_ANCHOR_GAP :: f64(6)
PANEL_SCREEN_MARGIN :: f64(8)
PANEL_SCROLL_SETTLE_SECONDS :: f64(0.35)
NSEVENT_KEY_ESCAPE :: u16(53)
NSEVENT_KEY_E :: u16(14)

panel_ns :: proc(x, y, width, height: f64) -> NS.Rect {
	return {{NS.Float(x), NS.Float(y)}, {NS.Float(width), NS.Float(height)}}
}

// panel_docked keeps the panel open when clicking away to other windows,
// floats it above normal windows, and lets the operator drag it by the header.
panel_docked: bool

Panel_Window :: struct {
	window:                ^AK.Panel,
	view:                  ^AK.View,
	controller:            ^NS.Object,
	display_link:          hw_interface.Display_Link,
	visible:               bool,
	scroll_until:          f64,
	pointer:               hw_interface.Point, // top-left origin in points
	pointer_valid:         bool,
	pointer_down:          bool,
	// Docked-mode window dragging and remembered screen position.
	docked_position_valid: bool,
	docked_origin:         Point,
	dragging_window:       bool,
	drag_start_mouse:      Point,
	drag_start_origin:     Point,
}

panel_window: Panel_Window

panel_visible_atomic: bool

panel_is_visible :: proc() -> bool {
	return sync.atomic_load(&panel_visible_atomic)
}

panel_add_method :: proc(class: objc.Class, name: cstring, imp: rawptr, types: cstring) -> bool {
	return bool(objc.class_addMethod(class, objc.sel_registerName(name), auto_cast imp, types))
}

panel_clock_origin: time.Tick
panel_clock_started: bool

panel_now_s :: proc() -> f64 {
	now := time.tick_now()
	if !panel_clock_started {
		panel_clock_origin = now
		panel_clock_started = true
	}
	return time.duration_seconds(time.tick_diff(panel_clock_origin, now))
}

// panel_should_hide_on_resign_key reports whether losing key focus should
// dismiss the panel. Docked mode keeps the panel visible while working in other
// windows.
panel_should_hide_on_resign_key :: proc(visible, docked: bool) -> bool {
	return visible && !docked
}

// panel_apply_docked_window_style updates the NSPanel level and space behavior
// to match the current docked state.
panel_apply_docked_window_style :: proc() {
	window := panel_window.window
	if window == nil {
		return
	}
	msg_void_bool(window, sel_registerName("setHidesOnDeactivate:"), false)
	if panel_docked {
		msg_void_i(window, sel_registerName("setLevel:"), PANEL_WINDOW_LEVEL_FLOATING)
		msg_void_i(
			window,
			sel_registerName("setCollectionBehavior:"),
			int(transmute(NS.UInteger)AK.WindowCollectionBehavior{.CanJoinAllSpaces, .FullScreenAuxiliary}),
		)
	} else {
		msg_void_i(window, sel_registerName("setLevel:"), PANEL_WINDOW_LEVEL_STATUS)
		msg_void_i(
			window,
			sel_registerName("setCollectionBehavior:"),
			int(transmute(NS.UInteger)AK.WindowCollectionBehavior{.Transient, .FullScreenAuxiliary}),
		)
	}
}

panel_set_docked :: proc(docked: bool) {
	if panel_docked == docked {
		return
	}
	panel_docked = docked
	panel_window.dragging_window = false
	if !docked {
		panel_window.docked_position_valid = false
	} else if panel_window.window != nil {
		frame := panel_window.window->frame()
		panel_window.docked_origin = {f64(frame.origin.x), f64(frame.origin.y)}
		panel_window.docked_position_valid = true
	}
	panel_apply_docked_window_style()
	if !docked && panel_window.visible {
		panel_window_position()
	}
	panel_mark_dirty()
}

panel_toggle_docked :: proc() {
	panel_set_docked(!panel_docked)
}

// --------------------------------------------------------------- lifecycle

panel_window_init :: proc() -> bool {
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("[panel] no Metal device")
		return false
	}
	queue := device->newCommandQueue()
	if queue == nil {
		fmt.eprintln("[panel] no command queue")
		return false
	}

	controller := panel_make_controller()
	if controller == nil {
		return false
	}
	panel_window.controller = controller

	view_class := objc.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), "ActivityMonitorPanelView", 0)
	if view_class == nil {
		return false
	}
	if !panel_add_method(view_class, "acceptsFirstResponder", rawptr(panel_accepts_first_responder), "B@:") ||
	   !panel_add_method(view_class, "acceptsFirstMouse:", rawptr(panel_accepts_first_mouse), "B@:@") ||
	   !panel_add_method(view_class, "scrollWheel:", rawptr(panel_scroll_callback), "v@:@") ||
	   !panel_add_method(view_class, "keyDown:", rawptr(panel_key_callback), "v@:@") ||
	   !panel_add_method(view_class, "keyUp:", rawptr(panel_key_up_callback), "v@:@") ||
	   !panel_add_method(view_class, "mouseDown:", rawptr(panel_mouse_down_callback), "v@:@") ||
	   !panel_add_method(view_class, "mouseUp:", rawptr(panel_mouse_up_callback), "v@:@") ||
	   !panel_add_method(view_class, "mouseDragged:", rawptr(panel_mouse_dragged_callback), "v@:@") ||
	   !panel_add_method(view_class, "mouseMoved:", rawptr(panel_mouse_moved_callback), "v@:@") {
		return false
	}
	objc.objc_registerClassPair(view_class)

	window_class := objc.objc_allocateClassPair(intrinsics.objc_find_class("NSPanel"), "ActivityMonitorPanel", 0)
	if window_class == nil {
		return false
	}
	if !panel_add_method(window_class, "canBecomeKeyWindow", rawptr(panel_can_become_key), "B@:") {
		return false
	}
	objc.objc_registerClassPair(window_class)

	// Borderless + NonactivatingPanel: takes key focus for keyboard input and
	// outside-click dismissal without activating the app.
	style := AK.WindowStyleMask{.NonactivatingPanel}
	frame := NS.Rect{{0, 0}, {PANEL_WIDTH, PANEL_MIN_HEIGHT}}
	window := (^AK.Panel)(objc.class_createInstance(window_class, 0))
	window = (^AK.Panel)(window->initWithContentRect(frame, style, .Buffered, false))
	if window == nil {
		fmt.eprintln("[panel] could not create the panel window")
		return false
	}
	panel_window.window = window
	panel.window = window

	msg_void_bool(window, sel_registerName("setOpaque:"), false)
	msg_void_bool(window, sel_registerName("setAcceptsMouseMovedEvents:"), true)
	msg_void_id(window, sel_registerName("setBackgroundColor:"), msg_id0(objc_getClass("NSColor"), sel_registerName("clearColor")))
	msg_void_bool(window, sel_registerName("setHasShadow:"), false)
	msg_void_bool(window, sel_registerName("setMovable:"), false)
	msg_void_bool(window, sel_registerName("setReleasedWhenClosed:"), false)
	// NSWindowAnimationBehaviorNone: appear and disappear immediately.
	msg_void_i(window, sel_registerName("setAnimationBehavior:"), 2)
	panel_apply_docked_window_style()

	view := (^AK.View)(objc.class_createInstance(view_class, 0))
	if view == nil {
		return false
	}
	view = view->initWithFrame({{0, 0}, frame.size})
	if view == nil {
		return false
	}
	panel_window.view = view
	panel.view = view
	window->setContentView(view)
	view->setWantsLayer(true)

	layer := QC.MetalLayer.layer()
	if layer == nil {
		return false
	}
	layer->setDevice(device)
	layer->setPixelFormat(.BGRA8Unorm)
	layer->setFramebufferOnly(true)
	msg_void_bool(layer, sel_registerName("setOpaque:"), false)
	view->setLayer(layer)

	if !panel_setup_renderer(layer, device, queue) {
		return false
	}

	delegate := panel_make_delegate()
	if delegate == nil {
		return false
	}
	window->setDelegate((^AK.WindowDelegate)(delegate))

	if !hw_interface.display_link_start(&panel_window.display_link, rawptr(view), rawptr(controller), "panelFrame:") {
		fmt.eprintln("[panel] the display link did not start")
		return false
	}
	hw_interface.display_link_set_paused(&panel_window.display_link, true)
	return true
}

panel_make_controller :: proc() -> ^NS.Object {
	class := objc.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), "ActivityMonitorPanelController", 0)
	if class == nil {
		return nil
	}
	if !panel_add_method(class, "panelFrame:", rawptr(panel_frame_callback), "v@:@") ||
	   !panel_add_method(class, "togglePanel:", rawptr(panel_toggle_callback), "v@:@") ||
	   !panel_add_method(class, "toggleDocked:", rawptr(panel_toggle_docked_callback), "v@:@") ||
	   !panel_add_method(class, "openSettings:", rawptr(panel_open_settings_callback), "v@:@") ||
	   !panel_add_method(class, "checkForUpdates:", rawptr(panel_check_updates_callback), "v@:@") ||
	   !panel_add_method(class, "quitApp:", rawptr(panel_quit_callback), "v@:@") {
		return nil
	}
	objc.objc_registerClassPair(class)
	return (^NS.Object)(objc.class_createInstance(class, 0))
}

panel_make_delegate :: proc() -> ^NS.Object {
	class := objc.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), "ActivityMonitorPanelDelegate", 0)
	if class == nil {
		return nil
	}
	if !panel_add_method(class, "windowDidResignKey:", rawptr(panel_window_did_resign_key), "v@:@") {
		return nil
	}
	objc.objc_registerClassPair(class)
	return (^NS.Object)(objc.class_createInstance(class, 0))
}

// ------------------------------------------------------------------ layout

panel_window_set_frame :: proc(width, height: f32) {
	window := panel_window.window
	if window == nil {
		return
	}
	panel_window_position()
	frame := window->frame()
	frame = panel_ns(
		f64(frame.origin.x),
		f64(frame.origin.y),
		f64(width),
		f64(height),
	)
	window->setFrame(frame, true)
	panel_sync_layer(width, height)
}

// panel_window_position puts the panel under the status item, centered on the
// icon and clamped to the screen — or keeps the user's docked position when
// docked in popover mode.
panel_window_position :: proc() {
	window := panel_window.window
	if window == nil {
		return
	}
	screen: ^AK.Screen
	if panel_docked || panel_window.docked_position_valid || panel_window.visible {
		screen = cast(^AK.Screen)msg_id0(window, sel_registerName("screen"))
	}
	if screen == nil && ui_state.button != nil {
		button_window := msg_id0(ui_state.button, sel_registerName("window"))
		if button_window != nil {
			screen = cast(^AK.Screen)msg_id0(button_window, sel_registerName("screen"))
		}
	}
	if screen == nil {
		screen = AK.Screen.mainScreen()
	}
	visible := screen != nil ? screen->visibleFrame() : panel_ns(0, 0, 1440, 900)

	visible_min_x := f64(visible.origin.x)
	visible_min_y := f64(visible.origin.y)
	visible_max_x := visible_min_x + f64(visible.size.width)
	visible_max_y := visible_min_y + f64(visible.size.height)

	width := f64(panel.width)
	height := f64(panel.height)
	if panel_mode == .Maximized {
		x := visible_min_x + (f64(visible.size.width) - width) / 2
		y := visible_min_y + (f64(visible.size.height) - height) / 2
		window->setFrame(panel_ns(x, y, width, height), false)
		panel_sync_layer(panel.width, panel.height)
		return
	}
	if panel_docked && panel_window.docked_position_valid {
		x := clamp(panel_window.docked_origin.x, visible_min_x + PANEL_SCREEN_MARGIN, max(visible_min_x + PANEL_SCREEN_MARGIN, visible_max_x - width - PANEL_SCREEN_MARGIN))
		y := clamp(panel_window.docked_origin.y, visible_min_y + PANEL_SCREEN_MARGIN, max(visible_min_y + PANEL_SCREEN_MARGIN, visible_max_y - height - PANEL_SCREEN_MARGIN))
		panel_window.docked_origin = {x, y}
		window->setFrame(panel_ns(x, y, width, height), false)
		panel_sync_layer(panel.width, panel.height)
		return
	}
	button_rect := ui_status_button_screen_rect()
	center_x := f64(button_rect.origin.x) + f64(button_rect.size.width) / 2
	x := center_x - width / 2
	x = min(max(x, visible_min_x + PANEL_SCREEN_MARGIN), visible_max_x - width - PANEL_SCREEN_MARGIN)
	y := f64(button_rect.origin.y) - PANEL_ANCHOR_GAP - height
	if y < visible_min_y {
		y = f64(button_rect.origin.y + button_rect.size.height) + PANEL_ANCHOR_GAP
	}
	window->setFrame(panel_ns(x, y, width, height), false)
	panel_sync_layer(panel.width, panel.height)
}

// --------------------------------------------------------------- animation

panel_window_toggle :: proc() {
	if panel_window.visible {
		panel_window_hide()
		return
	}
	panel_window_show()
}

panel_window_show :: proc() {
	window := panel_window.window
	if window == nil {
		return
	}
	if ui_state.snapshot != nil && ui_state.snapshot.config.row_order == .Live {
		ui_sort_now()
	}
	panel_apply_docked_window_style()
	panel_sync_size(force = true)
	panel_window_position()
	panel_window.visible = true
	sync.atomic_store(&panel_visible_atomic, true)
	panel_draw(force = true)
	msg_void0(window, sel_registerName("makeKeyAndOrderFront:"))
	panel_draw()
	if panel_window.view != nil {
		_ = window->makeFirstResponder((^AK.Responder)(panel_window.view))
	}
	panel_check_geometry("show")
}

panel_window_hide :: proc() {
	if !panel_window.visible {
		return
	}
	panel_window.pointer_valid = false
	panel_window.pointer_down = false
	panel_window.dragging_window = false
	panel_window.visible = false
	sync.atomic_store(&panel_visible_atomic, false)
	hw_interface.display_link_set_paused(&panel_window.display_link, true)
	msg_void_id(panel_window.window, sel_registerName("orderOut:"), nil)
	if settings.open {
		settings_close()
	}
	panel_check_geometry("hide")
}

panel_window_wake_display_link :: proc() {
	if !panel_window.visible {
		return
	}
	hw_interface.display_link_set_paused(&panel_window.display_link, false)
}

panel_window_begin_scrolling :: proc() {
	panel_window.scroll_until = panel_now_s() + PANEL_SCROLL_SETTLE_SECONDS
	panel_window_wake_display_link()
}

// panel_tick redraws while neo animations or scroll settling are active, then
// pauses the display link once settled.
panel_tick :: proc(timestamp: f64) {
	panel_draw()

	if !hw_interface.animations_active(&panel.scene) && timestamp >= panel_window.scroll_until {
		hw_interface.display_link_set_paused(&panel_window.display_link, true)
	}
}

// --------------------------------------------------------------- callbacks

panel_frame_callback :: proc "c" (self: NS.id, cmd: NS.SEL, timer: NS.id) {
	context = runtime.default_context()
	panel_tick(panel_now_s())
}

panel_toggle_callback :: proc "c" (self: NS.id, cmd: NS.SEL, sender: NS.id) {
	context = runtime.default_context()
	app := msg_id0(objc_getClass("NSApplication"), sel_registerName("sharedApplication"))
	event := app == nil ? nil : msg_id0(app, sel_registerName("currentEvent"))
	if event != nil {
		event_type := AK.Event_type((^AK.Event)(event))
		if event_type == .RightMouseUp || event_type == .RightMouseDown {
			status_menu_show(sender, event)
			return
		}
	}
	panel_window_toggle()
}

panel_event_point :: proc(event: ^AK.Event) -> (hw_interface.Point, bool) {
	view := panel_window.view
	if view == nil {
		return {}, false
	}
	in_window := event->locationInWindow()
	in_view := view->convertPoint_fromView(in_window, nil)
	return {f32(in_view.x), panel.height - f32(in_view.y)}, true
}

panel_scroll_callback :: proc "c" (self: NS.id, cmd: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	point, ok := panel_event_point(event)
	if !ok {
		return
	}
	delta_x := event->scrollingDeltaX()
	delta_y := event->scrollingDeltaY()
	// AppKit scrollingDeltaY is positive when scrolling up (content moves down),
	// whereas hw_interface.Scroll_Area offset increases downward.
	panel_handle_scroll(point, {-f32(delta_x), -f32(delta_y)})
	panel_window_begin_scrolling()
}

panel_mouse_down_callback :: proc "c" (self: NS.id, cmd: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	point, ok := panel_event_point(event)
	if !ok {
		return
	}
	panel_window.pointer = point
	panel_window.pointer_valid = true
	panel_window.pointer_down = true
	if !panel.scene.dev.active && panel_docked && panel_mode == .Popover && panel_point_in_header_drag_area(point) {
		panel_window.dragging_window = true
		panel_window.drag_start_mouse = msg_point_0(objc_getClass("NSEvent"), sel_registerName("mouseLocation"))
		frame := panel_window.window->frame()
		panel_window.drag_start_origin = {f64(frame.origin.x), f64(frame.origin.y)}
		return
	}
	modifiers := event->modifierFlags()
	panel_handle_neo_event({
		kind               = .Pointer_Down,
		point              = point,
		pointer_kind       = .Mouse,
		shifted            = .Shift in modifiers,
		optioned           = .Option in modifiers,
		command_or_control = (.Command in modifiers) || (.Control in modifiers),
	})
}

panel_mouse_up_callback :: proc "c" (self: NS.id, cmd: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	point, ok := panel_event_point(event)
	if !ok {
		return
	}
	panel_window.pointer = point
	panel_window.pointer_valid = true
	panel_window.pointer_down = false
	if panel_window.dragging_window {
		panel_window.dragging_window = false
		return
	}
	panel_handle_neo_event({kind = .Pointer_Up, point = point, pointer_kind = .Mouse})
}

panel_mouse_dragged_callback :: proc "c" (self: NS.id, cmd: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	if panel_window.dragging_window && panel_window.window != nil {
		mouse := msg_point_0(objc_getClass("NSEvent"), sel_registerName("mouseLocation"))
		origin := Point{
			panel_window.drag_start_origin.x + (mouse.x - panel_window.drag_start_mouse.x),
			panel_window.drag_start_origin.y + (mouse.y - panel_window.drag_start_mouse.y),
		}
		panel_window.docked_origin = origin
		panel_window.docked_position_valid = true
		msg_void_point(panel_window.window, sel_registerName("setFrameOrigin:"), origin)
		return
	}
	point, ok := panel_event_point(event)
	if !ok {
		return
	}
	panel_window.pointer = point
	panel_window.pointer_valid = true
	panel_window.pointer_down = true
	modifiers := event->modifierFlags()
	panel_handle_neo_event({
		kind               = .Move,
		point              = point,
		pointer_kind       = .Mouse,
		shifted            = .Shift in modifiers,
		optioned           = .Option in modifiers,
		command_or_control = (.Command in modifiers) || (.Control in modifiers),
	})
}

panel_mouse_moved_callback :: proc "c" (self: NS.id, cmd: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	point, ok := panel_event_point(event)
	if !ok {
		return
	}
	panel_window.pointer = point
	panel_window.pointer_valid = true
	panel_handle_neo_event({kind = .Move, point = point, pointer_kind = .Mouse})
}

panel_map_neo_key :: proc(key_code: u16, shifted: bool) -> hw_interface.Key {
	switch key_code {
	case 48: return .Backtab if shifted else .Tab
	case 49: return .Space
	case 36: return .Return
	case 53: return .Escape
	case 123: return .Left
	case 124: return .Right
	case 126: return .Up
	case 125: return .Down
	case 115: return .Home
	case 119: return .End
	case 116: return .Shift_Page_Up if shifted else .Page_Up
	case 121: return .Shift_Page_Down if shifted else .Page_Down
	case 51: return .Backspace
	case 117: return .Delete
	}
	return .None
}

panel_key_callback :: proc "c" (self: NS.id, cmd: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	if settings_key(event) {
		return
	}
	modifiers := event->modifierFlags()
	key_code := event->keyCode()
	if key_code == NSEVENT_KEY_E && (.Command in modifiers) && (.Shift in modifiers) {
		hw_interface.dev_set_export_path(&panel.scene, ".dev-edits.json")
		_ = hw_interface.dev_toggle(&panel.scene)
		panel_mark_dirty()
		return
	}
	if key_code == NSEVENT_KEY_ESCAPE && !panel.scene.dev.active {
		if !panel_docked {
			panel_window_hide()
		}
		return
	}
	neo_key := panel_map_neo_key(key_code, .Shift in modifiers)
	if neo_key != .None {
		panel_handle_neo_event({
			kind               = .Key_Down,
			key                = neo_key,
			shifted            = .Shift in modifiers,
			optioned           = .Option in modifiers,
			command_or_control = (.Command in modifiers) || (.Control in modifiers),
		})
	}
}

panel_key_up_callback :: proc "c" (self: NS.id, cmd: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	modifiers := event->modifierFlags()
	neo_key := panel_map_neo_key(event->keyCode(), .Shift in modifiers)
	if neo_key != .None {
		panel_handle_neo_event({
			kind               = .Key_Up,
			key                = neo_key,
			shifted            = .Shift in modifiers,
			optioned           = .Option in modifiers,
			command_or_control = (.Command in modifiers) || (.Control in modifiers),
		})
	}
}

panel_accepts_first_responder :: proc "c" (self: NS.id, cmd: NS.SEL) -> bool {
	return true
}

panel_accepts_first_mouse :: proc "c" (self: NS.id, cmd: NS.SEL, event: NS.id) -> bool {
	return true
}

panel_can_become_key :: proc "c" (self: NS.id, cmd: NS.SEL) -> bool {
	return true
}

panel_window_did_resign_key :: proc "c" (self: NS.id, cmd: NS.SEL, notification: NS.id) {
	context = runtime.default_context()
	if panel_should_hide_on_resign_key(panel_window.visible, panel_docked) {
		panel_window_hide()
		return
	}
	if panel_window.visible {
		panel_window.pointer_down = false
		panel_window.dragging_window = false
		panel_handle_neo_event({kind = .Cancel}, window_blurred = true)
	}
}
