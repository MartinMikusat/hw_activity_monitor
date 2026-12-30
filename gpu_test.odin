// Only surviving registry clients have comparable cumulative counters.
package activity_monitor

import "core:testing"
import "core:time"

@(test)
test_gpu_time_by_pid :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	first := gpu_time_by_pid(context.temp_allocator)
	defer delete(first)
	found := false
	for pid, ns in first {
		// A nonzero entry also proves the "pid N, name" creator parse: only
		// numbered creators get into the map at all.
		if pid > 0 && ns > 0 {
			found = true
			break
		}
	}
	testing.expect(t, found, "no process has accumulated GPU time")
}

@(test)
test_gpu_client_times :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	first := gpu_client_times(context.temp_allocator)
	testing.expect(t, len(first) > 0, "no GPU clients found")
	for key in first {
		testing.expect(t, key.entry_id != 0 && key.pid > 0)
	}
	time.sleep(10 * time.Millisecond)
	second := gpu_client_times(context.temp_allocator)
	for key, ns in second {
		if first_ns, ok := first[key]; ok {
			testing.expect(t, ns >= first_ns, "GPU time went backwards")
		}
	}
}

@(test)
test_gpu_client_churn :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	before := make(map[Gpu_Client_Key]u64, context.temp_allocator)
	after := make(map[Gpu_Client_Key]u64, context.temp_allocator)
	before[Gpu_Client_Key{1, 42}] = 9_000_000_000
	before[Gpu_Client_Key{2, 42}] = 100
	before[Gpu_Client_Key{3, 42}] = 200
	after[Gpu_Client_Key{2, 42}] = 500_000_100
	after[Gpu_Client_Key{3, 42}] = 500_000_200
	after[Gpu_Client_Key{4, 42}] = 20_000_000_000
	fractions := sampler_gpu_fractions(before, after, 2)
	testing.expect_value(t, fractions[42], f64(0.5))
}
