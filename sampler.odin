// Per-process CPU and memory sampling through libproc, with a /bin/ps fallback
// for processes owned by other users (root, _mds_stores, _spotlight,
// _windowserver) where macOS refuses proc_pid_rusage. Both paths compute CPU as
// the cumulative-time delta between two scans divided by wall time, rather than
// the lifetime average that `ps pcpu` reports. Native samples report exact
// physical footprint; /bin/ps fallback samples report resident memory (RSS).
//
// The rusage times are in mach timebase ticks, not nanoseconds: on Apple
// Silicon one tick is 125/3 ns (24 MHz), so the deltas must be scaled by
// mach_timebase_info. Measured against `ps` otherwise: a 100% process reads 2.4%.

package activity_monitor

import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/darwin"
import "core:sys/posix"
import "core:time"

foreign import system_lib "system:System"
foreign system_lib {
	mach_timebase_info :: proc(info: ^Mach_Timebase) -> i32 ---
}

Mach_Timebase :: struct {
	numer: u32,
	denom: u32,
}

// Rusage_Info_V2 matches macOS <sys/resource.h> struct rusage_info_v2 so
// proc_pid_rusage(.V2) can report physical disk I/O alongside CPU and memory.
Rusage_Info_V2 :: struct {
	ri_uuid:                  [16]u8,
	ri_user_time:             u64,
	ri_system_time:           u64,
	ri_pkg_idle_wkups:        u64,
	ri_interrupt_wkups:       u64,
	ri_pageins:               u64,
	ri_wired_size:            u64,
	ri_resident_size:         u64,
	ri_phys_footprint:        u64,
	ri_proc_start_abstime:    u64,
	ri_proc_exit_abstime:     u64,
	ri_child_user_time:       u64,
	ri_child_system_time:     u64,
	ri_child_pkg_idle_wkups:  u64,
	ri_child_interrupt_wkups: u64,
	ri_child_pageins:         u64,
	ri_child_elapsed_abstime: u64,
	ri_diskio_bytesread:      u64,
	ri_diskio_byteswritten:   u64,
}
#assert(size_of(Rusage_Info_V2) == 160)

Sampler :: struct {
	previous_total:      map[posix.pid_t]u64, // pid -> cumulative CPU ticks (native rusage)
	previous_ps:         map[posix.pid_t]f64, // pid -> cumulative CPU seconds (/bin/ps fallback)
	previous_gpu:        map[posix.pid_t]u64, // pid -> cumulative GPU nanoseconds
	previous_disk_write: map[posix.pid_t]u64, // pid -> cumulative physical bytes written
	details:             map[posix.pid_t]Detail_Entry, // pid -> label, read once per process
	args_buffer:         []byte,
	last_tick:           time.Tick,
	ticks_to_seconds:    f64,
	has_previous:        bool,
}

sampler_destroy :: proc(sampler: ^Sampler) {
	delete(sampler.previous_total)
	delete(sampler.previous_ps)
	delete(sampler.previous_gpu)
	delete(sampler.previous_disk_write)
	for _, entry in sampler.details {
		delete(entry.name)
		delete(entry.detail)
	}
	delete(sampler.details)
	delete(sampler.args_buffer)
}

// sampler_scan returns one sample per process whose rusage could be read, with
// cpu_fraction relative to the wall time since the previous scan. The first
// scan after startup reports zero fractions: a delta needs two points.
sampler_scan :: proc(sampler: ^Sampler, scratch := context.temp_allocator) -> []Process_Sample {
	assert(sampler != nil, "sampler required")
	if sampler.ticks_to_seconds == 0 {
		timebase: Mach_Timebase
		if mach_timebase_info(&timebase) != 0 || timebase.denom == 0 {
			sampler.ticks_to_seconds = 1e-9 // Intel: ticks are nanoseconds
		} else {
			sampler.ticks_to_seconds = f64(timebase.numer) / f64(timebase.denom) / 1e9
		}
	}
	count := darwin.proc_listallpids(nil, 0)
	if count <= 0 {
		return nil
	}
	pids := make([]i32, count + 64, scratch)
	listed := darwin.proc_listallpids(raw_data(pids), i32(len(pids) * size_of(i32)))
	if listed <= 0 {
		return nil
	}
	if int(listed) < len(pids) {
		pids = pids[:int(listed)]
	}

	now := time.tick_now()
	wall_seconds: f64
	if sampler.has_previous {
		wall_seconds = time.duration_seconds(time.tick_diff(sampler.last_tick, now))
	}

	gpu_totals := gpu_time_by_pid(context.allocator)

	previous := sampler.previous_total
	previous_ps := sampler.previous_ps
	previous_disk_write := sampler.previous_disk_write
	fresh := make(map[posix.pid_t]u64, len(pids), context.allocator)
	fresh_disk_write := make(map[posix.pid_t]u64, len(pids), context.allocator)
	fresh_details := make(map[posix.pid_t]Detail_Entry, len(pids), context.allocator)
	inaccessible := make(map[posix.pid_t]struct{}, 64, scratch)
	if sampler.args_buffer == nil {
		sampler.args_buffer = make([]byte, PROCARGS_BUFFER)
	}
	samples := make([dynamic]Process_Sample, 0, len(pids), scratch)
	path_buffer: [posix.PATH_MAX]byte

	for pid_value in pids {
		if pid_value <= 0 {
			continue
		}
		pid := posix.pid_t(pid_value)
		usage: Rusage_Info_V2
		if darwin.proc_pid_rusage(pid, .V2, &usage) != 0 {
			inaccessible[pid] = {}
			continue
		}
		path_length := darwin.proc_pidpath(pid, &path_buffer[0], u32(len(path_buffer)))
		if path_length <= 0 {
			continue
		}

		total := usage.ri_user_time + usage.ri_system_time
		fraction: f64
		if old_total, found := previous[pid]; found && wall_seconds > 0 && total >= old_total {
			fraction = f64(total-old_total) * sampler.ticks_to_seconds / wall_seconds
		}

		gpu_total := gpu_totals[pid]
		gpu_fraction: f64
		if old_gpu, found := sampler.previous_gpu[pid]; found && wall_seconds > 0 && gpu_total >= old_gpu {
			gpu_fraction = f64(gpu_total-old_gpu) / 1e9 / wall_seconds
		}

		disk_write_total := usage.ri_diskio_byteswritten
		disk_write_bps: f64
		if old_write, found := previous_disk_write[pid]; found && wall_seconds > 0 && disk_write_total >= old_write {
			disk_write_bps = f64(disk_write_total-old_write) / wall_seconds
		}

		fresh[pid] = total
		fresh_disk_write[pid] = disk_write_total
		name := filepath.base(string(path_buffer[:path_length]))
		entry, known := sampler.details[pid]
		if known && entry.name == name {
			delete_key(&sampler.details, pid)
		} else {
			if known {
				delete(entry.name)
				delete(entry.detail)
				delete_key(&sampler.details, pid)
			}
			args := process_arguments(pid, sampler.args_buffer)
			entry = Detail_Entry{
				name   = strings.clone(name),
				detail = strings.clone(process_detail_text(name, args, process_cwd_base(pid))),
			}
		}
		fresh_details[pid] = entry
		append(&samples, Process_Sample{
			pid            = i32(pid),
			name           = strings.clone(name, scratch),
			detail         = strings.clone(entry.detail, scratch),
			cpu_fraction   = fraction,
			gpu_fraction   = gpu_fraction,
			memory_bytes   = usage.ri_phys_footprint,
			disk_write_bps = disk_write_bps,
		})
	}

	fresh_ps := make(map[posix.pid_t]f64, len(inaccessible), context.allocator)
	if len(inaccessible) > 0 {
		for row in ps_sample_processes(scratch) {
			if row.pid not_in inaccessible {
				continue
			}
			fraction: f64
			if old_seconds, found := previous_ps[row.pid]; found && wall_seconds > 0 && row.cpu_seconds >= old_seconds {
				fraction = (row.cpu_seconds - old_seconds) / wall_seconds
			}
			gpu_total := gpu_totals[row.pid]
			gpu_fraction: f64
			if old_gpu, found := sampler.previous_gpu[row.pid]; found && wall_seconds > 0 && gpu_total >= old_gpu {
				gpu_fraction = f64(gpu_total-old_gpu) / 1e9 / wall_seconds
			}
			fresh_ps[row.pid] = row.cpu_seconds
			append(&samples, Process_Sample{
				pid          = i32(row.pid),
				name         = strings.clone(row.name, scratch),
				cpu_fraction = fraction,
				gpu_fraction = gpu_fraction,
				memory_bytes = row.rss_bytes,
			})
		}
	}

	for _, entry in sampler.details { // exited processes
		delete(entry.name)
		delete(entry.detail)
	}
	delete(sampler.details)
	sampler.details = fresh_details
	delete(previous) // counters of exited processes disappear with the old map
	delete(previous_ps)
	delete(sampler.previous_gpu)
	delete(previous_disk_write)
	sampler.previous_total = fresh
	sampler.previous_ps = fresh_ps
	sampler.previous_gpu = gpu_totals
	sampler.previous_disk_write = fresh_disk_write
	sampler.last_tick = now
	sampler.has_previous = true
	return samples[:]
}

Ps_Row :: struct {
	pid:         posix.pid_t,
	rss_bytes:   u64,
	cpu_seconds: f64,
	name:        string,
}

// ps_sample_processes invokes macOS's setuid /bin/ps once to read cumulative
// CPU time and RSS for processes owned by other users (mds, mds_stores,
// _spotlight, WindowServer, etc.).
//
// Uses os.process_start + posix.waitpid instead of os.process_exec because
// Odin's process_wait uses kqueue EVFILT_PROC, which macOS refuses with EPERM
// on setuid-root children like /bin/ps.
ps_sample_processes :: proc(allocator := context.temp_allocator) -> []Ps_Row {
	r, w, pipe_err := os.pipe()
	if pipe_err != nil {
		return nil
	}
	process, start_err := os.process_start({
		command = {"/bin/ps", "-ax", "-o", "pid=,rss=,time=,comm="},
		stdout  = w,
	})
	os.close(w)
	if start_err != nil {
		os.close(r)
		return nil
	}
	stdout, read_err := os.read_entire_file(r, allocator)
	os.close(r)

	status: i32
	for {
		res := posix.waitpid(posix.pid_t(process.pid), &status, {})
		if res >= 0 {
			break
		}
		if posix.errno() != .EINTR {
			break
		}
	}

	if read_err != nil || !posix.WIFEXITED(status) || posix.WEXITSTATUS(status) != 0 || len(stdout) == 0 {
		delete(stdout, allocator)
		return nil
	}
	rows := parse_ps_output(string(stdout), allocator)
	delete(stdout, allocator)
	return rows
}

// parse_ps_output parses lines produced by `/bin/ps -ax -o pid=,rss=,time=,comm=`.
// Returned row names are cloned into allocator so the raw stdout buffer can be freed.
parse_ps_output :: proc(output: string, allocator := context.temp_allocator) -> []Ps_Row {
	rows := make([dynamic]Ps_Row, 0, 128, allocator)
	remaining := output
	for line in strings.split_lines_iterator(&remaining) {
		rest := strings.trim_space(line)
		if rest == "" {
			continue
		}
		pid_tok, after_pid, ok_pid := split_first_field(rest)
		if !ok_pid {
			continue
		}
		rss_tok, after_rss, ok_rss := split_first_field(after_pid)
		if !ok_rss {
			continue
		}
		time_tok, comm, ok_time := split_first_field(after_rss)
		if !ok_time || comm == "" {
			continue
		}
		pid_val, pid_ok := strconv.parse_i64(pid_tok)
		if !pid_ok || pid_val <= 0 {
			continue
		}
		rss_kib, rss_ok := strconv.parse_u64(rss_tok)
		if !rss_ok {
			continue
		}
		cpu_seconds, time_ok := parse_ps_time(time_tok)
		if !time_ok {
			continue
		}
		name := filepath.base(comm)
		if name == "" || name == "." || name == "/" {
			continue
		}
		append(&rows, Ps_Row{
			pid         = posix.pid_t(pid_val),
			rss_bytes   = rss_kib * 1024,
			cpu_seconds = cpu_seconds,
			name        = strings.clone(name, allocator),
		})
	}
	return rows[:]
}

@(private="file")
split_first_field :: proc(s: string) -> (field, rest: string, ok: bool) {
	trimmed := strings.trim_left_space(s)
	if trimmed == "" {
		return "", "", false
	}
	idx := -1
	for i := 0; i < len(trimmed); i += 1 {
		if trimmed[i] == ' ' || trimmed[i] == '\t' {
			idx = i
			break
		}
	}
	if idx < 0 {
		return trimmed, "", true
	}
	return trimmed[:idx], strings.trim_left_space(trimmed[idx:]), true
}

// parse_ps_time parses BSD/POSIX ps cumulative CPU time:
// MM:SS.cc, MM:SS, HH:MM:SS(.cc), or D-HH:MM:SS(.cc).
parse_ps_time :: proc(text: string) -> (seconds: f64, ok: bool) {
	if text == "" {
		return 0, false
	}
	days: f64
	rest := text
	if dash := strings.index_byte(rest, '-'); dash >= 0 {
		d, d_ok := strconv.parse_u64(rest[:dash])
		if !d_ok {
			return 0, false
		}
		days = f64(d)
		rest = rest[dash + 1:]
	}
	first_colon := strings.index_byte(rest, ':')
	if first_colon <= 0 {
		return 0, false
	}
	after_first := rest[first_colon + 1:]
	if second_colon := strings.index_byte(after_first, ':'); second_colon >= 0 {
		// HH:MM:SS(.cc)
		h, h_ok := strconv.parse_u64(rest[:first_colon])
		m, m_ok := strconv.parse_u64(after_first[:second_colon])
		s, s_ok := strconv.parse_f64(after_first[second_colon + 1:])
		if !h_ok || !m_ok || !s_ok || s < 0 {
			return 0, false
		}
		return days * 86400 + f64(h) * 3600 + f64(m) * 60 + s, true
	}
	// MM:SS(.cc)
	m, m_ok := strconv.parse_u64(rest[:first_colon])
	s, s_ok := strconv.parse_f64(after_first)
	if !m_ok || !s_ok || s < 0 {
		return 0, false
	}
	return days * 86400 + f64(m) * 60 + s, true
}
