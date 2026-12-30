// Tests for the config's serialization contract: the theme is written by name so
// the file stays readable and hand-editable, and it survives a round trip.

package activity_monitor

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
config_theme_round_trips_by_name :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	config := config_defaults()
	testing.expect_value(t, config.row_order, Row_Order.Live)
	config.theme = .Light
	config.row_order = .Stable
	config.orphan_stopped_grace_seconds = 123
	config.orphan_stopped_memory_mb = 234
	config.orphan_stopped_count = 7
	config.orphan_stopped_auto_reap = true
	config.orphan_stopped_auto_reap_memory_mb = 678
	config.orphan_stopped_min_process_mb = 45

	data, marshal_err := json.marshal(config, CONFIG_JSON_OPTIONS, context.temp_allocator)
	if !testing.expect(t, marshal_err == nil, "marshal failed") {
		return
	}
	testing.expect(
		t,
		strings.contains(string(data), `"theme": "Light"`),
		"the theme is written by name, not by ordinal",
	)
	testing.expect(
		t,
		strings.contains(string(data), `"row_order": "Stable"`),
		"the row order is written by name, not by ordinal",
	)

	loaded := config_defaults()
	loaded.theme = .Dark
	loaded.row_order = .Live
	if err := json.unmarshal(data, &loaded, allocator = context.temp_allocator); !testing.expect(t, err == nil, "unmarshal failed") {
		return
	}
	testing.expect_value(t, loaded.theme, Theme.Light)
	testing.expect_value(t, loaded.row_order, Row_Order.Stable)
	testing.expect_value(t, loaded.orphan_stopped_grace_seconds, config.orphan_stopped_grace_seconds)
	testing.expect_value(t, loaded.orphan_stopped_memory_mb, config.orphan_stopped_memory_mb)
	testing.expect_value(t, loaded.orphan_stopped_count, config.orphan_stopped_count)
	testing.expect_value(t, loaded.orphan_stopped_auto_reap, config.orphan_stopped_auto_reap)
	testing.expect_value(t, loaded.orphan_stopped_auto_reap_memory_mb, config.orphan_stopped_auto_reap_memory_mb)
	testing.expect_value(t, loaded.orphan_stopped_min_process_mb, config.orphan_stopped_min_process_mb)
	testing.expect_value(t, loaded.interval_seconds, f64(5))
	testing.expect_value(t, loaded.show_cpu, true)
	testing.expect_value(t, loaded.show_gpu, true)
	testing.expect_value(t, loaded.font_size, f64(FONT_SIZE_DEFAULT))

	// Zero or out-of-range font_size values are normalized by config_validate.
	c := config_defaults()
	c.font_size = 0
	config_validate(&c)
	testing.expect_value(t, c.font_size, f64(FONT_SIZE_DEFAULT))
	c.font_size = 4
	config_validate(&c)
	testing.expect_value(t, c.font_size, f64(FONT_SIZE_MIN))
	c.font_size = 40
	config_validate(&c)
	testing.expect_value(t, c.font_size, f64(FONT_SIZE_MAX))
}

@(test)
test_orphan_config_validation :: proc(t: ^testing.T) {
	c := config_defaults()
	testing.expect(t, !c.orphan_stopped_auto_reap)
	testing.expect_value(t, c.orphan_stopped_memory_mb, f64(256))
	testing.expect_value(t, c.orphan_stopped_count, 5)
	Case :: struct {
		input, grace, memory: f64,
		count: int,
		reap_memory, minimum: f64,
	}
	cases := [?]Case{
		{-1, 900, 0, 0, 512, 32},
		{0, 900, 0, 0, 512, 32},
		{0.5, 60, 16, 0, 64, 1},
		{1, 60, 16, 1, 64, 1},
		{2000000, 86400, 1048576, 10000, 1048576, 1048576},
	}
	for v in cases {
		c.orphan_stopped_grace_seconds = v.input
		c.orphan_stopped_memory_mb = v.input
		c.orphan_stopped_count = int(v.input)
		c.orphan_stopped_auto_reap_memory_mb = v.input
		c.orphan_stopped_min_process_mb = v.input
		config_validate(&c)
		testing.expect_value(t, c.orphan_stopped_grace_seconds, v.grace)
		testing.expect_value(t, c.orphan_stopped_memory_mb, v.memory)
		testing.expect_value(t, c.orphan_stopped_count, v.count)
		testing.expect_value(t, c.orphan_stopped_auto_reap_memory_mb, v.reap_memory)
		testing.expect_value(t, c.orphan_stopped_min_process_mb, v.minimum)
		testing.expect(t, !c.orphan_stopped_auto_reap)
	}
}

@(test)
test_config_load_malformed_leaves_defaults_untouched :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	path := "config_malformed_test.json"
	defer os.remove(path)
	// A valid field precedes the error; a non-transactional load would leave
	// interval_seconds half-applied.
	testing.expect(t, os.write_entire_file(path, transmute([]byte)string(`{"interval_seconds": 42,`)) == nil)
	config := config_defaults()
	config_load(&config, path)
	testing.expect_value(t, config.interval_seconds, f64(5))
	testing.expect_value(t, config.theme, Theme.System)
	testing.expect_value(t, len(config.safelist), len(DEFAULT_SAFELIST))
}

@(test)
test_config_save_atomic_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	path := "config_atomic_test/config.json"
	defer os.remove(path)
	defer os.remove("config_atomic_test")
	config := config_defaults()
	config.theme = .Dark
	config.interval_seconds = 7
	testing.expect(t, config_save(config, path), "save succeeds")
	testing.expect(t, !os.exists("config_atomic_test/config.json.tmp"), "no tmp file is left behind")
	loaded := config_defaults()
	config_load(&loaded, path)
	testing.expect_value(t, loaded.theme, Theme.Dark)
	testing.expect_value(t, loaded.interval_seconds, f64(7))
}
