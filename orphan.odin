package activity_monitor

import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sys/darwin"
import "core:sys/posix"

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

// Age measures time since launch. BSDINFO does not say when the process stopped.
orphan_stopped_detect :: proc(
	samples: []Process_Sample,
	now_unix: i64,
	grace_seconds: f64,
	safelist: []string,
	allocator := context.allocator,
) -> Orphan_Stopped_Summary {
	grace := i64(max(0.0, grace_seconds))
	matches := make([dynamic]Orphan_Stopped_Process, 0, 0, context.temp_allocator)
	defer delete(matches)
	summary: Orphan_Stopped_Summary
	for s in samples {
		if s.state != .Stopped || s.ppid != 1 || s.start_unix <= 0 {
			continue
		}
		age := now_unix - s.start_unix
		if age < grace || policy_safelisted(s.name, safelist) {
			continue
		}
		append(&matches, Orphan_Stopped_Process{
			pid = s.pid, ppid = s.ppid, name = s.name, detail = s.detail,
			memory_bytes = s.memory_bytes, start_unix = s.start_unix, age_seconds = age,
		})
		summary.total_memory_bytes += s.memory_bytes
		summary.oldest_age_seconds = max(summary.oldest_age_seconds, age)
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

@(private="file")
orphan_kill_verified :: proc(
	target: Orphan_Stopped_Process,
	now_unix, grace: i64,
	min_process_bytes: u64,
	safelist: []string,
) -> (bytes: u64, killed: bool) {
	if target.pid <= 1 || target.pid == i32(os.get_pid()) || target.start_unix <= 0 {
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
	live_name := filepath.base(string(path[:n]))
	if live_name == "" || live_name == "." || live_name == "/" || policy_safelisted(live_name, safelist) {
		return 0, false
	}

	// Check identity and stop state last to minimize the gap before kill.
	uid := posix.getuid()
	bsd: darwin.proc_bsdinfo
	if darwin.proc_pidinfo(pid, .BSDINFO, 0, &bsd, i32(size_of(bsd))) != i32(size_of(bsd)) ||
	   bsd.pbi_status != PROC_STATUS_STOPPED || bsd.pbi_ppid != 1 || bsd.pbi_uid != uid ||
	   i64(bsd.pbi_start_tvsec) != target.start_unix || now_unix - i64(bsd.pbi_start_tvsec) < grace {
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
) -> Orphan_Reap_Result {
	res: Orphan_Reap_Result
	grace := i64(max(0.0, grace_seconds))
	pids := make([]i32, len(targets), context.temp_allocator)
	defer delete(pids, context.temp_allocator)
	for target in targets {
		bytes, killed := orphan_kill_verified(target, now_unix, grace, min_process_bytes, safelist)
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
