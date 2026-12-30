// Local IPC: the daemon answers one JSON request line per connection on an
// owner-only Unix domain socket, so other processes (the MCP server, scripts)
// can read the live snapshot and the 8-hour rollup without sampling again.
//
// The builders are pure: the clock arrives as an argument and every string and
// slice in a result is owned by its allocator. The worker publishes a snapshot
// with ipc_update_snapshot; one server thread reads it under ipc_state.mutex.
// The two mutexes (ipc_state.mutex, monitor.rollup_mutex) are never held
// together.

package activity_monitor

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "core:unicode"

foreign import ipc_system "system:System"
foreign ipc_system {
	flock :: proc(fd: posix.FD, operation: c.int) -> c.int ---
}

IPC_LOCK_EX :: c.int(2)
IPC_LOCK_NB :: c.int(4)

IPC_REQUEST_MAX_BYTES :: 64 * 1024 // room for a few thousand names
IPC_TIMEOUT_SECONDS :: 2
IPC_EXCHANGE_DEADLINE :: 2 * time.Second // whole exchange: request and reply
IPC_SEND_CHUNK :: 64 * 1024
IPC_RETRY_BACKOFF :: 60 * time.Second // ipc_ensure_started probes at most this often
IPC_LISTEN_BACKLOG :: 16
IPC_PATH_LIMIT :: 103 // sun_path is 104 bytes including the NUL
IPC_MIN_HOURS :: 0.05
IPC_MAX_HOURS :: 8.0

// SO_NOSIGPIPE is Darwin-only and missing from core:sys/posix.
IPC_SO_NOSIGPIPE :: posix.Sock_Option(0x1022)

IPC_JSON_OPTIONS :: json.Marshal_Options {
	use_enum_names      = true,
	non_finite_as_null = true,
}

Ipc_Process :: struct {
	pid:            i32,
	ppid:           i32,
	state:          string, // process_state_code: "R", "S", "T", ...
	start_unix:     i64,
	name:           string,
	detail:         string,
	cpu_percent:    f64,
	gpu_percent:    f64,
	memory_bytes:   u64,
	disk_write_bps: f64,
}

Ipc_Group :: struct {
	rank:                 int,
	name:                 string,
	count:                int,
	safelisted:           bool,
	urgency:              f64,
	cpu_percent:          f64,
	gpu_percent:          f64,
	memory_bytes:         u64,
	disk_write_bps:       f64,
	window_cpu_avg:       f64,
	window_cpu_peak:      f64,
	window_memory_growth: i64,
	window_memory_peak:   u64,
	window_disk_avg:      f64,
	window_disk_peak:     f64,
	window_samples:       int,
	pids:                 []i32,
}

Ipc_Episode :: struct {
	kind:                       string, // "cpu", "memory", "disk_write"
	name:                       string,
	sustained_seconds:          f64,
	threshold_seconds:          f64,
	alerted:                    bool,
	cooldown_remaining_seconds: f64,
}

Ipc_Snapshot :: struct {
	captured_unix:     i64,
	daemon_pid:        i32,
	version:           string,
	total_cpu_percent: f64,
	cpu_cores:         int,
	process_count:     int,
	config:            Config,
	groups:            []Ipc_Group,
	processes:         []Ipc_Process,
	active_episodes:   []Ipc_Episode,
	orphaned_stopped:  Orphan_Stopped_Summary,
}

Ipc_Rollup_Bucket :: struct {
	minute:            i64,
	samples:           u32,
	cpu_avg:           f64,
	cpu_peak:          f64,
	cpu_seconds:       f64,
	memory_avg_bytes:  u64,
	memory_peak_bytes: u64,
	disk_write_bytes:  u64,
	disk_write_peak:   f64,
}

Ipc_Rollup_Group :: struct {
	rank:                  int,
	name:                  string,
	active:                bool,
	active_count:          int,
	active_minutes:        int,
	last_seen_ago_seconds: i64,
	cpu_seconds:           f64,
	cpu_avg_percent:       f64,
	cpu_peak_percent:      f64,
	memory_avg_bytes:      u64,
	memory_peak_bytes:     u64,
	disk_write_bytes:      u64,
	disk_write_peak_bps:   f64,
	urgency:               f64,
	buckets:               []Ipc_Rollup_Bucket,
}

Ipc_Rollup_Data :: struct {
	now_unix:              i64,
	window_hours:          f64,
	recorded_span_seconds: i64,
	total_groups:          int,
	active_groups:         int,
	exited_groups:         int,
	groups:                []Ipc_Rollup_Group,
}

Ipc_Request :: struct {
	op:              string,
	hours:           f64,
	include_buckets: bool,
	name:            string, // substring; a group matches name or names
	names:           []string, // exact names
	activity:        string, // "", "active", or "exited"
	sort:            string,
	limit:           int, // 0 returns every group
	bucket_limit:    int, // groups that carry buckets; negative means all
}

Ipc_Pong :: struct {
	ok:            bool,
	pid:           i32,
	version:       string,
	captured_unix: i64,
}

// Ipc_State is process-wide. Everything it owns lives on the heap allocator,
// because the worker, the server thread, and the main thread all touch it.
Ipc_State :: struct {
	mutex:          sync.Mutex, // guards the snapshot, initial_config, and client fields
	snapshot:       Ipc_Snapshot,
	has_snapshot:   bool,
	initial_config: Config, // budgets until the first snapshot; owns its safelist
	client_fd:      posix.FD, // connection being served, valid while has_client
	has_client:     bool,
	stopping:       bool, // atomic

	// Taken before mutex. Guards everything below against a start on the worker
	// racing a stop on the main thread.
	lifecycle:      sync.Mutex,
	server:         ^thread.Thread,
	listen_fd:      posix.FD,
	lock_fd:        posix.FD, // holds the exclusive flock on <path>.lock
	wake:           [2]posix.FD, // pipe that ends the server's poll
	path:           string,
	closed:         bool, // ipc_stop was called; ipc_ensure_started must not revive it
	refusal_logged: bool,
	last_retry_at:  time.Tick, // guarded by lifecycle; last failed ipc_ensure_started probe
	has_retry:      bool,
}

// Ipc_Exchange is one connection with its total time budget.
@(private="file")
Ipc_Exchange :: struct {
	fd:       posix.FD,
	deadline: time.Tick,
	server:   bool, // also give up when ipc_stop begins
}

ipc_state: Ipc_State

// ipc_socket_path returns the daemon's socket path, owned by the caller. A home
// directory too long for sun_path falls back to a per-user path in /tmp.
ipc_socket_path :: proc(allocator := context.allocator) -> string {
	override := os.get_env("HW_ACTIVITY_MONITOR_SOCK", allocator)
	if override != "" {
		return override
	}
	delete(override, allocator)

	if home, home_err := os.user_home_dir(allocator); home_err == nil {
		defer delete(home, allocator)
		path, join_err := filepath.join({home, "Library/Application Support/hw_activity_monitor/daemon.sock"}, allocator)
		if join_err == nil {
			if len(path) < IPC_PATH_LIMIT {
				return path
			}
			delete(path, allocator)
		}
	}
	return fmt.aprintf("/tmp/hw_activity_monitor_%d.sock", int(posix.getuid()), allocator = allocator)
}

ipc_snapshot_destroy :: proc(snap: ^Ipc_Snapshot, allocator := context.allocator) {
	if snap == nil {
		return
	}
	delete(snap.version, allocator)
	for entry in snap.config.safelist {
		delete(entry, allocator)
	}
	delete(snap.config.safelist, allocator)
	for group in snap.groups {
		delete(group.name, allocator)
		delete(group.pids, allocator)
	}
	delete(snap.groups, allocator)
	for process in snap.processes {
		delete(process.state, allocator)
		delete(process.name, allocator)
		delete(process.detail, allocator)
	}
	delete(snap.processes, allocator)
	for episode in snap.active_episodes {
		delete(episode.kind, allocator)
		delete(episode.name, allocator)
	}
	delete(snap.active_episodes, allocator)
	orphan_stopped_summary_destroy(&snap.orphaned_stopped, allocator)
	snap^ = {}
}

ipc_rollup_data_destroy :: proc(data: ^Ipc_Rollup_Data, allocator := context.allocator) {
	if data == nil {
		return
	}
	for group in data.groups {
		delete(group.name, allocator)
		delete(group.buckets, allocator)
	}
	delete(data.groups, allocator)
	data^ = {}
}

// ipc_append_episodes adds one dimension's episodes to the output list.
@(private="file")
ipc_append_episodes :: proc(
	out: ^[dynamic]Ipc_Episode,
	episodes: map[string]Episode,
	kind: Alert_Kind,
	config: Config,
	now: time.Tick,
	allocator: runtime.Allocator,
) {
	for name, episode in episodes {
		cooldown_remaining: f64
		if episode.alerted {
			since_alert := time.duration_seconds(time.tick_diff(episode.alerted_at, now))
			cooldown_remaining = max(0.0, config.cooldown_seconds - since_alert)
		}
		append(out, Ipc_Episode{
			kind                       = strings.clone(alert_kind_text(kind), allocator),
			name                       = strings.clone(name, allocator),
			sustained_seconds          = time.duration_seconds(time.tick_diff(episode.above_since, now)),
			threshold_seconds          = config.sustained_seconds,
			alerted                    = episode.alerted,
			cooldown_remaining_seconds = cooldown_remaining,
		})
	}
}

// ipc_build_snapshot copies one tick's measurements into a self-contained
// snapshot: groups ranked by urgency, every process, the open episodes, and a
// copy of the orphaned stopped processes. Free it with ipc_snapshot_destroy and the same allocator.
ipc_build_snapshot :: proc(
	groups: []Group_Sample,
	samples: []Process_Sample,
	trends: []Group_Trend,
	tracker: ^Tracker,
	config: Config,
	total_percent: f64,
	cpu_cores: int,
	now: time.Tick,
	now_unix: i64,
	allocator := context.allocator,
	orphans: Orphan_Stopped_Summary = {},
) -> Ipc_Snapshot {
	snap := Ipc_Snapshot {
		captured_unix     = now_unix,
		daemon_pid        = i32(os.get_pid()),
		version           = strings.clone(VERSION, allocator),
		total_cpu_percent = total_percent,
		cpu_cores         = cpu_cores,
		process_count     = len(samples),
		config            = config,
		orphaned_stopped  = orphan_stopped_summary_clone(orphans, allocator),
	}
	snap.config.safelist = make([]string, len(config.safelist), allocator)
	for entry, index in config.safelist {
		snap.config.safelist[index] = strings.clone(entry, allocator)
	}

	gpu_by_name := make(map[string]f64, len(groups), context.temp_allocator)
	defer delete(gpu_by_name)
	snap.processes = make([]Ipc_Process, len(samples), allocator)
	for sample, index in samples {
		gpu_percent := sample.gpu_fraction * 100
		gpu_by_name[sample.name] = gpu_by_name[sample.name] + gpu_percent
		snap.processes[index] = Ipc_Process {
			pid            = sample.pid,
			ppid           = sample.ppid,
			state          = strings.clone(process_state_code(sample.state), allocator),
			start_unix     = sample.start_unix,
			name           = strings.clone(sample.name, allocator),
			detail         = strings.clone(sample.detail, allocator),
			cpu_percent    = sample.cpu_fraction * 100,
			gpu_percent    = gpu_percent,
			memory_bytes   = sample.memory_bytes,
			disk_write_bps = sample.disk_write_bps,
		}
	}

	trend_by_name := make(map[string]int, len(trends), context.temp_allocator)
	defer delete(trend_by_name)
	for trend, index in trends {
		trend_by_name[trend.name] = index
	}

	snap.groups = make([]Ipc_Group, len(groups), allocator)
	for group, index in groups {
		out := Ipc_Group {
			name           = strings.clone(group.name, allocator),
			count          = group.count,
			safelisted     = policy_safelisted(group.name, config.safelist),
			cpu_percent    = group.cpu_percent,
			gpu_percent    = gpu_by_name[group.name],
			memory_bytes   = group.memory_bytes,
			disk_write_bps = group.disk_write_bps,
			pids           = make([]i32, len(group.pids), allocator),
		}
		copy(out.pids, group.pids[:])
		cpu_rank_value := group.cpu_percent
		disk_rank_value := group.disk_write_bps
		if trend_index, found := trend_by_name[group.name]; found {
			trend := trends[trend_index]
			cpu_rank_value = trend.cpu_avg
			disk_rank_value = trend.disk_write_avg
			out.window_cpu_avg = trend.cpu_avg
			out.window_cpu_peak = trend.cpu_peak
			out.window_memory_growth = trend.memory_growth
			out.window_memory_peak = trend.memory_peak
			out.window_disk_avg = trend.disk_write_avg
			out.window_disk_peak = trend.disk_write_peak
			out.window_samples = len(trend.samples)
		}
		out.urgency = ui_group_urgency(cpu_rank_value, group.memory_bytes, config, disk_rank_value)
		snap.groups[index] = out
	}
	slice.sort_by(snap.groups, proc(a, b: Ipc_Group) -> bool {
		if a.urgency != b.urgency {
			return a.urgency > b.urgency
		}
		if a.cpu_percent != b.cpu_percent {
			return a.cpu_percent > b.cpu_percent
		}
		if a.memory_bytes != b.memory_bytes {
			return a.memory_bytes > b.memory_bytes
		}
		return a.name < b.name
	})
	for &group, index in snap.groups {
		group.rank = index + 1
	}

	if tracker != nil {
		episodes := make([dynamic]Ipc_Episode, 0, 8, context.temp_allocator)
		defer delete(episodes)
		ipc_append_episodes(&episodes, tracker.episodes_cpu, .CPU, config, now, allocator)
		ipc_append_episodes(&episodes, tracker.episodes_memory, .Memory, config, now, allocator)
		ipc_append_episodes(&episodes, tracker.episodes_disk_write, .Disk_Write, config, now, allocator)
		slice.sort_by(episodes[:], proc(a, b: Ipc_Episode) -> bool {
			if a.sustained_seconds != b.sustained_seconds {
				return a.sustained_seconds > b.sustained_seconds
			}
			if a.name != b.name {
				return a.name < b.name
			}
			return a.kind < b.kind
		})
		snap.active_episodes = make([]Ipc_Episode, len(episodes), allocator)
		copy(snap.active_episodes, episodes[:])
	}
	return snap
}

@(private="file")
Ipc_Rollup_Work :: struct {
	group: Ipc_Rollup_Group, // name is borrowed from entry
	entry: ^Rollup_Entry,
	score: f64,
}

// ipc_build_rollup_data summarizes the last `hours` of the rollup, ranked by
// the same urgency as rollup_build_rows. The group counts and ranks cover the
// whole window even when filters narrow the returned groups. A group passes when
// it contains name_filter or is listed in names; both empty means every group.
// Buckets are copied only for the first bucket_limit returned groups (all when
// negative). The caller holds the rollup's mutex; free the result with
// ipc_rollup_data_destroy.
ipc_build_rollup_data :: proc(
	r: ^Rollup,
	live_groups: []Group_Sample,
	now_unix: i64,
	config: Config,
	hours: f64,
	include_buckets: bool,
	name_filter: string,
	allocator := context.allocator,
	sort := "urgency",
	limit := 0,
	bucket_limit := -1,
	names: []string = nil,
	activity := "",
) -> Ipc_Rollup_Data {
	window_hours := hours <= 0 ? IPC_MAX_HOURS : clamp(hours, IPC_MIN_HOURS, IPC_MAX_HOURS)
	window_seconds := i64(window_hours * 3600.0)
	data := Ipc_Rollup_Data {
		now_unix     = now_unix,
		window_hours = window_hours,
	}
	if r == nil {
		return data
	}
	now_minute: i64
	if now_unix > 0 {
		now_minute = (now_unix / ROLLUP_BUCKET_SECONDS) * ROLLUP_BUCKET_SECONDS
	}
	cutoff_minute := now_minute - window_seconds
	latest_minute := now_minute + ROLLUP_BUCKET_SECONDS

	live_by_name := make(map[string]int, len(live_groups), context.temp_allocator)
	defer delete(live_by_name)
	for group in live_groups {
		live_by_name[group.name] = group.count
	}
	filter := strings.to_lower(name_filter, context.temp_allocator)
	wanted := make(map[string]bool, len(names), context.temp_allocator)
	defer delete(wanted)
	for name in names {
		wanted[name] = true
	}
	lower := strings.builder_make(context.temp_allocator)
	defer strings.builder_destroy(&lower)

	groups := make([dynamic]Ipc_Rollup_Work, 0, len(r.entries), context.temp_allocator)
	defer delete(groups)
	oldest_minute: i64
	has_oldest := false
	for _, entry in r.entries {
		group: Ipc_Rollup_Group
		total_samples: u32
		cpu_sum: f64
		mem_sum: f64
		last_minute: i64
		for bucket in entry.buckets {
			if bucket.minute < cutoff_minute || bucket.minute > latest_minute {
				continue
			}
			group.active_minutes += 1
			total_samples += bucket.samples
			cpu_sum += bucket.cpu_sum
			mem_sum += bucket.mem_sum
			group.cpu_seconds += bucket.cpu_seconds
			group.cpu_peak_percent = max(group.cpu_peak_percent, bucket.cpu_peak)
			group.memory_peak_bytes = max(group.memory_peak_bytes, bucket.mem_peak)
			group.disk_write_bytes += bucket.disk_write_bytes
			group.disk_write_peak_bps = max(group.disk_write_peak_bps, bucket.disk_write_peak)
			last_minute = max(last_minute, bucket.minute)
			if !has_oldest || bucket.minute < oldest_minute {
				oldest_minute = bucket.minute
				has_oldest = true
			}
		}
		if group.active_minutes == 0 {
			continue
		}

		group.active_count, group.active = live_by_name[entry.name]
		data.total_groups += 1
		if group.active {
			data.active_groups += 1
		} else {
			data.exited_groups += 1
			group.last_seen_ago_seconds = max(i64(0), now_minute - last_minute)
		}
		if total_samples > 0 {
			group.cpu_avg_percent = cpu_sum / f64(total_samples)
			group.memory_avg_bytes = u64(mem_sum / f64(total_samples))
		}
		group.name = entry.name
		append(&groups, Ipc_Rollup_Work{group = group, entry = entry})
	}

	if has_oldest {
		data.recorded_span_seconds = clamp(now_minute - oldest_minute + ROLLUP_BUCKET_SECONDS, i64(60), window_seconds)
		span := f64(data.recorded_span_seconds)
		for &work in groups {
			effective_cpu := (work.group.cpu_seconds / span) * 100.0
			effective_write_bps := f64(work.group.disk_write_bytes) / span
			work.group.urgency = ui_group_urgency(effective_cpu, work.group.memory_peak_bytes, config, effective_write_bps)
		}
	}
	slice.sort_by(groups[:], proc(a, b: Ipc_Rollup_Work) -> bool {
		if a.group.urgency != b.group.urgency {
			return a.group.urgency > b.group.urgency
		}
		if a.group.cpu_seconds != b.group.cpu_seconds {
			return a.group.cpu_seconds > b.group.cpu_seconds
		}
		return a.group.name < b.group.name
	})

	// Rank every group first, then compact the matching ones to the front.
	kept := 0
	for index in 0 ..< len(groups) {
		work := groups[index]
		work.group.rank = index + 1
		if (activity == "active" && !work.group.active) || (activity == "exited" && work.group.active) {
			continue
		}
		if filter != "" || len(names) > 0 {
			matched := wanted[work.group.name]
			if !matched && filter != "" {
				strings.builder_reset(&lower)
				for character in work.group.name {
					strings.write_rune(&lower, unicode.to_lower(character))
				}
				matched = strings.contains(strings.to_string(lower), filter)
			}
			if !matched {
				continue
			}
		}
		work.score = mcp_history_score(work.group, sort)
		groups[kept] = work
		kept += 1
	}
	selected := groups[:kept]
	slice.sort_by(selected, proc(a, b: Ipc_Rollup_Work) -> bool {
		if a.score != b.score {
			return a.score > b.score
		}
		return a.group.rank < b.group.rank
	})
	if limit > 0 && limit < len(selected) {
		selected = selected[:limit]
	}

	data.groups = make([]Ipc_Rollup_Group, len(selected), allocator)
	for work, index in selected {
		group := work.group
		group.name = strings.clone(work.group.name, allocator)
		if include_buckets && (bucket_limit < 0 || index < bucket_limit) {
			group.buckets = ipc_copy_buckets(work.entry, group.active_minutes, cutoff_minute, latest_minute, allocator)
		}
		data.groups[index] = group
	}
	return data
}

// ipc_copy_buckets copies the entry's buckets inside the window; count is how
// many there are.
@(private="file")
ipc_copy_buckets :: proc(entry: ^Rollup_Entry, count: int, cutoff_minute, latest_minute: i64, allocator: runtime.Allocator) -> []Ipc_Rollup_Bucket {
	out := make([]Ipc_Rollup_Bucket, count, allocator)
	next := 0
	for b in entry.buckets {
		if b.minute < cutoff_minute || b.minute > latest_minute {
			continue
		}
		out[next] = Ipc_Rollup_Bucket {
			minute            = b.minute,
			samples           = b.samples,
			cpu_avg           = b.samples > 0 ? b.cpu_sum / f64(b.samples) : 0,
			cpu_peak          = b.cpu_peak,
			cpu_seconds       = b.cpu_seconds,
			memory_avg_bytes  = b.samples > 0 ? u64(b.mem_sum / f64(b.samples)) : 0,
			memory_peak_bytes = b.mem_peak,
			disk_write_bytes  = b.disk_write_bytes,
			disk_write_peak   = b.disk_write_peak,
		}
		next += 1
	}
	return out
}

// ipc_update_snapshot publishes one tick's measurements to the server thread,
// replacing the previous snapshot.
ipc_update_snapshot :: proc(
	groups: []Group_Sample,
	samples: []Process_Sample,
	trends: []Group_Trend,
	tracker: ^Tracker,
	config: Config,
	total_percent: f64,
	cpu_cores: int,
	now: time.Tick,
	now_unix: i64,
	orphans: Orphan_Stopped_Summary = {},
) {
	allocator := runtime.heap_allocator()
	next := ipc_build_snapshot(groups, samples, trends, tracker, config, total_percent, cpu_cores, now, now_unix, allocator, orphans)
	sync.lock(&ipc_state.mutex)
	if sync.atomic_load(&ipc_state.closed) {
		sync.unlock(&ipc_state.mutex)
		ipc_snapshot_destroy(&next, allocator)
		return
	}
	previous := ipc_state.snapshot
	ipc_state.snapshot = next
	ipc_state.has_snapshot = true
	sync.unlock(&ipc_state.mutex)
	ipc_snapshot_destroy(&previous, allocator)
}

@(private="file")
ipc_sockaddr :: proc(path: string) -> (addr: posix.sockaddr_un, ok: bool) {
	if path == "" || len(path) >= len(addr.sun_path) {
		return {}, false
	}
	addr.sun_len = u8(size_of(addr))
	addr.sun_family = .UNIX
	copy(addr.sun_path[:], path) // the zeroed remainder is the NUL
	return addr, true
}

// ipc_configure_socket bounds every read and write and turns SIGPIPE into an
// error. It fails when the peer has already gone; the caller must then close
// the socket, because writing to it could still raise the signal.
@(private="file")
ipc_configure_socket :: proc(fd: posix.FD) -> bool {
	timeout := posix.timeval {
		tv_sec = IPC_TIMEOUT_SECONDS,
	}
	enabled: c.int = 1
	if posix.setsockopt(fd, posix.SOL_SOCKET, .RCVTIMEO, &timeout, posix.socklen_t(size_of(timeout))) != .OK {
		return false
	}
	if posix.setsockopt(fd, posix.SOL_SOCKET, .SNDTIMEO, &timeout, posix.socklen_t(size_of(timeout))) != .OK {
		return false
	}
	return posix.setsockopt(fd, posix.SOL_SOCKET, IPC_SO_NOSIGPIPE, &enabled, posix.socklen_t(size_of(enabled))) == .OK
}

@(private="file")
ipc_set_close_on_exec :: proc(fd: posix.FD) {
	_ = posix.fcntl(fd, .SETFD, i32(posix.FD_CLOEXEC))
}

// ipc_connect opens a configured client connection; the caller closes it.
ipc_connect :: proc(path: string) -> (fd: posix.FD, err: posix.Errno, ok: bool) {
	addr, addr_ok := ipc_sockaddr(path)
	if !addr_ok {
		return -1, {}, false
	}
	fd = posix.socket(.UNIX, .STREAM)
	if fd < 0 {
		return -1, posix.errno(), false
	}
	ipc_set_close_on_exec(fd)
	if !ipc_configure_socket(fd) || posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		err = posix.errno()
		_ = posix.close(fd)
		return -1, err, false
	}
	return fd, {}, true
}

// ipc_wait blocks until the socket is ready. It returns false once the deadline
// has passed or, for the server's side, once ipc_stop has begun.
@(private="file")
ipc_wait :: proc(exchange: Ipc_Exchange, writing: bool) -> bool {
	for {
		if exchange.server && sync.atomic_load(&ipc_state.stopping) {
			return false
		}
		remaining := time.tick_diff(time.tick_now(), exchange.deadline)
		if remaining <= 0 {
			return false
		}
		poll_fd := posix.pollfd{fd = exchange.fd}
		if writing {
			poll_fd.events = {.OUT}
		} else {
			poll_fd.events = {.IN}
		}
		ready := posix.poll(&poll_fd, 1, c.int(remaining / time.Millisecond) + 1)
		if ready > 0 {
			return true // a hangup is ready too; the next call reports it
		}
		if ready < 0 && posix.errno() != .EINTR {
			return false
		}
	}
}

@(private="file")
ipc_send_all :: proc(exchange: Ipc_Exchange, data: []u8) -> bool {
	sent := 0
	for sent < len(data) {
		if !ipc_wait(exchange, true) {
			return false
		}
		size := min(len(data) - sent, IPC_SEND_CHUNK)
		n := posix.send(exchange.fd, &data[sent], c.size_t(size), {})
		if n < 0 {
			err := posix.errno()
			if err == .EINTR || err == .EAGAIN {
				continue
			}
		}
		if n <= 0 {
			return false
		}
		sent += int(n)
	}
	return true
}

// ipc_send_reply marshals value as one JSON line.
@(private="file")
ipc_send_reply :: proc(exchange: Ipc_Exchange, value: any) {
	data, marshal_err := json.marshal(value, IPC_JSON_OPTIONS, context.temp_allocator)
	if marshal_err != nil {
		ipc_send_error(exchange, "marshal_failed")
		return
	}
	if ipc_send_all(exchange, data) {
		ipc_send_all(exchange, []u8{'\n'})
	}
}

// ipc_send_error replies with an error object; code is a plain identifier, so
// it needs no escaping.
@(private="file")
ipc_send_error :: proc(exchange: Ipc_Exchange, code: string) {
	builder := strings.builder_make(context.temp_allocator)
	strings.write_string(&builder, `{"error":"`)
	strings.write_string(&builder, code)
	strings.write_string(&builder, "\"}\n")
	ipc_send_all(exchange, builder.buf[:])
}

// ipc_start is ipc_start_with_config with the default budgets.
ipc_start :: proc(path_override := "") -> bool {
	return ipc_start_with_config(config_defaults(), path_override)
}

// ipc_start_with_config listens on the daemon socket and serves it from a
// background thread. It returns false when another daemon owns the path.
// initial_config is copied; it supplies the budgets until the first snapshot.
ipc_start_with_config :: proc(initial_config: Config, path_override := "") -> bool {
	sync.lock(&ipc_state.lifecycle)
	defer sync.unlock(&ipc_state.lifecycle)
	sync.atomic_store(&ipc_state.closed, false)
	ipc_state.has_retry = false
	return ipc_start_locked(initial_config, path_override)
}

// ipc_ensure_started retries a start that failed, for example because the
// previous daemon had not exited yet. It is cheap when the server runs, and does
// nothing after ipc_stop, so a tick cannot revive the socket during quit.
ipc_ensure_started :: proc(config: Config, path_override := "") {
	sync.lock(&ipc_state.lifecycle)
	defer sync.unlock(&ipc_state.lifecycle)
	if ipc_state.server == nil && !sync.atomic_load(&ipc_state.closed) {
		if ipc_state.has_retry && time.tick_diff(ipc_state.last_retry_at, time.tick_now()) < IPC_RETRY_BACKOFF {
			return // an overlapping daemon owns the socket; probe at most every 60s
		}
		ipc_state.last_retry_at = time.tick_now()
		ipc_state.has_retry = true
		if ipc_start_locked(config, path_override) {
			ipc_state.has_retry = false
		}
	}
}

// ipc_acquire_lock takes the exclusive lock beside the socket. The lock file is
// never removed: unlinking it would let two daemons lock different files.
@(private="file")
ipc_acquire_lock :: proc(path: string) -> (fd: posix.FD, ok: bool) {
	lock_path := strings.concatenate({path, ".lock"}, context.temp_allocator)
	mode := posix.mode_t{.IRUSR, .IWUSR}
	fd = posix.open(strings.clone_to_cstring(lock_path, context.temp_allocator), {.CREAT, .RDWR, .CLOEXEC, .NOFOLLOW}, mode)
	if fd < 0 {
		return -1, false
	}
	_ = posix.fchmod(fd, mode)
	if flock(fd, IPC_LOCK_EX | IPC_LOCK_NB) != 0 {
		_ = posix.close(fd)
		return -1, false
	}
	return fd, true
}

@(private="file")
ipc_log_refusal :: proc() {
	if !ipc_state.refusal_logged {
		ipc_state.refusal_logged = true
		log_event(monitor.log, "ipc_unavailable", `"reason":"socket_owned_by_another_daemon"`)
	}
}

// ipc_start_locked does the work of a start; the caller holds lifecycle.
@(private="file")
ipc_start_locked :: proc(initial_config: Config, path_override: string) -> bool {
	context.allocator = runtime.heap_allocator()
	if ipc_state.server != nil {
		return false
	}
	path: string
	if path_override != "" {
		path = strings.clone(path_override)
	} else {
		path = ipc_socket_path()
	}
	started := false
	defer if !started {
		delete(path)
	}

	addr, addr_ok := ipc_sockaddr(path)
	if !addr_ok {
		return false
	}
	{
		context.allocator = context.temp_allocator
		_ = os.make_directory_all(filepath.dir(path)) // a failure surfaces below
	}
	// Only the lock holder may unlink or bind the socket path.
	lock_fd, locked := ipc_acquire_lock(path)
	if !locked {
		ipc_log_refusal()
		return false
	}
	defer if !started {
		_ = posix.close(lock_fd)
	}
	// A daemon from before the lock file existed can still be serving.
	probe, probe_err, live := ipc_connect(path)
	if live {
		_ = posix.close(probe)
		ipc_log_refusal()
		return false
	}
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	// Clear a stale socket, but never delete a regular file at a mistyped path.
	if probe_err == .ECONNREFUSED {
		_ = posix.unlink(cpath)
	}

	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 {
		return false
	}
	defer if !started {
		_ = posix.close(fd)
	}
	ipc_set_close_on_exec(fd)
	if posix.bind(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		return false
	}
	defer if !started {
		_ = posix.unlink(cpath)
	}
	// Restrict the socket before listen: until then nobody can connect.
	if posix.chmod(cpath, {.IRUSR, .IWUSR}) != .OK {
		return false
	}
	if posix.listen(fd, IPC_LISTEN_BACKLOG) != .OK {
		return false
	}
	// A client that hangs up between poll and accept must not block accept.
	if posix.fcntl(fd, .SETFL, posix.O_Flags{.NONBLOCK}) < 0 {
		return false
	}

	wake: [2]posix.FD
	if posix.pipe(&wake) != .OK {
		return false
	}
	defer if !started {
		_ = posix.close(wake[0])
		_ = posix.close(wake[1])
	}
	ipc_set_close_on_exec(wake[0])
	ipc_set_close_on_exec(wake[1])

	server := thread.create(ipc_server_thread)
	if server == nil {
		return false
	}
	ipc_state.listen_fd = fd
	ipc_state.lock_fd = lock_fd
	ipc_state.wake = wake
	ipc_state.path = path
	ipc_state.server = server
	ipc_state.refusal_logged = false

	config := initial_config
	config.safelist = make([]string, len(initial_config.safelist))
	for entry, index in initial_config.safelist {
		config.safelist[index] = strings.clone(entry)
	}
	sync.lock(&ipc_state.mutex)
	ipc_state.initial_config = config
	sync.unlock(&ipc_state.mutex)

	sync.atomic_store(&ipc_state.stopping, false)
	started = true
	thread.start(server)
	return true
}

// ipc_stop ends the server thread, removes the socket, and drops the cached
// snapshot. A request in flight is cut off, so a stalled client cannot delay it.
ipc_stop :: proc() {
	context.allocator = runtime.heap_allocator()
	sync.lock(&ipc_state.lifecycle)
	defer sync.unlock(&ipc_state.lifecycle)
	sync.atomic_store(&ipc_state.closed, true)
	if ipc_state.server != nil {
		sync.atomic_store(&ipc_state.stopping, true)
		_ = posix.close(ipc_state.wake[1]) // the read end reports a hangup
		sync.lock(&ipc_state.mutex)
		if ipc_state.has_client {
			_ = posix.shutdown(ipc_state.client_fd, .RDWR)
		}
		sync.unlock(&ipc_state.mutex)
		thread.join(ipc_state.server)
		thread.destroy(ipc_state.server)
		_ = posix.close(ipc_state.wake[0])
		_ = posix.close(ipc_state.listen_fd)
		_ = posix.unlink(strings.clone_to_cstring(ipc_state.path, context.temp_allocator))
		_ = posix.close(ipc_state.lock_fd) // last: the next daemon may now bind
		delete(ipc_state.path)
		ipc_state.server = nil
		ipc_state.path = ""
	}

	sync.lock(&ipc_state.mutex)
	defer sync.unlock(&ipc_state.mutex)
	ipc_snapshot_destroy(&ipc_state.snapshot)
	ipc_state.has_snapshot = false
	for entry in ipc_state.initial_config.safelist {
		delete(entry)
	}
	delete(ipc_state.initial_config.safelist)
	ipc_state.initial_config = {}
}

@(private="file")
ipc_server_thread :: proc(_: ^thread.Thread) {
	context = runtime.default_context()
	for !sync.atomic_load(&ipc_state.stopping) {
		fds := [2]posix.pollfd {
			{fd = ipc_state.listen_fd, events = {.IN}},
			{fd = ipc_state.wake[0], events = {.IN}},
		}
		if posix.poll(&fds[0], 2, -1) < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return
		}
		if fds[1].revents != {} {
			return
		}
		client := posix.accept(ipc_state.listen_fd, nil, nil)
		if client < 0 {
			time.sleep(50 * time.Millisecond) // out of descriptors, or the client left
			continue
		}
		ipc_set_close_on_exec(client)
		sync.lock(&ipc_state.mutex)
		ipc_state.client_fd = client
		ipc_state.has_client = true
		sync.unlock(&ipc_state.mutex)
		// Nonblocking, so only ipc_wait blocks and the deadline always holds.
		if posix.fcntl(client, .SETFL, posix.O_Flags{.NONBLOCK}) >= 0 && ipc_configure_socket(client) {
			ipc_serve_client(Ipc_Exchange{
				fd       = client,
				deadline = time.tick_add(time.tick_now(), IPC_EXCHANGE_DEADLINE),
				server   = true,
			})
		}
		// Close under the lock: ipc_stop must not shut down a reused descriptor.
		sync.lock(&ipc_state.mutex)
		ipc_state.has_client = false
		_ = posix.close(client)
		sync.unlock(&ipc_state.mutex)
		free_all(context.temp_allocator)
	}
}

// ipc_read_request reads up to the first newline within the exchange deadline,
// so a client trickling bytes cannot hold the only server thread.
@(private="file")
ipc_read_request :: proc(exchange: Ipc_Exchange, buffer: []u8) -> (line: []u8, ok: bool) {
	used := 0
	for used < len(buffer) {
		if !ipc_wait(exchange, false) {
			return nil, false
		}
		remaining := len(buffer) - used
		n := posix.recv(exchange.fd, &buffer[used], c.size_t(remaining), {})
		if n < 0 {
			err := posix.errno()
			if err == .EINTR || err == .EAGAIN {
				continue
			}
		}
		if n <= 0 {
			return nil, false
		}
		end := used + int(n)
		for index in used ..< end {
			if buffer[index] == '\n' {
				return buffer[:index], true
			}
		}
		used = end
	}
	return nil, false
}

@(private="file")
ipc_serve_client :: proc(exchange: Ipc_Exchange) {
	buffer := make([]u8, IPC_REQUEST_MAX_BYTES, context.temp_allocator)
	line, line_ok := ipc_read_request(exchange, buffer)
	if !line_ok {
		return
	}
	// Clients that predate bucket_limit expect every bucket.
	request := Ipc_Request{bucket_limit = -1}
	if json.unmarshal(line, &request, allocator = context.temp_allocator) != nil {
		ipc_send_error(exchange, "invalid_request")
		return
	}
	switch request.op {
	case "ping":
		sync.lock(&ipc_state.mutex)
		captured_unix := ipc_state.snapshot.captured_unix
		sync.unlock(&ipc_state.mutex)
		ipc_send_reply(exchange, Ipc_Pong{ok = true, pid = i32(os.get_pid()), version = VERSION, captured_unix = captured_unix})
	case "state":
		ipc_serve_state(exchange)
	case "rollup":
		ipc_serve_rollup(exchange, request)
	case:
		ipc_send_error(exchange, "unknown_op")
	}
}

// ipc_serve_state marshals under the lock but sends outside it, so a slow
// client never delays the sampler.
@(private="file")
ipc_serve_state :: proc(exchange: Ipc_Exchange) {
	sync.lock(&ipc_state.mutex)
	has_snapshot := ipc_state.has_snapshot
	data: []u8
	marshal_err: json.Marshal_Error
	if has_snapshot {
		data, marshal_err = json.marshal(ipc_state.snapshot, IPC_JSON_OPTIONS, context.temp_allocator)
	}
	sync.unlock(&ipc_state.mutex)

	if !has_snapshot {
		ipc_send_error(exchange, "no_snapshot")
		return
	}
	if marshal_err != nil {
		ipc_send_error(exchange, "marshal_failed")
		return
	}
	if ipc_send_all(exchange, data) {
		ipc_send_all(exchange, []u8{'\n'})
	}
}

@(private="file")
ipc_serve_rollup :: proc(exchange: Ipc_Exchange, request: Ipc_Request) {
	// Live names and budgets come from the snapshot. monitor.config belongs to
	// the worker, so the copy taken at startup serves until the first tick.
	live_groups: []Group_Sample
	sync.lock(&ipc_state.mutex)
	config := ipc_state.has_snapshot ? ipc_state.snapshot.config : ipc_state.initial_config
	config.safelist = nil // borrowed from ipc_state, and unused here
	live_groups = make([]Group_Sample, len(ipc_state.snapshot.groups), context.temp_allocator)
	for group, index in ipc_state.snapshot.groups {
		live_groups[index].name = strings.clone(group.name, context.temp_allocator)
		live_groups[index].count = group.count
	}
	sync.unlock(&ipc_state.mutex)

	now_unix := time.time_to_unix(time.now())
	sync.lock(&monitor.rollup_mutex)
	data := ipc_build_rollup_data(
		&monitor.rollup,
		live_groups,
		now_unix,
		config,
		request.hours,
		request.include_buckets,
		request.name,
		context.temp_allocator,
		sort = request.sort,
		limit = request.limit,
		bucket_limit = request.bucket_limit,
		names = request.names,
		activity = request.activity,
	)
	sync.unlock(&monitor.rollup_mutex)
	ipc_send_reply(exchange, data)
}

// ipc_client_exchange sends one request and reads the reply until EOF. The
// reply lives in temporary storage; a truncated or error reply is not ok.
@(private="file")
ipc_client_exchange :: proc(request: Ipc_Request, path: string) -> (reply: []u8, ok: bool) {
	socket_path := path != "" ? path : ipc_socket_path(context.temp_allocator)
	line, marshal_err := json.marshal(request, IPC_JSON_OPTIONS, context.temp_allocator)
	if marshal_err != nil {
		return nil, false
	}
	fd, _, connected := ipc_connect(socket_path)
	if !connected {
		return nil, false
	}
	defer posix.close(fd)
	exchange := Ipc_Exchange{fd = fd, deadline = time.tick_add(time.tick_now(), IPC_EXCHANGE_DEADLINE)}
	if !ipc_send_all(exchange, line) || !ipc_send_all(exchange, []u8{'\n'}) {
		return nil, false
	}

	received := make([dynamic]u8, 0, 64 * 1024, context.temp_allocator)
	chunk: [16 * 1024]u8
	for {
		if !ipc_wait(exchange, false) {
			return nil, false // total deadline: a slow-dribbling peer cannot reset it per-recv
		}
		n := posix.recv(fd, &chunk[0], c.size_t(len(chunk)), {})
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n < 0 {
			return nil, false
		}
		if n == 0 {
			break
		}
		append(&received, ..chunk[:int(n)])
	}
	if len(received) == 0 || received[len(received) - 1] != '\n' {
		return nil, false
	}
	if strings.has_prefix(string(received[:]), `{"error"`) {
		return nil, false
	}
	return received[:len(received) - 1], true
}

// ipc_client_ping asks the daemon who it is. version is owned by the caller;
// captured_unix is 0 until the daemon has finished its first tick.
ipc_client_ping :: proc(path := "", allocator := context.allocator) -> (daemon_pid: i32, version: string, captured_unix: i64, ok: bool) {
	reply := ipc_client_exchange(Ipc_Request{op = "ping"}, path) or_return
	pong: Ipc_Pong
	if json.unmarshal(reply, &pong, allocator = allocator) != nil || !pong.ok {
		delete(pong.version, allocator)
		return 0, "", 0, false
	}
	return pong.pid, pong.version, pong.captured_unix, true
}

// ipc_client_query_state fetches the daemon's latest snapshot; free it with
// ipc_snapshot_destroy.
ipc_client_query_state :: proc(path := "", allocator := context.allocator) -> (snap: Ipc_Snapshot, ok: bool) {
	reply := ipc_client_exchange(Ipc_Request{op = "state"}, path) or_return
	if json.unmarshal(reply, &snap, allocator = allocator) != nil {
		ipc_snapshot_destroy(&snap, allocator)
		return {}, false
	}
	return snap, true
}

// ipc_client_query_rollup fetches the rollup summary; free it with
// ipc_rollup_data_destroy.
ipc_client_query_rollup :: proc(
	hours: f64 = 8,
	include_buckets: bool = false,
	name_filter: string = "",
	path := "",
	allocator := context.allocator,
	sort := "urgency",
	limit := 0,
	bucket_limit := -1,
	names: []string = nil,
	activity := "",
) -> (data: Ipc_Rollup_Data, ok: bool) {
	request := Ipc_Request {
		op              = "rollup",
		hours           = hours,
		include_buckets = include_buckets,
		name            = name_filter,
		names           = names,
		activity        = activity,
		sort            = sort,
		limit           = limit,
		bucket_limit    = bucket_limit,
	}
	reply := ipc_client_exchange(request, path) or_return
	if json.unmarshal(reply, &data, allocator = allocator) != nil {
		ipc_rollup_data_destroy(&data, allocator)
		return {}, false
	}
	return data, true
}
