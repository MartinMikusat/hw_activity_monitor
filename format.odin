// Presentation formatting shared by alert text, the panel rows, and the
// `--once` output.

package activity_monitor

import "core:fmt"
import "core:math"

// format_bytes_delta renders a signed window change, e.g. "+340.0 MB" or
// "-1.20 GB"; a zero change is a bare "0".
format_bytes_delta :: proc(delta: i64, allocator := context.temp_allocator) -> string {
	if delta == 0 {
		return fmt.aprintf("0", allocator = allocator)
	}
	sign := delta > 0 ? "+" : "-"
	magnitude := u64(delta > 0 ? delta : -delta)
	return fmt.aprintf("%s%s", sign, format_bytes(magnitude, context.temp_allocator), allocator = allocator)
}

// format_bytes_rate renders a byte-per-second rate using the same binary units
// as format_bytes ("0 KB/s", "12.4 MB/s", "1.24 GB/s").
format_bytes_rate :: proc(bytes_per_sec: f64, allocator := context.temp_allocator) -> string {
	if math.is_nan(bytes_per_sec) || math.is_inf(bytes_per_sec, 0) || bytes_per_sec <= 0 {
		return fmt.aprintf("0 KB/s", allocator = allocator)
	}
	return fmt.aprintf("%s/s", format_bytes(u64(bytes_per_sec), context.temp_allocator), allocator = allocator)
}

// format_bytes renders a memory footprint with macOS-style binary units: KB
// below a MiB, MB below a GiB, GB above. Two decimals separate small GB values
// ("1.24 GB") while large ones stay short ("12.3 GB"). A value whose rounded
// display would reach the next unit promotes to it instead, so 1048575 bytes
// reads "1.0 MB" rather than "1024 KB".
format_bytes :: proc(bytes: u64, allocator := context.temp_allocator) -> string {
	mib := f64(1 << 20)
	gib := f64(1 << 30)
	value := f64(bytes)
	if value < mib && math.round(value / 1024) < 1024 {
		return fmt.aprintf("%.0f KB", value / 1024, allocator = allocator)
	}
	if value < gib {
		mb := value / mib
		if math.round(mb * 10) / 10 < 1024 {
			return fmt.aprintf("%.1f MB", mb, allocator = allocator)
		}
	}
	gb := value / gib
	if gb < 10 && math.round(gb * 100) / 100 < 10 {
		return fmt.aprintf("%.2f GB", gb, allocator = allocator)
	}
	return fmt.aprintf("%.1f GB", gb, allocator = allocator)
}
