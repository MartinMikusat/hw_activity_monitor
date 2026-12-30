package activity_monitor

import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sys/darwin"
import "core:sys/posix"
import "core:time"

PROC_STATUS_STOPPED :: u32(4)

Orphan_Stopped_Process :: struct {
	pid:          i32,
	ppid:         i32,
	name:         string,
	detail:       string,
	memory_bytes: u64,
	start_unix:   i64,
	age_seconds:  i64,
}

Orphan_Stopped_Summary :: struct {
	count:              int,
	total_memory_bytes: u64,
	oldest_age_seconds: i64,
	processes:          []Orphan_Stopped_Process,
}

Orphan_Reap_Result :: struct {
	killed:          int,
	skipped:         int,
	reclaimed_bytes: u64,
	pids:            []i32,
}

orphan_stopped_summary_clone :: proc(src: Orphan_Stopped_Summary, allocator := context.allocator) -> Orphan_Stopped_Summary {
	dst := src
	dst.processes = make([]Orphan_Stopped_Process, len(src.processes), allocator)
	for p, i in src.processes {
		dst.processes[i] = p
		dst.processes[i].name = strings.clone(p.name, allocator)
		dst.processes[i].detail = strings.clone(p.detail, allocator)
	}
	return dst
}

orphan_stopped_summary_destroy :: proc(summary: ^Orphan_Stopped_Summary, allocator := context.allocator) {
	for p in summary.processes {
		delete(p.name, allocator)
		delete(p.detail, allocator)
	}
	delete(summary.processes, allocator)
	summary^ = {}
}

orphan_reap_result_destroy :: proc(res: ^Orphan_Reap_Result, allocator := context.allocator) {
	delete(res.pids, allocator)
	res^ = {}
}

// One process incarnation: a reused pid has a different start time.
Orphan_Key :: struct {
	pid:        i32,
	start_unix: i64,
}

// When each stopped orphan was first seen stopped, on the monotonic clock so
// system wall-clock jumps cannot bypass the grace period.
Orphan_Tracker :: struct {
	stopped_since: map[Orphan_Key]time.Tick,
}

orphan_tracker_destroy :: proc(tracker: ^Orphan_Tracker) {
	delete(tracker.stopped_since)
	tracker^ = {}
}

// launchd is the normal parent of GUI apps and system jobs, so ppid 1 does not
// make them orphans. An unknown path is excluded too.
orphan_is_excluded_path :: proc(full_path: string) -> bool {
	return full_path == "" ||
	       strings.contains(full_path, ".app/Contents/MacOS/") ||
	       strings.has_prefix(full_path, "/System/") ||
	       strings.has_prefix(full_path, "/usr/libexec/") ||
	       strings.has_prefix(full_path, "/Library/Apple/")
}

// BSDINFO does not say when a process stopped, so the tracker measures age from
// the first scan that saw it stopped. Without a tracker (a single offline scan)
// age falls back to time since launch.
orphan_stopped_detect :: proc(
	samples: []Process_Sample,
	now_unix: i64,
	grace_seconds: f64,
	safelist: []string,
	allocator := context.allocator,
	tracker: ^Orphan_Tracker = nil,
	now_tick: time.Tick = {},
) -> Orphan_Stopped_Summary {
	grace := i64(max(0.0, grace_seconds))
	mono_now := now_tick._nsec != 0 ? now_tick : time.tick_now()
	matches := make([dynamic]Orphan_Stopped_Process, 0, 0, context.temp_allocator)
	defer delete(matches)
	seen_stopped := make(map[Orphan_Key]struct{}, context.temp_allocator)
	defer delete(seen_stopped)
	summary: Orphan_Stopped_Summary
	for s in samples {
		if s.state != .Stopped || s.ppid != 1 || s.start_unix <= 0 || s.is_app_or_system ||
		   policy_safelisted(s.name, safelist) {
			continue
		}
		age := now_unix - s.start_unix
		if tracker != nil {
			key := Orphan_Key{s.pid, s.start_unix}
			seen_stopped[key] = {}
			since, known := tracker.stopped_since[key]
			if !known {
				since = mono_now
				tracker.stopped_since[key] = since
			}
			age = i64(max(0.0, time.duration_seconds(time.tick_diff(since, mono_now))))
		}
		if age < grace {
			continue
		}
		append(&matches, Orphan_Stopped_Process{
			pid = s.pid, ppid = s.ppid, name = s.name, detail = s.detail,
			memory_bytes = s.memory_bytes, start_unix = s.start_unix, age_seconds = age,
		})
		summary.total_memory_bytes += s.memory_bytes
		summary.oldest_age_seconds = max(summary.oldest_age_seconds, age)
	}
	if tracker != nil {
		// Resumed and exited processes start over. Collect first: deleting
		// while iterating a map is not safe.
		stale := make([dynamic]Orphan_Key, 0, 0, context.temp_allocator)
		defer delete(stale)
		for key in tracker.stopped_since {
			if key not_in seen_stopped do append(&stale, key)
		}
		for key in stale {
			delete_key(&tracker.stopped_since, key)
		}
	}
	if len(matches) == 0 {
		return {}
	}
	slice.sort_by(matches[:], proc(a, b: Orphan_Stopped_Process) -> bool {
		if a.memory_bytes != b.memory_bytes do return a.memory_bytes > b.memory_bytes
		if a.age_seconds != b.age_seconds do return a.age_seconds > b.age_seconds
		return a.pid < b.pid
	})
	summary.count = len(matches)
	summary.processes = matches[:]
	return orphan_stopped_summary_clone(summary, allocator)
}

// orphan_filter_killed drops killed pids from one tick's samples and orphans
// and recomputes the orphan totals. Only the two returned slices are allocated;
// the strings inside still belong to the inputs, so free the slices with delete
// rather than orphan_stopped_summary_destroy.
orphan_filter_killed :: proc(
	samples: []Process_Sample,
	orphans: Orphan_Stopped_Summary,
	killed_pids: []i32,
	allocator := context.temp_allocator,
) -> (filtered_samples: []Process_Sample, filtered_orphans: Orphan_Stopped_Summary) {
	kept_samples := make([dynamic]Process_Sample, 0, len(samples), allocator)
	for s in samples {
		if !slice.contains(killed_pids, s.pid) do append(&kept_samples, s)
	}
	kept_orphans := make([dynamic]Orphan_Stopped_Process, 0, len(orphans.processes), allocator)
	for p in orphans.processes {
		if slice.contains(killed_pids, p.pid) do continue
		append(&kept_orphans, p)
		filtered_orphans.total_memory_bytes += p.memory_bytes
		filtered_orphans.oldest_age_seconds = max(filtered_orphans.oldest_age_seconds, p.age_seconds)
	}
	filtered_orphans.count = len(kept_orphans)
	filtered_orphans.processes = kept_orphans[:]
	return kept_samples[:], filtered_orphans
}

@(private="file")
orphan_kill_verified :: proc(
	target: Orphan_Stopped_Process,
	now_unix, grace: i64,
	min_process_bytes: u64,
	safelist: []string,
	tracker: ^Orphan_Tracker,
	mono_now: time.Tick,
) -> (bytes: u64, killed: bool) {
	if target.pid <= 1 || target.pid == i32(os.get_pid()) || target.start_unix <= 0 {
		return 0, false
	}
	if tracker != nil {
		stopped_since, tracked := tracker.stopped_since[Orphan_Key{target.pid, target.start_unix}]
		if !tracked {
			return 0, false
		}
		if i64(max(0.0, time.duration_seconds(time.tick_diff(stopped_since, mono_now)))) < grace {
			return 0, false
		}
	} else if now_unix - target.start_unix < grace {
		return 0, false
	}
	pid := posix.pid_t(target.pid)
	usage: Rusage_Info_V2
	if darwin.proc_pid_rusage(pid, .V2, &usage) != 0 || usage.ri_phys_footprint < min_process_bytes {
		return 0, false
	}
	path: [posix.PATH_MAX]byte
	n := darwin.proc_pidpath(pid, &path[0], u32(len(path)))
	if n <= 0 || int(n) >= len(path) {
		return 0, false
	}
	live_path := string(path[:n])
	if orphan_is_excluded_path(live_path) {
		return 0, false
	}
	live_name := filepath.base(live_path)
	if live_name == "" || live_name == "." || live_name == "/" || policy_safelisted(live_name, safelist) {
		return 0, false
	}

	// Check identity and stop state last to minimize the gap before kill.
	uid := posix.getuid()
	bsd: darwin.proc_bsdinfo
	if darwin.proc_pidinfo(pid, .BSDINFO, 0, &bsd, i32(size_of(bsd))) != i32(size_of(bsd)) ||
	   bsd.pbi_status != PROC_STATUS_STOPPED || bsd.pbi_ppid != 1 || bsd.pbi_uid != uid ||
	   i64(bsd.pbi_start_tvsec) != target.start_unix {
		return 0, false
	}
	if posix.kill(pid, .SIGKILL) != .OK {
		return 0, false
	}
	return usage.ri_phys_footprint, true
}

orphan_stopped_reap :: proc(
	targets: []Orphan_Stopped_Process,
	now_unix: i64,
	grace_seconds: f64,
	min_process_bytes: u64,
	safelist: []string,
	allocator := context.allocator,
	tracker: ^Orphan_Tracker = nil,
	now_tick: time.Tick = {},
) -> Orphan_Reap_Result {
	res: Orphan_Reap_Result
	grace := i64(max(0.0, grace_seconds))
	mono_now := now_tick._nsec != 0 ? now_tick : time.tick_now()
	pids := make([]i32, len(targets), context.temp_allocator)
	defer delete(pids, context.temp_allocator)
	for target in targets {
		bytes, killed := orphan_kill_verified(target, now_unix, grace, min_process_bytes, safelist, tracker, mono_now)
		if !killed {
			res.skipped += 1
			continue
		}
		pids[res.killed] = target.pid
		res.killed += 1
		res.reclaimed_bytes += bytes
	}
	res.pids = make([]i32, res.killed, allocator)
	copy(res.pids, pids[:res.killed])
	return res
}
