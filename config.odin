// Configuration: defaults in code, optional override file under
// ~/Library/Application Support/hw_activity_monitor/config.json. Fields present in
// the file replace the defaults; absent fields keep them.

package activity_monitor

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

// Theme is the panel's color scheme. System follows the menu bar's appearance,
// so a light panel can sit under a light menu bar and vice versa.
Theme :: enum {
	System,
	Light,
	Dark,
}

// Row_Order controls whether the live table re-sorts automatically on every
// tick (Live) or holds rows in place until the user clicks Sort (Stable).
Row_Order :: enum {
	Live,
	Stable,
}

Config :: struct {
	interval_seconds:    f64,
	window_seconds:      f64,
	cpu_percent:         f64,
	memory_mb:           f64,
	disk_write_mb_per_s: f64,
	sustained_seconds:   f64,
	cooldown_seconds:    f64,
	safelist:            []string,
	show_cpu:            bool,
	show_gpu:            bool,
	show_memory:         bool,
	show_disk_write:     bool,
	show_window_cpu:     bool,
	show_window_memory:  bool,
	auto_update:         bool,
	launch_at_login:     bool,
	theme:               Theme,
	row_order:           Row_Order,
	font_size:           f64,

	orphan_stopped_grace_seconds:       f64,
	orphan_stopped_memory_mb:           f64,
	orphan_stopped_count:               int,
	orphan_stopped_auto_reap:           bool,
	orphan_stopped_auto_reap_memory_mb: f64,
	orphan_stopped_min_process_mb:      f64,
}

// Defaults are tuned for a single-core runaway like a forgotten demo window at
// 80%: 60% of one core sustained for five minutes, re-alerting every half hour.
// The panel's trend columns summarize a ten-minute window by default. Compilers
// are safelisted because building legitimately pegs every core, and VM helpers
// because a VM holds its assigned RAM and its guest load. The memory budget is
// an absolute per-group footprint: 4 GB sustained for the same window catches a
// leak without flagging healthy browser or editor use.
DEFAULT_SAFELIST := [?]string{
	"hw_activity_monitor",
	"osascript",
	"kernel_task",
	"WindowServer",
	"odin",
	"clang",
	"ld",
	"swiftc",
	"swift-frontend",
	"xcodebuild",
	"zig",
	"cargo",
	"rustc",
	"cmake",
	"ninja",
	"make",
	"Virtualization.VirtualMachine",
	"com.docker",
}

FONT_SIZE_DEFAULT :: 10.0
FONT_SIZE_MIN :: 8.0
FONT_SIZE_MAX :: 18.0
FONT_SIZE_STEP :: 1.0

config_defaults :: proc() -> Config {
	return {
		interval_seconds    = 5,
		window_seconds      = 600,
		cpu_percent         = 60,
		memory_mb           = 4096,
		disk_write_mb_per_s = 50,
		sustained_seconds   = 300,
		cooldown_seconds    = 1800,
		safelist            = DEFAULT_SAFELIST[:],
		show_cpu            = true,
		show_gpu            = true,
		show_memory         = true,
		show_disk_write     = true,
		show_window_cpu     = true,
		show_window_memory  = true,
		auto_update         = true,
		launch_at_login     = true,
		theme               = .System,
		row_order           = .Live,
		font_size           = FONT_SIZE_DEFAULT,

		orphan_stopped_grace_seconds       = 900,
		orphan_stopped_memory_mb           = 256,
		orphan_stopped_count               = 5,
		orphan_stopped_auto_reap           = false,
		orphan_stopped_auto_reap_memory_mb = 512,
		orphan_stopped_min_process_mb      = 32,
	}
}

config_path :: proc() -> string {
	home, home_err := os.user_home_dir(context.allocator)
	if home_err != nil {
		return ""
	}
	path, join_err := filepath.join({home, "Library/Application Support/hw_activity_monitor/config.json"})
	if join_err != nil {
		return ""
	}
	return path
}

// config_load merges the file at path over the given config. A missing or
// unreadable file is fine; a present but invalid file is reported and the
// defaults stay.
config_load :: proc(config: ^Config, path: string) {
	assert(config != nil, "config required")
	if path == "" {
		return
	}
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil {
		return
	}
	// Unmarshal into a scratch copy and commit only on success, so invalid
	// JSON never leaves half-applied fields in the caller's config. A
	// safelist allocated by a failed unmarshal is freed again; the caller's
	// own safelist (the static defaults, or a previous load's) is untouched.
	candidate := config^
	if unmarshal_err := json.unmarshal(data, &candidate, allocator = context.allocator); unmarshal_err != nil {
		fmt.eprintf("hw_activity_monitor: %s is not valid JSON: %v; using defaults\n", path, unmarshal_err)
		if raw_data(candidate.safelist) != raw_data(config.safelist) {
			for name in candidate.safelist {
				delete(name, context.allocator)
			}
			delete(candidate.safelist, context.allocator)
		}
		return
	}
	config^ = candidate
}

config_validate :: proc(config: ^Config) {
	assert(config != nil, "config required")
	config.interval_seconds = clamp(config.interval_seconds, 1, 3600)
	config.window_seconds = clamp(config.window_seconds, 60, 86400)
	config.cpu_percent = clamp(config.cpu_percent, 1, 100000)
	if config.memory_mb <= 0 {
		config.memory_mb = 0 // zero disables memory alerts
	} else {
		config.memory_mb = clamp(config.memory_mb, 64, 1048576)
	}
	if config.disk_write_mb_per_s <= 0 {
		config.disk_write_mb_per_s = 0 // zero disables disk write alerts
	} else {
		config.disk_write_mb_per_s = clamp(config.disk_write_mb_per_s, 1, 100000)
	}
	config.sustained_seconds = clamp(config.sustained_seconds, 10, 86400)
	config.cooldown_seconds = clamp(config.cooldown_seconds, 0, 86400)
	defaults := config_defaults()
	if config.orphan_stopped_grace_seconds <= 0 {
		config.orphan_stopped_grace_seconds = defaults.orphan_stopped_grace_seconds
	}
	config.orphan_stopped_grace_seconds = clamp(config.orphan_stopped_grace_seconds, 60, 86400)
	if config.orphan_stopped_memory_mb <= 0 {
		config.orphan_stopped_memory_mb = 0
	} else {
		config.orphan_stopped_memory_mb = clamp(config.orphan_stopped_memory_mb, 16, 1048576)
	}
	config.orphan_stopped_count = clamp(config.orphan_stopped_count, 0, 10000)
	if config.orphan_stopped_auto_reap_memory_mb <= 0 {
		config.orphan_stopped_auto_reap_memory_mb = defaults.orphan_stopped_auto_reap_memory_mb
	}
	config.orphan_stopped_auto_reap_memory_mb = clamp(config.orphan_stopped_auto_reap_memory_mb, 64, 1048576)
	if config.orphan_stopped_min_process_mb <= 0 {
		config.orphan_stopped_min_process_mb = defaults.orphan_stopped_min_process_mb
	}
	config.orphan_stopped_min_process_mb = clamp(config.orphan_stopped_min_process_mb, 1, 1048576)
	if config.font_size <= 0 {
		config.font_size = FONT_SIZE_DEFAULT
	} else {
		config.font_size = clamp(config.font_size, FONT_SIZE_MIN, FONT_SIZE_MAX)
	}
}

// config_apply_fields parses the settings modal's text fields over a draft and
// clamps the result like config_validate. It returns false when a field is not
// a number.
config_apply_fields :: proc(config: ^Config, window_minutes, interval_seconds: string) -> bool {
	assert(config != nil, "config required")
	window, window_ok := strconv.parse_f64(strings.trim_space(window_minutes))
	interval, interval_ok := strconv.parse_f64(strings.trim_space(interval_seconds))
	if !window_ok || !interval_ok {
		return false
	}
	config.window_seconds = window * 60
	config.interval_seconds = interval
	config_validate(config)
	return true
}

// CONFIG_JSON_OPTIONS keeps the file readable and hand-editable: enums are
// written by name, so it says "theme": "Light" rather than an ordinal.
CONFIG_JSON_OPTIONS :: json.Marshal_Options {
	pretty         = true,
	use_enum_names = true,
}

// config_save writes the whole config as JSON, creating the config directory
// when it does not exist yet, via a tmp file plus rename so a crash mid-write
// never leaves a torn config behind. The daemon reads the file at startup, so
// this is also the durable record of a settings change.
config_save :: proc(config: Config, path: string) -> bool {
	assert(path != "", "config path required")
	_ = os.make_directory_all(filepath.dir(path))
	data, marshal_err := json.marshal(config, CONFIG_JSON_OPTIONS, context.temp_allocator)
	if marshal_err != nil {
		return false
	}
	tmp_path := fmt.aprintf("%s.tmp", path, allocator = context.temp_allocator)
	if err := os.write_entire_file(tmp_path, data); err != nil {
		_ = os.remove(tmp_path)
		return false
	}
	if err := os.rename(tmp_path, path); err != nil {
		_ = os.remove(tmp_path)
		return false
	}
	return true
}
