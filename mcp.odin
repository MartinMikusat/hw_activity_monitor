// Role: Read-only MCP tools for the activity monitor.
// Wiring: run_mcp owns stdio. Each request borrows IPC or fixture data until serialization.
package activity_monitor

import "core:bufio"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:path/filepath"
import "core:sys/darwin"
import "core:sys/posix"
import "core:time"

Mcp_Context :: struct {
	config_path_override, log_path_override, rollup_path_override, socket_path_override: string,
	mock_snapshot: ^Ipc_Snapshot,
	mock_rollup: ^Ipc_Rollup_Data,
}

MCP_TOOLS :: `{"tools":[
{"name":"activity_current","description":"Read current process activity grouped by executable, including CPU, GPU, footprint, physical writes, window trends and active alerts. Each process has its ppid, start_unix and state (R running, S sleeping, I idle, T stopped, Z zombie, ? unknown). orphaned_stopped summarizes stopped processes whose parent has exited, with count, total memory, oldest age and PIDs, regardless of the group filters. Search names or process details. Falls back to a one-second scan when offline.","inputSchema":{"type":"object","additionalProperties":false,"properties":{
"limit":{"type":"integer","default":25,"minimum":1,"maximum":200},
"sort":{"type":"string","enum":["urgency","cpu","memory","gpu","disk_write","window_cpu","window_memory_growth"],"default":"urgency"},
"name":{"type":"string","description":"Case-insensitive group or process detail substring"},
"pid":{"type":"integer","minimum":1},"include_processes":{"type":"boolean","default":true},
"process_limit":{"type":"integer","minimum":1,"maximum":100,"description":"Per group, defaults to 10 or 50 for a name or PID search"},
"include_safelisted":{"type":"boolean","default":true},"min_cpu_percent":{"type":"number","default":0},"min_memory_mb":{"type":"number","default":0}}}},
{"name":"activity_history","description":"Find busy or exited process groups over the last eight hours by CPU time, memory or disk writes. Request minute buckets for a timeline. Without a name, only the first five results include buckets.","inputSchema":{"type":"object","additionalProperties":false,"properties":{
"hours":{"type":"number","default":8,"minimum":0.05,"maximum":8},"limit":{"type":"integer","default":25,"minimum":1,"maximum":200},
"sort":{"type":"string","enum":["urgency","cpu_seconds","cpu_peak","cpu_avg","memory_peak","memory_avg","disk_write"],"default":"urgency"},
"name":{"type":"string","description":"Case-insensitive group substring"},"active_only":{"type":"boolean","default":false},"exited_only":{"type":"boolean","default":false},"include_buckets":{"type":"boolean","default":false}}}},
{"name":"activity_alerts","description":"Read logged runaway CPU, memory, disk write and orphaned_stopped (stopped processes left behind by an exited parent) alerts newest first. Select an event such as started or all to include daemon lifecycle events.","inputSchema":{"type":"object","additionalProperties":false,"properties":{
"limit":{"type":"integer","default":50,"minimum":1,"maximum":500},"alerts_only":{"type":"boolean","default":true},"event":{"type":"string"},"kind":{"type":"string","enum":["cpu","memory","disk_write","orphaned_stopped"]},"name":{"type":"string"},"since_hours":{"type":"number","exclusiveMinimum":0}}}},
{"name":"activity_process","description":"Investigate a live PID, executable name or process detail. Combine current process details and active episodes with group history, minute buckets and recent alerts. Use a name for exited groups.","inputSchema":{"type":"object","additionalProperties":false,"anyOf":[{"required":["name"]},{"required":["pid"]}],"properties":{
"name":{"type":"string","minLength":1},"pid":{"type":"integer","minimum":1},"hours":{"type":"number","default":8,"minimum":0.05,"maximum":8},"include_buckets":{"type":"boolean","default":true},"alert_limit":{"type":"integer","default":20,"minimum":1,"maximum":500}}}},
{"name":"activity_config","description":"Check daemon reachability, last sample age, effective sampling and alert settings, safelist, socket, history and event log files.","inputSchema":{"type":"object","additionalProperties":false,"properties":{}}}
]}`

mcp_json :: proc(v: any) -> string {
	data, err := json.marshal(v, {use_enum_names = true, non_finite_as_null = true})
	if err != nil do return "null"
	return string(data)
}

mcp_str :: proc(o: json.Object, key: string, fallback := "") -> string {
	return o[key].(string) or_else fallback
}

mcp_bool :: proc(o: json.Object, key: string, fallback := false) -> bool {
	return o[key].(bool) or_else fallback
}

mcp_num :: proc(o: json.Object, key: string, fallback: f64 = 0) -> f64 {
	if i, ok := o[key].(i64); ok do return f64(i)
	return o[key].(f64) or_else fallback
}

mcp_limit :: proc(o: json.Object, key: string, fallback, upper: int) -> int {
	return int(clamp(mcp_num(o, key, f64(fallback)), 1, f64(upper)))
}

// Static mirror of the MCP_TOOLS input schemas: validation needs no parse,
// no allocation, and no process-lifetime cache to leak.
Mcp_Arg_Type :: enum {
	String,
	Integer,
	Number,
	Boolean,
}

Mcp_Arg_Spec :: struct {
	name:    string,
	arg_type: Mcp_Arg_Type,
	choices: []string,
}

Mcp_Tool_Spec :: struct {
	name: string,
	args: []Mcp_Arg_Spec,
}

MCP_TOOL_SPECS := []Mcp_Tool_Spec{
	{"activity_current", {{"limit", .Integer, nil}, {"sort", .String, {"urgency", "cpu", "memory", "gpu", "disk_write", "window_cpu", "window_memory_growth"}}, {"name", .String, nil}, {"pid", .Integer, nil}, {"include_processes", .Boolean, nil}, {"process_limit", .Integer, nil}, {"include_safelisted", .Boolean, nil}, {"min_cpu_percent", .Number, nil}, {"min_memory_mb", .Number, nil}}},
	{"activity_history", {{"hours", .Number, nil}, {"limit", .Integer, nil}, {"sort", .String, {"urgency", "cpu_seconds", "cpu_peak", "cpu_avg", "memory_peak", "memory_avg", "disk_write"}}, {"name", .String, nil}, {"active_only", .Boolean, nil}, {"exited_only", .Boolean, nil}, {"include_buckets", .Boolean, nil}}},
	{"activity_alerts", {{"limit", .Integer, nil}, {"alerts_only", .Boolean, nil}, {"event", .String, nil}, {"kind", .String, {"cpu", "memory", "disk_write", "orphaned_stopped"}}, {"name", .String, nil}, {"since_hours", .Number, nil}}},
	{"activity_process", {{"name", .String, nil}, {"pid", .Integer, nil}, {"hours", .Number, nil}, {"include_buckets", .Boolean, nil}, {"alert_limit", .Integer, nil}}},
	{"activity_config", nil},
}

mcp_validate :: proc(tool: string, args: json.Object) -> string {
	for tool_spec in MCP_TOOL_SPECS {
		if tool_spec.name != tool do continue
		for key, v in args {
			spec: ^Mcp_Arg_Spec
			for &candidate in tool_spec.args {
				if candidate.name == key {
					spec = &candidate
					break
				}
			}
			if spec == nil do return fmt.tprintf("Unknown argument %s", key)
			valid := false
			#partial switch x in v {
			case string:
				valid = spec.arg_type == .String
				if spec.choices != nil {
					valid = false
					for choice in spec.choices {
						if choice == x do valid = true
					}
				}
			case bool:
				valid = spec.arg_type == .Boolean
			case i64:
				valid = spec.arg_type == .Integer || spec.arg_type == .Number
			case f64:
				valid = spec.arg_type == .Number
			}
			if !valid do return fmt.tprintf("Invalid argument %s", key)
		}
		if "pid" in args && (mcp_num(args,"pid") < 1 || mcp_num(args,"pid") > 2147483647) do return "Expected a positive PID"
		if "since_hours" in args && mcp_num(args,"since_hours") <= 0 do return "since_hours must be positive"
		if tool == "activity_process" && strings.trim_space(mcp_str(args,"name")) == "" && "pid" not_in args do return "Provide a name or pid"
		return ""
	}
	return "Unknown tool"
}

Mcp_Rpc_Error_Body :: struct {
	code:    int,
	message: string,
}

Mcp_Rpc_Error_Reply :: struct {
	jsonrpc: string,
	id:      json.Value,
	error:   Mcp_Rpc_Error_Body,
}

mcp_rpc_error :: proc(id: json.Value, code: int, message: string) -> string {
	return mcp_json(Mcp_Rpc_Error_Reply{
		jsonrpc = "2.0",
		id      = id,
		error   = {code = code, message = message},
	})
}

mcp_handle_request_json :: proc(req_bytes: []byte, ctx: ^Mcp_Context, allocator := context.allocator) -> (resp_json: string, has_response: bool) {
	context.allocator = context.temp_allocator
	response, send := mcp_dispatch(req_bytes, ctx)
	if !send do return "", false
	return strings.clone(response, allocator), true
}

mcp_dispatch :: proc(req_bytes: []byte, ctx: ^Mcp_Context) -> (string, bool) {
	req, err := json.parse(req_bytes, .JSON, true)
	if err != nil do return mcp_rpc_error(nil, -32700, "Parse error"), true
	defer json.destroy_value(req)
	obj := req.(json.Object) or_else nil
	method, valid := obj["method"].(string)
	id, present := obj["id"]
	if !valid || mcp_str(obj, "jsonrpc") != "2.0" {
		return mcp_rpc_error(nil, -32600, "Invalid Request"), true
	}
	if !present do return "", false
	#partial switch id in id {
	case json.Object, json.Array, bool:
		return mcp_rpc_error(nil, -32600, "Invalid Request"), true
	}
	result: string
	switch method {
	case "initialize":
		result = strings.concatenate({
			`{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"hw-activity-monitor","version":`,
			mcp_json(VERSION),
			`},"instructions":"Read live macOS process activity (activity_current), 8-hour minute history (activity_history), single process/PID deep dives (activity_process), runaway alerts (activity_alerts), and watchdog budgets/status (activity_config)."}`,
		})
	case "ping":
		result = "{}"
	case "tools/list":
		result = MCP_TOOLS
	case "tools/call":
		params := obj["params"].(json.Object) or_else nil
		tool := mcp_str(params, "name")
		args: json.Object
		if raw_args, has_args := params["arguments"]; has_args && raw_args != nil {
			if _, is_null := raw_args.(json.Null); !is_null {
				ok: bool
				args, ok = raw_args.(json.Object)
				if !ok do return mcp_rpc_error(id, -32602, "Invalid params"), true
			}
		}
		if tool == "" do return mcp_rpc_error(id, -32602, "Invalid params"), true
		message := mcp_validate(tool, args)
		failed := message != ""
		if !failed {
			switch tool {
			case "activity_current", "activity_process": message = mcp_live(ctx, args, tool == "activity_process")
			case "activity_history": message = mcp_history(ctx, args)
			case "activity_alerts": message = mcp_alerts(ctx, args)
			case "activity_config": message = mcp_config(ctx)
			}
		}
		prefix := `{"isError":true,` if failed else "{"
		result = strings.concatenate({prefix, `"content":[{"type":"text","text":`, mcp_json(message), "}]}"})
	case:
		return mcp_rpc_error(id, -32601, "Method not found"), true
	}
	// The catalog is formatted for humans. A stdio record must occupy one line.
	if method == "tools/list" do result = strings.join(strings.split_lines(result), "")
	return strings.concatenate({`{"jsonrpc":"2.0","id":`, mcp_json(id), `,"result":`, result, "}"}), true
}

// === Section: Stdio transport (mcp_frame) ===

MCP_MAX_REQUEST :: 8 << 20

// Stands in for a request over the cap. It is not JSON, so the dispatcher
// answers with a parse error and the session continues.
MCP_OVERSIZED_REQUEST :: "oversized request"

MCP_LENGTH_HEADER :: "Content-Length:"
MCP_TYPE_HEADER :: "Content-Type:"

mcp_has_header :: proc(line, key: string) -> bool {
	return len(line) >= len(key) && strings.equal_fold(line[:len(key)], key)
}

// mcp_read_line reads one line without ever holding more than MCP_MAX_REQUEST
// bytes of it. An oversized line is consumed to its newline and dropped. ok is
// false at the end of input.
mcp_read_line :: proc(reader: ^bufio.Reader) -> (line: string, oversized, ok: bool) {
	buffer: [dynamic]byte
	for {
		chunk, err := bufio.reader_read_slice(reader, '\n')
		if len(chunk) == 0 && err == nil do return "", oversized, false
		if !oversized {
			if len(buffer) + len(chunk) > MCP_MAX_REQUEST {
				oversized = true
				delete(buffer)
				buffer = nil
			} else {
				append(&buffer, ..chunk)
			}
		}
		if err == .Buffer_Full do continue
		return string(buffer[:]), oversized, err == nil || oversized || len(buffer) > 0
	}
}

mcp_frame_read :: proc(reader: ^bufio.Reader) -> (data: []byte, framed, ok: bool) {
	for {
		line, oversized, line_ok := mcp_read_line(reader)
		if !line_ok do return nil, false, false
		if oversized do return transmute([]byte)strings.clone(MCP_OVERSIZED_REQUEST), false, true
		header := strings.trim_space(line)
		if header == "" do continue
		if !mcp_has_header(header, MCP_LENGTH_HEADER) && !mcp_has_header(header, MCP_TYPE_HEADER) {
			return transmute([]byte)header, false, true
		}
		length := -1
		for {
			if mcp_has_header(header, MCP_LENGTH_HEADER) {
				parsed_len, parsed := strconv.parse_int(strings.trim_space(header[len(MCP_LENGTH_HEADER):]), 10)
				if !parsed || parsed_len < 0 do return nil, true, false
				length = parsed_len
			}
			extra, extra_oversized, extra_ok := mcp_read_line(reader)
			if !extra_ok || extra_oversized do return nil, true, false
			header = strings.trim_space(extra)
			if header == "" do break
		}
		if length < 0 do return nil, true, false
		if length > MCP_MAX_REQUEST {
			_, discard_err := bufio.reader_discard(reader, length)
			if discard_err != nil do return nil, true, false
			return transmute([]byte)strings.clone(MCP_OVERSIZED_REQUEST), true, true
		}
		body := make([]byte, length)
		for n := 0; n < length; {
			count, e := bufio.reader_read(reader, body[n:])
			if count == 0 || e != nil do return nil, true, false
			n += count
		}
		return body, true, true
	}
}

mcp_frame_write :: proc(file: ^os.File, response: string, framed: bool) -> bool {
	parts := [3]string{"", response, "\n"}
	if framed {
		parts[0] = fmt.tprintf("Content-Length: %d\r\n\r\n", len(response))
		parts[2] = ""
	}
	for part in parts {
		for offset := 0; offset < len(part); {
			n, err := os.write_string(file, part[offset:])
			if n <= 0 || err != nil do return false
			offset += n
		}
	}
	return true
}

run_mcp :: proc(config_path_override := "") {
	ctx := Mcp_Context{config_path_override = config_path_override}
	reader: bufio.Reader
	bufio.reader_init(&reader, os.to_reader(os.stdin))
	defer bufio.reader_destroy(&reader)
	for {
		defer free_all(context.temp_allocator)
		context.allocator = context.temp_allocator
		request, framed, ok := mcp_frame_read(&reader)
		if !ok do return
		response, send := mcp_handle_request_json(request, &ctx, context.temp_allocator)
		if send && !mcp_frame_write(os.stdout, response, framed) do return
	}
}

// === Section: Data sources (mcp_load) ===

mcp_iso :: proc(sec: i64) -> string {
	return timestamp_iso8601(time.unix(sec, 0))
}

mcp_now :: proc() -> i64 {
	return time.time_to_unix(time.now())
}

mcp_log_path :: proc(ctx: ^Mcp_Context) -> string {
	if ctx.log_path_override != "" do return ctx.log_path_override
	home, err := os.user_home_dir(context.allocator)
	if err != nil do return ""
	return fmt.tprintf("%s/Library/Logs/hw_activity_monitor.jsonl", home)
}

mcp_config_path :: proc(ctx: ^Mcp_Context) -> string {
	if ctx.config_path_override != "" do return ctx.config_path_override
	return config_path()
}

mcp_rollup_path :: proc(ctx: ^Mcp_Context) -> string {
	if ctx.rollup_path_override != "" do return ctx.rollup_path_override
	return rollup_path()
}

mcp_load_config :: proc(ctx: ^Mcp_Context) -> Config {
	cfg := config_defaults()
	config_load(&cfg, mcp_config_path(ctx))
	config_validate(&cfg)
	return cfg
}

mcp_load_state :: proc(ctx: ^Mcp_Context) -> (Ipc_Snapshot, bool) {
	if ctx.mock_snapshot != nil do return ctx.mock_snapshot^, true
	return ipc_client_query_state(ctx.socket_path_override)
}

mcp_scan :: proc(ctx: ^Mcp_Context) -> Ipc_Snapshot {
	s: Sampler
	defer sampler_destroy(&s)
	sampler_scan(&s)
	time.sleep(time.Second)
	samples := sampler_scan(&s)
	cores := max(1, os.get_processor_core_count())
	tracker: Tracker
	cfg := mcp_load_config(ctx)
	now_unix := mcp_now()
	orphans := orphan_stopped_detect(samples, now_unix, cfg.orphan_stopped_grace_seconds, cfg.safelist, context.temp_allocator)
	snap := ipc_build_snapshot(group_samples(samples), samples, nil, &tracker, cfg,
	                           ui_total_percent(samples, cores), cores, time.tick_now(), now_unix, orphans = orphans)
	snap.daemon_pid = 0
	return snap
}

// mcp_live_groups counts running processes by executable name without measuring
// them, so it needs no second scan. Only name, count, and pids are meaningful.
mcp_live_groups :: proc() -> []Group_Sample {
	count := darwin.proc_listallpids(nil, 0)
	if count <= 0 do return nil
	pids := make([]i32, int(count)+64, context.temp_allocator)
	listed := darwin.proc_listallpids(raw_data(pids), i32(len(pids)*size_of(i32)))
	if listed <= 0 do return nil
	samples := make([dynamic]Process_Sample, 0, len(pids), context.temp_allocator)
	path: [posix.PATH_MAX]byte
	for pid in pids[:min(int(listed), len(pids))] {
		if pid <= 0 do continue
		length := darwin.proc_pidpath(posix.pid_t(pid), &path[0], u32(len(path)))
		if length <= 0 do continue
		name := filepath.base(string(path[:length]))
		append(&samples, Process_Sample{pid = pid, name = strings.clone(name, context.temp_allocator)})
	}
	return group_samples(samples[:])
}

Mcp_Daemon_Status :: struct {
	ipc_reachable:           bool,
	socket_path:             string,
	daemon_pid:              i32,
	version:                 string,
	last_sample_unix:        i64,
	last_sample_iso:         string,
	last_sample_age_seconds: i64,
}

Mcp_Data_Files :: struct {
	config_path:       string,
	rollup_path:       string,
	rollup_exists:     bool,
	rollup_size_bytes: i64,
	log_path:          string,
	log_exists:        bool,
	log_size_bytes:    i64,
}

Mcp_Config_Reply :: struct {
	daemon: Mcp_Daemon_Status,
	config: Config,
	files:  Mcp_Data_Files,
}

mcp_config :: proc(ctx: ^Mcp_Context) -> string {
	snap, live := mcp_load_state(ctx)
	defer if live && ctx.mock_snapshot == nil {
		ipc_snapshot_destroy(&snap)
	}
	cfg := snap.config
	iso := ""
	age: i64
	if live {
		iso = mcp_iso(snap.captured_unix)
		age = max(0, mcp_now()-snap.captured_unix)
	} else {
		cfg = mcp_load_config(ctx)
	}
	socket := ctx.socket_path_override
	if socket == "" do socket = ipc_socket_path()
	log, roll := mcp_log_path(ctx), mcp_rollup_path(ctx)
	li, le := os.stat(log, context.allocator)
	ri, re := os.stat(roll, context.allocator)
	return mcp_json(Mcp_Config_Reply{
		daemon = {
			ipc_reachable           = live,
			socket_path             = socket,
			daemon_pid              = snap.daemon_pid,
			version                 = snap.version,
			last_sample_unix        = snap.captured_unix,
			last_sample_iso         = iso,
			last_sample_age_seconds = age,
		},
		config = cfg,
		files = {
			config_path       = mcp_config_path(ctx),
			rollup_path       = roll,
			rollup_exists     = re == nil,
			rollup_size_bytes = ri.size,
			log_path          = log,
			log_exists        = le == nil,
			log_size_bytes    = li.size,
		},
	})
}

// === Section: Current activity and process investigation (mcp_live) ===

MCP_MB :: 1048576.0

Mcp_Ranked :: struct {
	index, rank: int,
	score: f64,
}

mcp_higher :: proc(a, b: Mcp_Ranked) -> bool {
	if a.score != b.score do return a.score > b.score
	if a.rank != b.rank do return a.rank < b.rank
	return a.index < b.index
}

mcp_matches :: proc(value, lower_query: string) -> bool {
	return lower_query == "" || strings.contains(strings.to_lower(value), lower_query)
}

// mcp_selected decides whether a history or alert row belongs in the reply. An
// investigation with an empty query keeps only the resolved names.
mcp_selected :: proc(name, lower_query: string, names: map[string]bool, investigate: bool) -> bool {
	if names[name] do return true
	if investigate && lower_query == "" do return false
	return mcp_matches(name, lower_query)
}

mcp_live_score :: proc(g: Ipc_Group, sort: string) -> f64 {
	switch sort {
	case "cpu": return g.cpu_percent
	case "memory": return f64(g.memory_bytes)
	case "gpu": return g.gpu_percent
	case "disk_write": return g.disk_write_bps
	case "window_cpu": return g.window_cpu_avg
	case "window_memory_growth": return f64(g.window_memory_growth)
	}
	return g.urgency
}

mcp_process_higher :: proc(a, b: Ipc_Process) -> bool {
	if a.cpu_percent != b.cpu_percent do return a.cpu_percent > b.cpu_percent
	if a.memory_bytes != b.memory_bytes do return a.memory_bytes > b.memory_bytes
	return a.pid < b.pid
}

Mcp_Process_Out :: struct {
	pid:            i32,
	ppid:           i32,
	state:          string,
	start_unix:     i64,
	name:           string,
	detail:         string,
	cpu_percent:    f64,
	gpu_percent:    f64,
	memory_bytes:   u64,
	memory_mb:      f64,
	disk_write_bps: f64,
}

Mcp_Orphan_Process_Out :: struct {
	pid:          i32,
	ppid:         i32,
	name:         string,
	detail:       string,
	memory_bytes: u64,
	memory_mb:    f64,
	start_unix:   i64,
	age_seconds:  i64,
}

Mcp_Orphan_Summary_Out :: struct {
	count:              int,
	total_memory_bytes: u64,
	total_memory_mb:    f64,
	oldest_age_seconds: i64,
	processes:          []Mcp_Orphan_Process_Out,
}

Mcp_Group_Out :: struct {
	rank:                       int,
	name:                       string,
	count:                      int,
	safelisted:                 bool,
	cpu_percent:                f64,
	gpu_percent:                f64,
	memory_bytes:               u64,
	memory_mb:                  f64,
	disk_write_bps:             f64,
	disk_write_mb_per_s:        f64,
	window_cpu_avg:             f64,
	window_cpu_peak:            f64,
	window_memory_growth_bytes: i64,
	window_memory_growth_mb:    f64,
	window_memory_peak_bytes:   u64,
	window_disk_write_avg_bps:  f64,
	window_disk_write_peak_bps: f64,
	window_samples:             int,
	pids:                       []i32,
	processes:                  []Mcp_Process_Out `json:"processes,omitempty"`,
}

Mcp_Current_Summary :: struct {
	total_cpu_percent: f64,
	cpu_cores:         int,
	process_count:     int,
	group_count:       int,
	returned_groups:   int,
	daemon_pid:        i32,
	version:           string,
	interval_seconds:  f64,
	window_seconds:    f64,
}

Mcp_Current_Reply :: struct {
	source:           string,
	captured_at:      string,
	captured_unix:    i64,
	age_seconds:      i64,
	summary:          Mcp_Current_Summary,
	active_episodes:  []Ipc_Episode,
	orphaned_stopped: Mcp_Orphan_Summary_Out,
	groups:           []Mcp_Group_Out,
}

// mcp_orphans reports every orphaned stopped process, or for an investigation
// only those matching the PID and query, with totals over the matches.
mcp_orphans :: proc(summary: Orphan_Stopped_Summary, investigate: bool, pid: i32, lower_query: string) -> Mcp_Orphan_Summary_Out {
	out := Mcp_Orphan_Summary_Out{
		count              = summary.count,
		total_memory_bytes = summary.total_memory_bytes,
		oldest_age_seconds = summary.oldest_age_seconds,
	}
	if investigate do out = {}
	rows := make([dynamic]Mcp_Orphan_Process_Out, 0, len(summary.processes))
	for p in summary.processes {
		if investigate {
			if pid != 0 && p.pid != pid do continue
			if !mcp_matches(p.name, lower_query) && !mcp_matches(p.detail, lower_query) do continue
			out.count += 1
			out.total_memory_bytes += p.memory_bytes
			out.oldest_age_seconds = max(out.oldest_age_seconds, p.age_seconds)
		}
		append(&rows, Mcp_Orphan_Process_Out{
			pid          = p.pid,
			ppid         = p.ppid,
			name         = p.name,
			detail       = p.detail,
			memory_bytes = p.memory_bytes,
			memory_mb    = f64(p.memory_bytes) / MCP_MB,
			start_unix   = p.start_unix,
			age_seconds  = p.age_seconds,
		})
	}
	out.total_memory_mb = f64(out.total_memory_bytes) / MCP_MB
	out.processes = rows[:]
	return out
}

mcp_live :: proc(ctx: ^Mcp_Context, args: json.Object, investigate: bool) -> string {
	snap, live := mcp_load_state(ctx)
	if !live do snap = mcp_scan(ctx)
	defer if ctx.mock_snapshot == nil {
		ipc_snapshot_destroy(&snap)
	}
	query := strings.to_lower(mcp_str(args, "name"))
	pid := i32(mcp_num(args, "pid"))
	sort := mcp_str(args, "sort", "urgency")
	limit := mcp_limit(args, "limit", 25, 200)
	process_limit := mcp_limit(args, "process_limit", 50 if query != "" || pid != 0 else 10, 100)
	if investigate {
		limit = len(snap.groups)
		process_limit = len(snap.processes)
	}
	by_pid := make(map[i32]Ipc_Process, len(snap.processes))
	for p in snap.processes do by_pid[p.pid] = p
	matches: [dynamic]Mcp_Ranked
	for g, i in snap.groups {
		if g.safelisted && !mcp_bool(args, "include_safelisted", true) do continue
		if g.cpu_percent < mcp_num(args, "min_cpu_percent") || f64(g.memory_bytes)/MCP_MB < mcp_num(args, "min_memory_mb") do continue
		name_ok := mcp_matches(g.name, query)
		found := pid == 0 && name_ok
		if !found {
			for member in g.pids {
				if pid != 0 && pid != member do continue
				if name_ok || mcp_matches(by_pid[member].detail, query) {
					found = true
					break
				}
			}
		}
		if found do append(&matches, Mcp_Ranked{i, g.rank, mcp_live_score(g, sort)})
	}
	slice.sort_by(matches[:], mcp_higher)
	names := make(map[string]bool)
	groups: [dynamic]Mcp_Group_Out
	for item in matches[:min(limit, len(matches))] {
		g := snap.groups[item.index]
		names[g.name] = true
		pids: [dynamic]i32
		members: [dynamic]Ipc_Process
		group_match := mcp_matches(g.name, query)
		for member in g.pids {
			if pid != 0 && pid != member do continue
			p, exists := by_pid[member]
			if investigate && !group_match && !mcp_matches(p.detail, query) do continue
			append(&pids, member)
			if exists do append(&members, p)
		}
		row := Mcp_Group_Out{
			rank                       = g.rank,
			name                       = g.name,
			count                      = g.count,
			safelisted                 = g.safelisted,
			cpu_percent                = g.cpu_percent,
			gpu_percent                = g.gpu_percent,
			memory_bytes               = g.memory_bytes,
			memory_mb                  = f64(g.memory_bytes) / MCP_MB,
			disk_write_bps             = g.disk_write_bps,
			disk_write_mb_per_s        = g.disk_write_bps / MCP_MB,
			window_cpu_avg             = g.window_cpu_avg,
			window_cpu_peak            = g.window_cpu_peak,
			window_memory_growth_bytes = g.window_memory_growth,
			window_memory_growth_mb    = f64(g.window_memory_growth) / MCP_MB,
			window_memory_peak_bytes   = g.window_memory_peak,
			window_disk_write_avg_bps  = g.window_disk_avg,
			window_disk_write_peak_bps = g.window_disk_peak,
			window_samples             = g.window_samples,
			pids                       = pids[:],
		}
		if mcp_bool(args, "include_processes", true) {
			slice.sort_by(members[:], mcp_process_higher)
			processes: [dynamic]Mcp_Process_Out
			for p in members[:min(process_limit, len(members))] {
				append(&processes, Mcp_Process_Out{
					pid            = p.pid,
					ppid           = p.ppid,
					state          = p.state,
					start_unix     = p.start_unix,
					name           = p.name,
					detail         = p.detail,
					cpu_percent    = p.cpu_percent,
					gpu_percent    = p.gpu_percent,
					memory_bytes   = p.memory_bytes,
					memory_mb      = f64(p.memory_bytes) / MCP_MB,
					disk_write_bps = p.disk_write_bps,
				})
			}
			row.processes = processes[:]
		}
		append(&groups, row)
	}
	episodes: [dynamic]Ipc_Episode
	for ep in snap.active_episodes {
		if !investigate || names[ep.name] do append(&episodes, ep)
	}
	current := mcp_json(Mcp_Current_Reply{
		source          = "live_daemon" if live else "on_demand_scan",
		captured_at     = mcp_iso(snap.captured_unix),
		captured_unix   = snap.captured_unix,
		age_seconds     = max(0, mcp_now()-snap.captured_unix),
		summary         = {
			total_cpu_percent = snap.total_cpu_percent,
			cpu_cores         = snap.cpu_cores,
			process_count     = snap.process_count,
			group_count       = len(snap.groups),
			returned_groups   = len(groups),
			daemon_pid        = snap.daemon_pid,
			version           = snap.version,
			interval_seconds  = snap.config.interval_seconds,
			window_seconds    = snap.config.window_seconds,
		},
		active_episodes = episodes[:],
		orphaned_stopped = mcp_orphans(snap.orphaned_stopped, investigate, pid, query),
		groups          = groups[:],
	})
	if !investigate do return current
	history, alerts: string
	if pid != 0 && len(names) == 0 {
		// An unresolved PID has no name to look up, and must never broaden the
		// search to every group.
		now := mcp_now()
		log_path := mcp_log_path(ctx)
		history = mcp_json(Mcp_History_Reply{
			source       = "not_queried",
			now_unix     = now,
			now_iso      = mcp_iso(now),
			window_hours = clamp(mcp_num(args, "hours", 8), 0.05, 8),
		})
		alerts = mcp_json(Mcp_Alerts_Reply{log_path = log_path, exists = os.exists(log_path)})
	} else {
		// A detail or PID can resolve to a completely different executable name,
		// so names always count. A name query also keeps exited groups it matches.
		filter := query if pid == 0 else ""
		live_groups := make([]Group_Sample, len(snap.groups))
		for g, i in snap.groups {
			live_groups[i].name = g.name
			live_groups[i].count = g.count
		}
		history = mcp_history(ctx, args, names, true, filter, live_groups)
		alerts = mcp_alerts(ctx, args, names, true, filter)
	}
	return strings.concatenate({`{"current":`, current, `,"history":`, history, `,"alerts":`, alerts, "}"})
}

// === Section: Minute rollups (mcp_history) ===

mcp_history_score :: proc(g: Ipc_Rollup_Group, sort: string) -> f64 {
	switch sort {
	case "cpu_seconds": return g.cpu_seconds
	case "cpu_peak": return g.cpu_peak_percent
	case "cpu_avg": return g.cpu_avg_percent
	case "memory_peak": return f64(g.memory_peak_bytes)
	case "memory_avg": return f64(g.memory_avg_bytes)
	case "disk_write": return f64(g.disk_write_bytes)
	}
	return g.urgency
}

Mcp_Rollup_Bucket_Out :: struct {
	minute_unix:         i64,
	minute_iso:          string,
	samples:             u32,
	cpu_avg:             f64,
	cpu_peak:            f64,
	cpu_seconds:         f64,
	memory_avg_bytes:    u64,
	memory_peak_bytes:   u64,
	disk_write_bytes:    u64,
	disk_write_peak_bps: f64,
}

Mcp_Rollup_Group_Out :: struct {
	name:                  string,
	rank:                  int,
	active:                bool,
	status:                string,
	active_count:          int,
	active_minutes:        int,
	last_seen_ago_seconds: i64,
	cpu_seconds:           f64,
	cpu_avg_percent:       f64,
	cpu_peak_percent:      f64,
	urgency:               f64,
	memory_avg_bytes:      u64,
	memory_peak_bytes:     u64,
	memory_avg_mb:         f64,
	memory_peak_mb:        f64,
	disk_write_bytes:      u64,
	disk_write_mb:         f64,
	disk_write_peak_bps:   f64,
	buckets:               []Mcp_Rollup_Bucket_Out `json:"buckets,omitempty"`,
}

Mcp_History_Reply :: struct {
	source:                string,
	now_unix:              i64,
	now_iso:               string,
	window_hours:          f64,
	recorded_span_seconds: i64,
	total_groups:          int,
	active_groups:         int,
	exited_groups:         int,
	returned_groups:       int,
	groups:                []Mcp_Rollup_Group_Out,
}

// mcp_history reports minute rollups. An investigation keeps the groups listed in
// names plus those matching filter. live_groups marks active groups when the
// daemon is unreachable; without it the running processes are counted.
mcp_history :: proc(
	ctx: ^Mcp_Context,
	args: json.Object,
	names: map[string]bool = nil,
	investigate := false,
	filter := "",
	live_groups: []Group_Sample = nil,
) -> string {
	hours := clamp(mcp_num(args, "hours", 8), 0.05, 8)
	buckets := mcp_bool(args, "include_buckets", investigate)
	name := filter if investigate else mcp_str(args, "name")
	query := strings.to_lower(name)
	sort := mcp_str(args, "sort", "urgency")
	active_only := mcp_bool(args, "active_only")
	exited_only := mcp_bool(args, "exited_only")
	activity := ""
	if active_only {
		activity = "active"
	} else if exited_only {
		activity = "exited"
	}
	row_limit := 0 if investigate else mcp_limit(args, "limit", 25, 200)
	// Cap bucketed groups even for a name/investigate query: limit=200 with
	// buckets for every match would build a multi-MB reply past the IPC deadline.
	bucket_limit := 0
	if buckets do bucket_limit = 20 if (investigate || query != "") else 5
	name_list := make([dynamic]string, 0, len(names))
	for wanted in names do append(&name_list, wanted)
	data: Ipc_Rollup_Data
	live := true
	if ctx.mock_rollup != nil {
		data = ctx.mock_rollup^
	} else {
		data, live = ipc_client_query_rollup(
			hours, buckets, name, ctx.socket_path_override,
			sort = sort, limit = row_limit, bucket_limit = bucket_limit, names = name_list[:], activity = activity,
		)
		if !live {
			running := live_groups
			if len(running) == 0 do running = mcp_live_groups()
			r: Rollup
			defer rollup_destroy(&r)
			now := mcp_now()
			rollup_load(&r, mcp_rollup_path(ctx), now)
			data = ipc_build_rollup_data(
				&r, running, now, mcp_load_config(ctx), hours, buckets, name,
				sort = sort, limit = row_limit, bucket_limit = bucket_limit, names = name_list[:], activity = activity,
			)
		}
	}
	defer if ctx.mock_rollup == nil {
		ipc_rollup_data_destroy(&data)
	}
	matches: [dynamic]Mcp_Ranked
	for g, i in data.groups {
		if !mcp_selected(g.name, query, names, investigate) do continue
		if active_only && !g.active do continue
		if exited_only && g.active do continue
		append(&matches, Mcp_Ranked{i, g.rank, mcp_history_score(g, sort)})
	}
	slice.sort_by(matches[:], mcp_higher)
	limit := len(matches) if investigate else row_limit
	rows: [dynamic]Mcp_Rollup_Group_Out
	for item, i in matches[:min(limit, len(matches))] {
		g := data.groups[item.index]
		row := Mcp_Rollup_Group_Out{
			name                  = g.name,
			rank                  = g.rank,
			active                = g.active,
			status                = "active" if g.active else "exited",
			active_count          = g.active_count,
			active_minutes        = g.active_minutes,
			last_seen_ago_seconds = g.last_seen_ago_seconds,
			cpu_seconds           = g.cpu_seconds,
			cpu_avg_percent       = g.cpu_avg_percent,
			cpu_peak_percent      = g.cpu_peak_percent,
			urgency               = g.urgency,
			memory_avg_bytes      = g.memory_avg_bytes,
			memory_peak_bytes     = g.memory_peak_bytes,
			memory_avg_mb         = f64(g.memory_avg_bytes) / MCP_MB,
			memory_peak_mb        = f64(g.memory_peak_bytes) / MCP_MB,
			disk_write_bytes      = g.disk_write_bytes,
			disk_write_mb         = f64(g.disk_write_bytes) / MCP_MB,
			disk_write_peak_bps   = g.disk_write_peak_bps,
		}
		if buckets && i < bucket_limit {
			points: [dynamic]Mcp_Rollup_Bucket_Out
			for b in g.buckets {
				append(&points, Mcp_Rollup_Bucket_Out{
					minute_unix         = b.minute,
					minute_iso          = mcp_iso(b.minute),
					samples             = b.samples,
					cpu_avg             = b.cpu_avg,
					cpu_peak            = b.cpu_peak,
					cpu_seconds         = b.cpu_seconds,
					memory_avg_bytes    = b.memory_avg_bytes,
					memory_peak_bytes   = b.memory_peak_bytes,
					disk_write_bytes    = b.disk_write_bytes,
					disk_write_peak_bps = b.disk_write_peak,
				})
			}
			row.buckets = points[:]
		}
		append(&rows, row)
	}
	return mcp_json(Mcp_History_Reply{
		source                = "live_daemon" if live else "disk_rollup",
		now_unix              = data.now_unix,
		now_iso               = mcp_iso(data.now_unix),
		window_hours          = data.window_hours,
		recorded_span_seconds = data.recorded_span_seconds,
		total_groups          = data.total_groups,
		active_groups         = data.active_groups,
		exited_groups         = data.exited_groups,
		returned_groups       = len(rows),
		groups                = rows[:],
	})
}

// === Section: Append-only event log (mcp_alerts) ===

// Reading backwards stops after this many consecutive events older than the
// cutoff by more than the skew, which tolerates small clock corrections.
MCP_ALERT_STALE_LIMIT :: 3
MCP_ALERT_SKEW_SECONDS :: i64(60)
MCP_ALERT_TAIL_BYTES :: 2 << 20 // bounded tail read; the log on disk may be tens of MB

// mcp_read_log_tail reads at most the last MCP_ALERT_TAIL_BYTES of the
// append-only log, dropping the first partial line when the window starts
// mid-line. The result is owned by allocator.
mcp_read_log_tail :: proc(path: string, allocator := context.allocator) -> ([]u8, bool) {
	info, stat_err := os.stat(path, context.temp_allocator)
	if stat_err != nil do return nil, false
	offset: i64
	if info.size > MCP_ALERT_TAIL_BYTES do offset = info.size - MCP_ALERT_TAIL_BYTES
	file, open_err := os.open(path, {.Read})
	if open_err != nil do return nil, false
	defer os.close(file)
	if offset > 0 {
		if _, seek_err := os.seek(file, offset, .Start); seek_err != nil do return nil, false
	}
	buf := make([]u8, int(info.size - offset), allocator)
	read_n := 0
	for read_n < len(buf) {
		n, read_err := os.read(file, buf[read_n:])
		if read_err != nil || n == 0 do break
		read_n += n
	}
	buf = buf[:read_n]
	if offset > 0 {
		newline := -1
		for b, index in buf[:read_n] {
			if b == '\n' {
				newline = index
				break
			}
		}
		if newline < 0 {
			delete(buf, allocator)
			return nil, true // the whole window is one partial line
		}
		trimmed := make([]u8, len(buf) - newline - 1, allocator)
		copy(trimmed, buf[newline + 1:])
		delete(buf, allocator)
		buf = trimmed
	}
	return buf, true
}

Mcp_Alerts_Reply :: struct {
	log_path:       string,
	exists:         bool,
	total_matching: int,
	returned:       int,
	events:         []json.Value,
}

mcp_alerts :: proc(ctx: ^Mcp_Context, args: json.Object, names: map[string]bool = nil, investigate := false, filter := "") -> string {
	path := mcp_log_path(ctx)
	limit := mcp_limit(args, "limit", 50, 500)
	if investigate do limit = mcp_limit(args, "alert_limit", 20, 500)
	event := mcp_str(args, "event")
	if event == "" && mcp_bool(args, "alerts_only", true) do event = "alert"
	kind := mcp_str(args, "kind")
	query := filter if investigate else strings.to_lower(mcp_str(args, "name"))
	cutoff, stale_cutoff: string
	stale := 0
	if hours := mcp_num(args, "since_hours"); hours > 0 {
		// The daemon writes fixed-width UTC timestamps in chronological order.
		now := mcp_now()
		cutoff_unix := now - i64(min(hours*3600, f64(now)))
		cutoff = mcp_iso(cutoff_unix)
		stale_cutoff = mcp_iso(max(0, cutoff_unix-MCP_ALERT_SKEW_SECONDS))
	}
	raw, read_ok := mcp_read_log_tail(path, context.temp_allocator)
	events := make([dynamic]json.Value, 0, limit)
	defer for e in events do json.destroy_value(e)
	total := 0
	#reverse for line in strings.split_lines(string(raw)) {
		value, parse_err := json.parse(line, .JSON, true)
		if parse_err != nil do continue
		retained := false
		defer if !retained do json.destroy_value(value)
		obj, ok := value.(json.Object)
		if !ok || mcp_str(obj,"event") == "" do continue
		if cutoff != "" {
			moment := mcp_str(obj, "time")
			if moment == "" do continue
			stale = stale + 1 if moment < stale_cutoff else 0
			if stale >= MCP_ALERT_STALE_LIMIT do break
			if moment < cutoff do continue
		}
		if event != "" && event != "all" && mcp_str(obj,"event") != event do continue
		if kind != "" && mcp_str(obj,"kind") != kind do continue
		if !mcp_selected(mcp_str(obj,"name"), query, names, investigate) do continue
		total += 1
		if len(events) < limit {
			append(&events, value)
			retained = true
		}
	}
	return mcp_json(Mcp_Alerts_Reply{
		log_path       = path,
		exists         = read_ok || os.exists(path),
		total_matching = total,
		returned       = len(events),
		events         = events[:],
	})
}
