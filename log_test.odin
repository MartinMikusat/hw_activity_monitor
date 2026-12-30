// JSONL event log tests: pure formatting only.

package activity_monitor

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
test_log_string_escapes_json :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, log_string("plain"), "\"plain\"")
	testing.expect_value(t, log_string("quote\"and\\slash"), "\"quote\\\"and\\\\slash\"")
	testing.expect_value(t, log_string("tab\there"), "\"tab\\there\"")
}

@(test)
test_log_event_empty_fields_is_valid_json :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	path := "log_empty_fields_test.jsonl"
	defer os.remove(path)
	file, open_err := os.open(path, {.Create, .Write, .Trunc})
	testing.expect(t, open_err == nil, "log file opens")
	log := Log{file = file, path = path}
	log_event(log, "test_event", "")
	log_event(log, "with_fields", "\"k\":1")
	os.close(file)
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, read_err == nil, "log file reads back")
	text := string(data)
	testing.expect(t, strings.contains(text, "\"event\":\"test_event\"}"), "empty fields omit the separator")
	testing.expect(t, !strings.contains(text, ",}"), "empty fields never produce a trailing comma")
	line_end := strings.index(text, "\n")
	parsed: map[string]string
	unmarshal_err := json.unmarshal(transmute([]byte)text[:line_end], &parsed, allocator = context.temp_allocator)
	testing.expect(t, unmarshal_err == nil, "empty-fields line parses as JSON")
	testing.expect_value(t, parsed["event"], "test_event")
	delete(parsed)
}

@(test)
test_timestamp_iso8601_is_utc :: proc(t: ^testing.T) {
	testing.expect_value(t, timestamp_iso8601(time.Time{}), "1970-01-01T00:00:00Z")
}
