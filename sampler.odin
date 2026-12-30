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

Posix_Spawn_File_Actions :: distinct rawptr

foreign import system_lib "system:System"
foreign system_lib {
	mach_timebase_info :: proc(info: ^Mach_Timebase) -> i32 ---
	posix_spawn_file_actions_init    :: proc "c" (actions: ^Posix_Spawn_File_Actions) -> posix.Errno ---
	posix_spawn_file_actions_destroy :: proc "c" (actions: ^Posix_Spawn_File_Actions) -> posix.Errno ---
	posix_spawn_file_actions_adddup2 :: proc "c" (actions: ^Posix_Spawn_File_Actions, fd, new_fd: posix.FD) -> posix.Errno ---
	posix_spawn_file_actions_addclose :: proc "c" (actions: ^Posix_Spawn_File_Actions, fd: posix.FD) -> posix.Errno ---
	posix_spawn_file_actions_addopen :: proc "c" (actions: ^Posix_Spawn_File_Actions, fd: posix.FD, path: cstring, flags: posix.O_Flags, mode: posix.mode_t) -> posix.Errno ---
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

Prev_Native :: struct {
	cpu_ticks, disk_write, start_abstime: u64,
}

Sampler :: struct {
	previous_native:     map[posix.pid_t]Prev_Native,
	previous_ps:         map[posix.pid_t]f64, // pid -> cumulative CPU seconds (/bin/ps fallback)
	previous_gpu_clients: map[Gpu_Client_Key]u64,
	details:             map[posix.pid_t]Detail_Entry, // pid -> label, read once per process
	args_buffer:         []byte,
	last_tick:           time.Tick,
	ticks_to_seconds:    f64,
	has_previous:        bool,
}

sampler_destroy :: proc(sampler: ^Sampler) {
	delete(sampler.previous_native)
	delete(sampler.previous_ps)
	delete(sampler.previous_gpu_clients)
	for _, entry in sampler.details {
		delete(entry.name)
		delete(entry.detail)
	}
	delete(sampler.details)
	delete(sampler.args_buffer)
}

// Only reuse a baseline and cached label for the same process incarnation.
sampler_native_previous :: proc(sampler: ^Sampler, pid: posix.pid_t, current: Prev_Native, name: string) -> (Prev_Native, Detail_Entry, bool) {
	old, found := sampler.previous_native[pid]
	if !found || old.start_abstime != current.start_abstime {
		return current, {}, false
	}
	entry, known := sampler.details[pid]
	if !known || entry.start_abstime != current.start_abstime || entry.name != name {
		return old, {}, false
	}
	return old, entry, true
}

sampler_gpu_fractions :: proc(previous, current: map[Gpu_Client_Key]u64, seconds: f64, scratch := context.temp_allocator) -> map[posix.pid_t]f64 {
	fractions := make(map[posix.pid_t]f64, len(current), scratch)
	if seconds > 0 {
		for key, ns in current {
			if old, found := previous[key]; found && ns > old {
				fractions[key.pid] += f64(ns - old) / 1e9 / seconds
			}
		}
	}
	return fractions
}

process_state_from_bsd :: proc(status: u32) -> Process_State {
	switch status {
	case 1: return .Idle
	case 2: return .Running
	case 3: return .Sleeping
	case PROC_STATUS_STOPPED: return .Stopped
	case 5: return .Zombie
	}
	return .Unknown
}

// sampler_scan returns one sample per process whose rusage could be read, with
// cpu_fraction relative to the wall time since the previous scan. The first
// scan after startup reports zero fractions: a delta needs two points.
sampler_scan :: proc(sampler: ^Sampler, scratch := context.temp_allocator) -> []Process_Sample {
	samples, _ := sampler_scan_checked(sampler, scratch)
	return samples
}

// Enumeration failure leaves the last successful scan's baselines intact.
sampler_scan_checked :: proc(sampler: ^Sampler, scratch := context.temp_allocator) -> (samples: []Process_Sample, ok: bool) {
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
		return nil, false
	}
	pids := make([]i32, count + 64, scratch)
	listed := darwin.proc_listallpids(raw_data(pids), i32(len(pids) * size_of(i32)))
	if listed <= 0 {
		return nil, false
	}
	if int(listed) < len(pids) {
		pids = pids[:int(listed)]
	}

	now := time.tick_now()
	wall_seconds: f64
	if sampler.has_previous {
		wall_seconds = time.duration_seconds(time.tick_diff(sampler.last_tick, now))
	}

	gpu_clients := gpu_client_times(context.allocator)
	gpu_fractions := sampler_gpu_fractions(sampler.previous_gpu_clients, gpu_clients, wall_seconds, scratch)

	previous_ps := sampler.previous_ps
	fresh := make(map[posix.pid_t]Prev_Native, len(pids), context.allocator)
	fresh_details := make(map[posix.pid_t]Detail_Entry, len(pids), context.allocator)
	inaccessible := make(map[posix.pid_t]struct{}, 64, scratch)
	if sampler.args_buffer == nil {
		sampler.args_buffer = make([]byte, PROCARGS_BUFFER)
	}
	rows := make([dynamic]Process_Sample, 0, len(pids), scratch)
	path_buffer: [posix.PATH_MAX]byte

	for pid_value in pids {
		if pid_value <= 0 {
			continue
		}
		pid := posix.pid_t(pid_value)
		usage: Rusage_Info_V2
		if darwin.proc_pid_rusage(pid, .V2, &usage) != 0 {
			// A process that exited during enumeration (ESRCH) needs no fallback.
			err := posix.errno()
			if err == .EPERM || err == .EACCES {
				inaccessible[pid] = {}
			}
			continue
		}
		path_length := darwin.proc_pidpath(pid, &path_buffer[0], u32(len(path_buffer)))
		if path_length <= 0 {
			continue
		}

		current := Prev_Native{
			cpu_ticks     = usage.ri_user_time + usage.ri_system_time,
			disk_write    = usage.ri_diskio_byteswritten,
			start_abstime = usage.ri_proc_start_abstime,
		}
		fresh[pid] = current
		full_path := string(path_buffer[:path_length])
		name := filepath.base(full_path)
		old, entry, cached := sampler_native_previous(sampler, pid, current, name)
		fraction, disk_write_bps: f64
		if wall_seconds > 0 && current.cpu_ticks > old.cpu_ticks {
			fraction = f64(current.cpu_ticks - old.cpu_ticks) * sampler.ticks_to_seconds / wall_seconds
		}
		if wall_seconds > 0 && current.disk_write > old.disk_write {
			disk_write_bps = f64(current.disk_write - old.disk_write) / wall_seconds
		}

		if cached {
			delete_key(&sampler.details, pid)
		} else {
			entry = Detail_Entry{
				name          = strings.clone(name),
				detail        = strings.clone(process_detail_for_pid(pid, name, sampler.args_buffer)),
				start_abstime = current.start_abstime,
			}
		}
		fresh_details[pid] = entry
		sample := Process_Sample{
			pid            = i32(pid),
			name           = strings.clone(name, scratch),
			detail         = strings.clone(entry.detail, scratch),
			cpu_fraction   = fraction,
			gpu_fraction   = gpu_fractions[pid],
			memory_bytes   = usage.ri_phys_footprint,
			disk_write_bps = disk_write_bps,
			is_app_or_system = orphan_is_excluded_path(full_path),
		}
		bsd: darwin.proc_bsdinfo
		if darwin.proc_pidinfo(pid, .BSDINFO, 0, &bsd, i32(size_of(bsd))) == i32(size_of(bsd)) {
			sample.ppid = i32(bsd.pbi_ppid)
			sample.state = process_state_from_bsd(bsd.pbi_status)
			sample.start_unix = i64(bsd.pbi_start_tvsec)
		}
		append(&rows, sample)
	}

	fresh_ps := make(map[posix.pid_t]f64, len(inaccessible), context.allocator)
	if len(inaccessible) > 0 {
		for row in ps_fallback_scan(inaccessible, scratch) {
			fraction: f64
			if old_seconds, found := previous_ps[row.pid]; found && wall_seconds > 0 && row.cpu_seconds >= old_seconds {
				fraction = (row.cpu_seconds - old_seconds) / wall_seconds
			}
			fresh_ps[row.pid] = row.cpu_seconds
			append(&rows, Process_Sample{
				pid          = i32(row.pid),
				ppid         = row.ppid,
				state        = row.state,
				name         = row.name,
				cpu_fraction = fraction,
				gpu_fraction = gpu_fractions[row.pid],
				memory_bytes = row.rss_bytes,
			})
		}
	}

	for _, entry in sampler.details { // exited processes and obsolete labels
		delete(entry.name)
		delete(entry.detail)
	}
	delete(sampler.details)
	sampler.details = fresh_details
	delete(sampler.previous_native)
	delete(previous_ps)
	delete(sampler.previous_gpu_clients)
	sampler.previous_native = fresh
	sampler.previous_ps = fresh_ps
	sampler.previous_gpu_clients = gpu_clients
	sampler.last_tick = now
	sampler.has_previous = true
	return rows[:], true
}

Ps_Row :: struct {
	pid:         posix.pid_t,
	ppid:        i32,
	state:       Process_State,
	rss_bytes:   u64,
	cpu_seconds: f64,
	name:        string,
}

PS_FALLBACK_TIMEOUT :: 5 * time.Second

// ps_fallback_scan invokes macOS's setuid /bin/ps once to read cumulative
// CPU time and RSS for processes owned by other users (mds, mds_stores,
// _spotlight, WindowServer, etc.).
//
// Calls posix_spawn directly instead of os.process_start because Odin's
// _process_spawn calls _process_open(pid) immediately after spawn, which races
// execve of setuid-root /bin/ps and can fail with EPERM, silently returning
// pid == 0 and losing the child handle.
ps_fallback_scan :: proc(inaccessible: map[posix.pid_t]struct{}, allocator := context.temp_allocator) -> []Ps_Row {
	started := time.tick_now()
	r, w, pipe_err := os.pipe()
	if pipe_err != nil {
		return nil
	}
	defer os.close(r)
	fd := posix.FD(os.fd(r))
	w_fd := posix.FD(os.fd(w))
	if posix.fcntl(fd, .SETFL, i32(posix.O_NONBLOCK)) < 0 {
		os.close(w)
		return nil
	}

	actions: Posix_Spawn_File_Actions
	if posix_spawn_file_actions_init(&actions) != nil {
		os.close(w)
		return nil
	}
	defer posix_spawn_file_actions_destroy(&actions)
	if posix_spawn_file_actions_addclose(&actions, fd) != nil ||
	   posix_spawn_file_actions_adddup2(&actions, w_fd, posix.STDOUT_FILENO) != nil ||
	   posix_spawn_file_actions_addclose(&actions, w_fd) != nil ||
	   posix_spawn_file_actions_addopen(&actions, posix.STDIN_FILENO, "/dev/null", {.RDWR}, {}) != nil ||
	   posix_spawn_file_actions_addopen(&actions, posix.STDERR_FILENO, "/dev/null", {.RDWR}, {}) != nil {
		os.close(w)
		return nil
	}

	argv := [?]cstring{"/bin/ps", "-axo", "pid=,ppid=,stat=,rss=,time=,comm=", nil}
	pid: posix.pid_t
	spawn_err := posix.posix_spawn(&pid, "/bin/ps", &actions, nil, raw_data(argv[:]), posix.environ)
	os.close(w)
	if spawn_err != nil || pid <= 0 {
		return nil
	}
	status: i32
	reaped := false
	defer {
		if !reaped && posix.kill(pid, .SIGKILL) == .OK {
			for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
		}
	}

	stdout := make([dynamic]byte, 0, 64 * 1024, allocator)
	defer delete(stdout)
	buffer: [16384]byte
	fds := [1]posix.pollfd{{fd = fd, events = {.IN}}}
	for {
		left := PS_FALLBACK_TIMEOUT - time.tick_since(started)
		if left <= 0 {
			return nil
		}
		ready := posix.poll(&fds[0], 1, i32((left + time.Millisecond - 1) / time.Millisecond))
		if ready < 0 && posix.errno() == .EINTR {
			continue
		}
		if ready <= 0 || .NVAL in fds[0].revents || .ERR in fds[0].revents {
			return nil
		}
		n := posix.read(fd, &buffer[0], len(buffer))
		if n == 0 {
			break
		}
		if n < 0 {
			err := posix.errno()
			if err == .EINTR || err == .EAGAIN {
				continue
			}
			return nil
		}
		append(&stdout, ..buffer[:n])
	}

	// Closing stdout does not imply exit. Share the read deadline with waitpid.
	for time.tick_since(started) < PS_FALLBACK_TIMEOUT {
		res := posix.waitpid(pid, &status, {.NOHANG})
		if res == pid {
			reaped = true
			if posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0 {
				return parse_ps_output(string(stdout[:]), allocator, inaccessible)
			}
			return nil
		}
		if res < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			reaped = true // no child to signal
			return nil
		}
		time.sleep(time.Millisecond)
	}
	return nil
}

// Older captures omit ppid and stat. Their second field after pid is CPU time.
// Returned row names are cloned into allocator so the raw stdout buffer can be freed.
parse_ps_output :: proc(output: string, allocator := context.temp_allocator, inaccessible: map[posix.pid_t]struct{} = nil) -> []Ps_Row {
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
		pid_val, pid_ok := strconv.parse_i64(pid_tok)
		if !pid_ok || pid_val <= 0 || pid_val > i64(max(i32)) {
			continue
		}
		if inaccessible != nil && posix.pid_t(pid_val) not_in inaccessible {
			continue
		}
		parent, after_parent, _ := split_first_field(after_pid)
		stat, after_stat, ok_stat := split_first_field(after_parent)
		if !ok_stat {
			continue
		}
		ppid: i32
		state: Process_State
		rss_tok, after_rss := parent, after_parent
		if strings.index_byte(stat, ':') < 0 {
			value, valid := strconv.parse_i64(parent)
			if !valid || value < 0 || value > i64(max(i32)) {
				continue
			}
			ppid = i32(value)
			switch stat[0] {
			case 'T':           state = .Stopped
			case 'R':           state = .Running
			case 'S', 'I', 'U': state = .Sleeping
			case 'Z':           state = .Zombie
			}
			rss_tok, after_rss, _ = split_first_field(after_stat)
		}
		time_tok, comm, ok_time := split_first_field(after_rss)
		if !ok_time || comm == "" {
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
			ppid        = ppid,
			state       = state,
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
