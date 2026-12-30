// The in-panel settings modal: window and interval fields, theme selector,
// stat column toggles, validation, persistence, and the live config request.
// panel.odin renders this state with hw_interface components and routes
// activations and keys here.

package activity_monitor

import "core:math"
import "core:strconv"
import "core:strings"
import "core:sync"
import AK "vendor:darwin/AppKit"
import text_input "hw_interface:text_input"
import "hw_interface:."

Settings_Field :: enum {
	Window,
	Interval,
}

SETTINGS_FIELDS := [?]Settings_Field{.Window, .Interval}

// Key codes from Carbon's Events.h, matching the panel's Escape handling.
SETTINGS_KEY_RETURN :: u16(36)
SETTINGS_KEY_TAB :: u16(48)
SETTINGS_KEY_BACKSPACE :: u16(51)
SETTINGS_KEY_ESCAPE :: u16(53)
SETTINGS_KEY_HOME :: u16(115)
SETTINGS_KEY_FORWARD_DELETE :: u16(117)
SETTINGS_KEY_END :: u16(119)
SETTINGS_KEY_LEFT :: u16(123)
SETTINGS_KEY_RIGHT :: u16(124)
SETTINGS_KEY_DOWN :: u16(125)
SETTINGS_KEY_UP :: u16(126)
SETTINGS_KEY_A :: u16(0)

Settings :: struct {
	open:             bool,
	draft:            Config, // edited copy; written on save
	texts:            [Settings_Field]string, // owned field text
	editing:          text_input.State,
	theme_motion:     hw_interface.Segment_Motion,
	row_order_motion: hw_interface.Segment_Motion,
	message:          string, // owned status line
	message_is_error: bool,
}

settings: Settings

settings_field_id :: proc(field: Settings_Field) -> text_input.Field_ID {
	return text_input.Field_ID(u64(field) + 1)
}

settings_field_for_id :: proc(id: text_input.Field_ID) -> (Settings_Field, bool) {
	for field in SETTINGS_FIELDS {
		if settings_field_id(field) == id {
			return field, true
		}
	}
	return .Window, false
}

settings_number_text :: proc(value: f64) -> string {
	buf: [64]byte
	text := strconv.write_float(buf[:], value, 'f', -1, 64, nil)
	return strings.clone(text)
}

// settings_open starts editing from the config carried by the latest snapshot,
// so the modal always shows what the daemon is actually running.
settings_open :: proc() {
	if ui_state.snapshot == nil {
		return
	}
	settings.draft = ui_state.snapshot.config
	for field in SETTINGS_FIELDS {
		delete(settings.texts[field])
	}
	settings.texts[.Window] = settings_number_text(settings.draft.window_seconds / 60)
	settings.texts[.Interval] = settings_number_text(settings.draft.interval_seconds)
	settings.editing = {}
	settings.theme_motion = {}
	settings.row_order_motion = {}
	settings.message = ""
	settings.message_is_error = false
	settings.open = true
	if panel_mode == .Popover {
		panel_settings_resized()
	} else {
		// The modal lives in the popover: a maximized panel returns to it.
		panel_begin_mode_switch(.Popover)
	}
	panel_check_geometry("settings_open")
}

settings_close :: proc() {
	settings.open = false
	text_input.blur(&settings.editing)
	panel_content_changed()
}

// settings_save parses the fields, writes the config file, and asks the worker
// to pick the new config up on its next tick; the accumulated history is not
// touched.
settings_save :: proc() {
	config := settings.draft
	if !config_apply_fields(&config, settings.texts[.Window], settings.texts[.Interval]) {
		settings.message = "Window and interval must be numbers."
		settings.message_is_error = true
		panel_mark_dirty()
		return
	}
	path := active_config_path != "" ? active_config_path : config_path()
	defer {
		if active_config_path == "" && path != "" {
			delete(path)
		}
	}
	if path == "" || !config_save(config, path) {
		settings.message = "Could not write the config file."
		settings.message_is_error = true
		panel_mark_dirty()
		return
	}
	monitor_request_config(config)
	ui_saved_config_gen = sync.atomic_load(&monitor_config_gen)
	if ui_state.snapshot != nil {
		saved_safelist := ui_state.snapshot.config.safelist
		next := config
		next.safelist = saved_safelist
		ui_state.snapshot.config = next
		if config.row_order == .Live {
			ui_sort_now()
		}
	}
	settings_close()
}

settings_step_font_size :: proc(delta: f64) {
	current := settings.draft.font_size
	if current <= 0 {
		current = FONT_SIZE_DEFAULT
	}
	next := math.round(current + delta)
	settings.draft.font_size = clamp(next, FONT_SIZE_MIN, FONT_SIZE_MAX)
	panel_settings_resized()
}

settings_reset_font_size :: proc() {
	settings.draft.font_size = FONT_SIZE_DEFAULT
	panel_settings_resized()
}

settings_active_text :: proc() -> ^string {
	field, found := settings_field_for_id(settings.editing.active_field)
	if !found {
		return nil
	}
	return &settings.texts[field]
}

settings_focus_field :: proc(field: Settings_Field) {
	text := settings.texts[field]
	_ = text_input.focus(&settings.editing, settings_field_id(field), text)
	text_input.move_line_end(&settings.editing, text, false)
	panel_mark_dirty()
}

settings_blur_field :: proc() {
	if settings.editing.active_field != 0 {
		text_input.blur(&settings.editing)
	}
}

settings_cycle_field :: proc() {
	field, found := settings_field_for_id(settings.editing.active_field)
	if !found {
		settings_focus_field(.Window)
		return
	}
	next := field == .Window ? Settings_Field.Interval : Settings_Field.Window
	settings_focus_field(next)
}

settings_edit_insert :: proc(text: string) {
	target := settings_active_text()
	if target == nil {
		return
	}
	if text_input.replace_selection(&settings.editing, target, text) {
		settings.message = ""
		settings.message_is_error = false
		panel_mark_dirty()
	}
}

settings_edit_delete :: proc(backward: bool) {
	target := settings_active_text()
	if target == nil {
		return
	}
	deleted := backward ? text_input.delete_backward(&settings.editing, target) : text_input.delete_forward(&settings.editing, target)
	if deleted {
		settings.message = ""
		settings.message_is_error = false
		panel_mark_dirty()
	}
}

settings_text_input_blocked :: proc(modifiers: AK.EventModifierFlags) -> bool {
	return .Command in modifiers || .Control in modifiers
}

// settings_key handles one key event while the modal is open. It returns true
// when the modal consumed the key.
settings_key :: proc(event: ^AK.Event) -> bool {
	if !settings.open {
		return false
	}
	modifiers := event->modifierFlags()
	key := event->keyCode()
	switch key {
	case SETTINGS_KEY_ESCAPE:
		settings_close()
		return true
	case SETTINGS_KEY_RETURN:
		settings_save()
		return true
	case SETTINGS_KEY_TAB:
		settings_cycle_field()
		return true
	case SETTINGS_KEY_BACKSPACE:
		if settings_active_text() != nil {
			settings_edit_delete(true)
			return true
		}
	case SETTINGS_KEY_FORWARD_DELETE:
		if settings_active_text() != nil {
			settings_edit_delete(false)
			return true
		}
	case SETTINGS_KEY_LEFT:
		if target := settings_active_text(); target != nil {
			text_input.move_left(&settings.editing, target^, .Shift in modifiers)
			panel_mark_dirty()
			return true
		}
	case SETTINGS_KEY_RIGHT:
		if target := settings_active_text(); target != nil {
			text_input.move_right(&settings.editing, target^, .Shift in modifiers)
			panel_mark_dirty()
			return true
		}
	case SETTINGS_KEY_HOME:
		if target := settings_active_text(); target != nil {
			text_input.move_line_start(&settings.editing, target^, .Shift in modifiers)
			panel_mark_dirty()
			return true
		}
	case SETTINGS_KEY_END:
		if target := settings_active_text(); target != nil {
			text_input.move_line_end(&settings.editing, target^, .Shift in modifiers)
			panel_mark_dirty()
			return true
		}
	case SETTINGS_KEY_UP, SETTINGS_KEY_DOWN:
		if settings_active_text() != nil {
			return true // single line fields
		}
	case SETTINGS_KEY_A:
		if .Command in modifiers {
			if target := settings_active_text(); target != nil {
				text_input.set_selection(&settings.editing, target^, 0, len(target^))
				panel_mark_dirty()
				return true
			}
		}
	}

	if settings_active_text() != nil {
		if settings_text_input_blocked(modifiers) {
			return true
		}
		characters := nsstring_to_string(event->characters())
		if characters != "" && characters[0] >= 0x20 {
			settings_edit_insert(characters)
		}
		return true
	}
	return false
}

// settings_activate handles a neo control activation for the settings modal;
// returns true when the id belonged to the modal.
settings_activate :: proc(id: hw_interface.Id) -> bool {
	if !settings.open {
		return false
	}
	#partial switch Panel_Control_Id(id) {
	case .Settings_Window:
		settings_focus_field(.Window)
		return true
	case .Settings_Interval:
		settings_focus_field(.Interval)
		return true
	case .Settings_Check_Cpu:
		settings_blur_field()
		settings.draft.show_cpu = !settings.draft.show_cpu
		panel_mark_dirty()
		return true
	case .Settings_Check_Gpu:
		settings_blur_field()
		settings.draft.show_gpu = !settings.draft.show_gpu
		panel_mark_dirty()
		return true
	case .Settings_Check_Memory:
		settings_blur_field()
		settings.draft.show_memory = !settings.draft.show_memory
		panel_mark_dirty()
		return true
	case .Settings_Check_Disk_Write:
		settings_blur_field()
		settings.draft.show_disk_write = !settings.draft.show_disk_write
		panel_mark_dirty()
		return true
	case .Settings_Check_Window_Cpu:
		settings_blur_field()
		settings.draft.show_window_cpu = !settings.draft.show_window_cpu
		panel_mark_dirty()
		return true
	case .Settings_Check_Window_Memory:
		settings_blur_field()
		settings.draft.show_window_memory = !settings.draft.show_window_memory
		panel_mark_dirty()
		return true
	case .Settings_Check_Auto_Reap_Orphans:
		settings_blur_field()
		settings.draft.orphan_stopped_auto_reap = !settings.draft.orphan_stopped_auto_reap
		panel_mark_dirty()
		return true
	case .Settings_Theme_System:
		settings_blur_field()
		settings.draft.theme = .System
		panel_mark_dirty()
		return true
	case .Settings_Theme_Light:
		settings_blur_field()
		settings.draft.theme = .Light
		panel_mark_dirty()
		return true
	case .Settings_Theme_Dark:
		settings_blur_field()
		settings.draft.theme = .Dark
		panel_mark_dirty()
		return true
	case .Settings_Order_Live:
		settings_blur_field()
		settings.draft.row_order = .Live
		panel_mark_dirty()
		return true
	case .Settings_Order_Stable:
		settings_blur_field()
		settings.draft.row_order = .Stable
		panel_mark_dirty()
		return true
	case .Settings_Font_Down:
		settings_blur_field()
		settings_step_font_size(-FONT_SIZE_STEP)
		return true
	case .Settings_Font_Reset:
		settings_blur_field()
		settings_reset_font_size()
		return true
	case .Settings_Font_Up:
		settings_blur_field()
		settings_step_font_size(FONT_SIZE_STEP)
		return true
	case .Settings_Save:
		settings_save()
		return true
	case .Settings_Cancel:
		settings_close()
		return true
	}
	return false
}
