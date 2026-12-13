// Tests for the config's serialization contract: the theme is written by name so
// the file stays readable and hand-editable, and it survives a round trip.

package activity_monitor

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(test)
config_theme_round_trips_by_name :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	config := config_defaults()
	testing.expect_value(t, config.row_order, Row_Order.Live)
	config.theme = .Light
	config.row_order = .Stable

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
