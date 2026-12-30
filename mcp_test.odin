// MCP stdio protocol, framing, and tool tests. All tests run deterministically
// using injected fixtures or isolated temporary files/sockets.

package activity_monitor

import "core:bufio"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

@(private="file")
mcp_test_snapshot :: proc() -> Ipc_Snapshot {
	cfg := config_defaults()
	p1 := slice.clone([]i32{101, 102}, context.temp_allocator)
	p2 := slice.clone([]i32{201}, context.temp_allocator)
	p3 := slice.clone([]i32{301}, context.temp_allocator)
	groups := slice.clone([]Ipc_Group{
		{
			rank                 = 1,
			name                 = "python3",
			count                = 2,
			safelisted           = false,
			urgency              = 2.1,
			cpu_percent          = 130.0,
			gpu_percent          = 5.0,
			memory_bytes         = 1500 * (1 << 20),
			disk_write_bps       = 2 * (1 << 20),
			window_cpu_avg       = 110.0,
			window_cpu_peak      = 145.0,
			window_memory_growth = 250 * (1 << 20),
			window_memory_peak   = 1600 * (1 << 20),
			window_disk_avg      = 1 * (1 << 20),
			window_disk_peak     = 3 * (1 << 20),
			window_samples       = 12,
			pids                 = p1,
		},
		{
			rank                 = 2,
			name                 = "odin",
			count                = 1,
			safelisted           = true,
			urgency              = 1.5,
			cpu_percent          = 220.0,
			gpu_percent          = 0.0,
			memory_bytes         = 400 * (1 << 20),
			disk_write_bps       = 40 * (1 << 20),
			window_cpu_avg       = 90.0,
			window_cpu_peak      = 220.0,
			window_memory_growth = -10 * (1 << 20),
			window_memory_peak   = 500 * (1 << 20),
			window_disk_avg      = 20 * (1 << 20),
			window_disk_peak     = 40 * (1 << 20),
			window_samples       = 6,
			pids                 = p2,
		},
		{
			rank                 = 3,
			name                 = "MetalBench",
			count                = 1,
			safelisted           = false,
			urgency              = 0.8,
			cpu_percent          = 25.0,
			gpu_percent          = 88.0,
			memory_bytes         = 3000 * (1 << 20),
			disk_write_bps       = 0,
			window_cpu_avg       = 20.0,
			window_cpu_peak      = 30.0,
			window_memory_growth = 500 * (1 << 20),
			window_memory_peak   = 3000 * (1 << 20),
			window_disk_avg      = 0,
			window_disk_peak     = 0,
			window_samples       = 10,
			pids                 = p3,
		},
	}, context.temp_allocator)
	processes := slice.clone([]Ipc_Process{
		{pid = 101, ppid = 77, state = "R", start_unix = 1_700_000_000, name = "python3", detail = "train_model.py", cpu_percent = 115.0, gpu_percent = 5.0, memory_bytes = 1200 * (1 << 20), disk_write_bps = 2 * (1 << 20)},
		{pid = 102, ppid = 1, state = "T", start_unix = 1_700_000_100, name = "python3", detail = "http_server.py", cpu_percent = 15.0, gpu_percent = 0.0, memory_bytes = 300 * (1 << 20), disk_write_bps = 0},
		{pid = 201, name = "odin", detail = "build app", cpu_percent = 220.0, gpu_percent = 0.0, memory_bytes = 400 * (1 << 20), disk_write_bps = 40 * (1 << 20)},
		{pid = 301, name = "MetalBench", detail = "render_loop", cpu_percent = 25.0, gpu_percent = 88.0, memory_bytes = 3000 * (1 << 20), disk_write_bps = 0},
	}, context.temp_allocator)
	episodes := slice.clone([]Ipc_Episode{
		{kind = "cpu", name = "python3", sustained_seconds = 180, threshold_seconds = 300, alerted = false, cooldown_remaining_seconds = 0},
	}, context.temp_allocator)
	orphans := slice.clone([]Orphan_Stopped_Process{
		{pid = 102, ppid = 1, name = "python3", detail = "http_server.py", memory_bytes = 300 * (1 << 20), start_unix = 1_700_000_100, age_seconds = 5400},
		{pid = 401, ppid = 1, name = "vim", detail = "notes.txt", memory_bytes = 20 * (1 << 20), start_unix = 1_700_000_200, age_seconds = 9000},
	}, context.temp_allocator)
	return Ipc_Snapshot{
		captured_unix     = mcp_now() - 3,
		daemon_pid        = 4242,
		version           = "0.9.9-test",
		total_cpu_percent = 18.5,
		cpu_cores         = 12,
		process_count     = 4,
		config            = cfg,
		groups            = groups,
		processes         = processes,
		active_episodes   = episodes,
		orphaned_stopped  = {count = 2, total_memory_bytes = 320 * (1 << 20), oldest_age_seconds = 9000, processes = orphans},
	}
}

@(private="file")
mcp_test_rollup :: proc() -> Ipc_Rollup_Data {
	now := mcp_now()
	m1 := (now / 60 - 2) * 60
	m2 := (now / 60 - 1) * 60
	b1 := slice.clone([]Ipc_Rollup_Bucket{
		{minute = m1, samples = 12, cpu_avg = 90, cpu_peak = 120, cpu_seconds = 54, memory_avg_bytes = 1000 * (1 << 20), memory_peak_bytes = 1200 * (1 << 20), disk_write_bytes = 40 * (1 << 20), disk_write_peak = 2 * (1 << 20)},
		{minute = m2, samples = 12, cpu_avg = 100, cpu_peak = 145, cpu_seconds = 60, memory_avg_bytes = 1200 * (1 << 20), memory_peak_bytes = 1600 * (1 << 20), disk_write_bytes = 50 * (1 << 20), disk_write_peak = 3 * (1 << 20)},
	}, context.temp_allocator)
	b2 := slice.clone([]Ipc_Rollup_Bucket{
		{minute = m1 - 1800, samples = 10, cpu_avg = 100, cpu_peak = 200, cpu_seconds = 60, memory_avg_bytes = 2000 * (1 << 20), memory_peak_bytes = 2500 * (1 << 20), disk_write_bytes = 500 * (1 << 20), disk_write_peak = 25 * (1 << 20)},
	}, context.temp_allocator)
	groups := slice.clone([]Ipc_Rollup_Group{
		{
			rank                  = 1,
			name                  = "python3",
			active                = true,
			active_count          = 2,
			active_minutes        = 45,
			last_seen_ago_seconds = 0,
			cpu_seconds           = 1200,
			cpu_avg_percent       = 95,
			cpu_peak_percent      = 145,
			memory_avg_bytes      = 1100 * (1 << 20),
			memory_peak_bytes     = 1600 * (1 << 20),
			disk_write_bytes      = 90 * (1 << 20),
			disk_write_peak_bps   = 3 * (1 << 20),
			urgency               = 1.8,
			buckets               = b1,
		},
		{
			rank                  = 2,
			name                  = "exited_job",
			active                = false,
			active_count          = 0,
			active_minutes        = 15,
			last_seen_ago_seconds = 1800,
			cpu_seconds           = 900,
			cpu_avg_percent       = 100,
			cpu_peak_percent      = 200,
			memory_avg_bytes      = 2000 * (1 << 20),
			memory_peak_bytes     = 2500 * (1 << 20),
			disk_write_bytes      = 500 * (1 << 20),
			disk_write_peak_bps   = 25 * (1 << 20),
			urgency               = 1.2,
			buckets               = b2,
		},
	}, context.temp_allocator)
	return Ipc_Rollup_Data{
		now_unix              = now,
		window_hours          = 8,
		recorded_span_seconds = 7200,
		total_groups          = 2,
		active_groups         = 1,
		exited_groups         = 1,
		groups                = groups,
	}
}

@(private="file")
mcp_test_call_tool :: proc(t: ^testing.T, ctx: ^Mcp_Context, tool: string, args_json: string) -> (payload: json.Value, is_error: bool) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":`)
	strings.write_string(&b, log_string(tool))
	strings.write_string(&b, `,"arguments":`)
	strings.write_string(&b, args_json)
	strings.write_string(&b, `}}`)
	resp, ok := mcp_handle_request_json(transmute([]byte)strings.to_string(b), ctx, context.temp_allocator)
	testing.expect(t, ok, "tools/call should produce a response")

	parsed, err := json.parse(transmute([]byte)resp, .JSON, true, context.allocator)
	testing.expect(t, err == nil, "MCP response must be valid JSON")
	defer json.destroy_value(parsed)

	root := parsed.(json.Object)
	res := root["result"].(json.Object)
	if ie, has_ie := res["isError"].(bool); has_ie && ie {
		is_error = true
	}
	content := res["content"].(json.Array)
	testing.expect(t, len(content) == 1, "expected 1 content block")
	text := content[0].(json.Object)["text"].(string)
	if is_error {
		return strings.clone(text, context.allocator), true
	}
	inner, inner_err := json.parse(transmute([]byte)text, .JSON, true, context.allocator)
	testing.expect(t, inner_err == nil, "tool text payload must be valid JSON")
	return inner, false
}

@(test)
test_mcp_protocol_initialize_ping_list_and_errors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ctx: Mcp_Context

	// initialize
	init_req := `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{}}}`
	resp, ok := mcp_handle_request_json(transmute([]byte)init_req, &ctx, context.temp_allocator)
	testing.expect(t, ok, "initialize should reply")
	val, err := json.parse(transmute([]byte)resp, .JSON, true)
	testing.expect(t, err == nil, "initialize reply should be valid JSON")
	defer json.destroy_value(val)
	res := val.(json.Object)["result"].(json.Object)
	testing.expect_value(t, res["protocolVersion"].(string), "2024-11-05")
	testing.expect_value(t, res["serverInfo"].(json.Object)["name"].(string), "hw-activity-monitor")

	// notification produces no reply
	notif := `{"jsonrpc":"2.0","method":"notifications/initialized"}`
	_, notif_ok := mcp_handle_request_json(transmute([]byte)notif, &ctx, context.temp_allocator)
	testing.expect(t, !notif_ok, "notifications must not send a reply")

	// ping
	ping_resp, ping_ok := mcp_handle_request_json(transmute([]byte)string(`{"jsonrpc":"2.0","id":"p1","method":"ping"}`), &ctx, context.temp_allocator)
	testing.expect(t, ping_ok, "ping should reply")
	testing.expect(t, strings.contains(ping_resp, `"id":"p1"`), "ping should echo string id")

	// tools/list returns all 5 tools on one line
	list_resp, list_ok := mcp_handle_request_json(transmute([]byte)string(`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`), &ctx, context.temp_allocator)
	testing.expect(t, list_ok, "tools/list should reply")
	testing.expect(t, !strings.contains(list_resp, "\n"), "tools/list reply must be single-line")
	list_val, list_err := json.parse(transmute([]byte)list_resp, .JSON, true)
	testing.expect(t, list_err == nil, "tools/list reply must parse")
	defer json.destroy_value(list_val)
	tools := list_val.(json.Object)["result"].(json.Object)["tools"].(json.Array)
	testing.expect_value(t, len(tools), 5)

	// unknown method returns -32601
	unk_resp, unk_ok := mcp_handle_request_json(transmute([]byte)string(`{"jsonrpc":"2.0","id":3,"method":"bogus/method"}`), &ctx, context.temp_allocator)
	testing.expect(t, unk_ok, "unknown method should reply with error")
	testing.expect(t, strings.contains(unk_resp, "-32601"), "unknown method should return -32601")
}

@(test)
test_mcp_activity_current_filtering_and_sorting :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	snap := mcp_test_snapshot()
	ctx := Mcp_Context{mock_snapshot = &snap}

	// Default urgency sort
	v1, err1 := mcp_test_call_tool(t, &ctx, "activity_current", `{}`)
	testing.expect(t, !err1, "default activity_current should succeed")
	defer json.destroy_value(v1)
	o1 := v1.(json.Object)
	testing.expect_value(t, o1["source"].(string), "live_daemon")
	g1 := o1["groups"].(json.Array)
	testing.expect_value(t, len(g1), 3)
	testing.expect_value(t, g1[0].(json.Object)["name"].(string), "python3")

	// Sort by GPU + exclude safelisted
	v2, err2 := mcp_test_call_tool(t, &ctx, "activity_current", `{"sort":"gpu","include_safelisted":false}`)
	testing.expect(t, !err2, "gpu sort should succeed")
	defer json.destroy_value(v2)
	g2 := v2.(json.Object)["groups"].(json.Array)
	testing.expect_value(t, len(g2), 2)
	testing.expect_value(t, g2[0].(json.Object)["name"].(string), "MetalBench")

	// Search by process detail substring (case-insensitive)
	v3, err3 := mcp_test_call_tool(t, &ctx, "activity_current", `{"name":"TRAIN_MODEL"}`)
	testing.expect(t, !err3, "detail search should succeed")
	defer json.destroy_value(v3)
	g3 := v3.(json.Object)["groups"].(json.Array)
	testing.expect_value(t, len(g3), 1)
	testing.expect_value(t, g3[0].(json.Object)["name"].(string), "python3")

	// Filter by PID
	v4, err4 := mcp_test_call_tool(t, &ctx, "activity_current", `{"pid":102}`)
	testing.expect(t, !err4, "pid filter should succeed")
	defer json.destroy_value(v4)
	g4 := v4.(json.Object)["groups"].(json.Array)
	testing.expect_value(t, len(g4), 1)
	procs4 := g4[0].(json.Object)["processes"].(json.Array)
	testing.expect_value(t, len(procs4), 1)
	testing.expect_value(t, procs4[0].(json.Object)["pid"].(i64), i64(102))

	// Sort by window_memory_growth
	v5, err5 := mcp_test_call_tool(t, &ctx, "activity_current", `{"sort":"window_memory_growth","limit":1}`)
	testing.expect(t, !err5, "memory growth sort should succeed")
	defer json.destroy_value(v5)
	g5 := v5.(json.Object)["groups"].(json.Array)
	testing.expect_value(t, len(g5), 1)
	testing.expect_value(t, g5[0].(json.Object)["name"].(string), "MetalBench")
}

@(test)
test_mcp_orphaned_stopped_current_process_and_alerts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	log_file := fmt.tprintf("/tmp/hw_am_mcp_orphan_%d.jsonl", os.get_pid())
	defer _ = os.remove(log_file)
	now_iso := mcp_iso(mcp_now())
	lines := strings.concatenate({
		`{"time":"`, now_iso, `","event":"alert","kind":"orphaned_stopped","name":"python3","processes":2}`, "\n",
		`{"time":"`, now_iso, `","event":"alert","kind":"cpu","name":"python3"}`, "\n",
	}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(log_file, transmute([]byte)lines) == nil, "the log must save")

	snap := mcp_test_snapshot()
	rollup := mcp_test_rollup()
	ctx := Mcp_Context{log_path_override = log_file, mock_snapshot = &snap, mock_rollup = &rollup}

	// The PID filter narrows the groups; the orphan summary stays system-wide.
	vc, errc := mcp_test_call_tool(t, &ctx, "activity_current", `{"pid":102}`)
	defer json.destroy_value(vc)
	testing.expect(t, !errc, "activity_current should succeed")
	current := vc.(json.Object)
	process := current["groups"].(json.Array)[0].(json.Object)["processes"].(json.Array)[0].(json.Object)
	testing.expect_value(t, process["ppid"].(i64), i64(1))
	testing.expect_value(t, process["state"].(string), "T")
	testing.expect_value(t, process["start_unix"].(i64), i64(1_700_000_100))
	orphaned := current["orphaned_stopped"].(json.Object)
	testing.expect_value(t, orphaned["count"].(i64), i64(2))
	testing.expect_value(t, orphaned["total_memory_bytes"].(i64), i64(320 * (1 << 20)))
	testing.expect_value(t, mcp_num(orphaned, "total_memory_mb"), 320.0)
	testing.expect_value(t, orphaned["oldest_age_seconds"].(i64), i64(9000))
	rows := orphaned["processes"].(json.Array)
	if testing.expect_value(t, len(rows), 2) {
		row := rows[0].(json.Object)
		testing.expect_value(t, row["pid"].(i64), i64(102))
		testing.expect_value(t, row["ppid"].(i64), i64(1))
		testing.expect_value(t, row["name"].(string), "python3")
		testing.expect_value(t, row["detail"].(string), "http_server.py")
		testing.expect_value(t, mcp_num(row, "memory_mb"), 300.0)
		testing.expect_value(t, row["start_unix"].(i64), i64(1_700_000_100))
		testing.expect_value(t, row["age_seconds"].(i64), i64(5400))
	}

	// An investigation keeps only the matching orphans and totals those.
	vp, errp := mcp_test_call_tool(t, &ctx, "activity_process", `{"name":"HTTP_server"}`)
	defer json.destroy_value(vp)
	testing.expect(t, !errp, "activity_process should succeed")
	matched := vp.(json.Object)["current"].(json.Object)["orphaned_stopped"].(json.Object)
	testing.expect_value(t, matched["count"].(i64), i64(1))
	testing.expect_value(t, mcp_num(matched, "total_memory_mb"), 300.0)
	testing.expect_value(t, matched["oldest_age_seconds"].(i64), i64(5400))
	testing.expect_value(t, len(matched["processes"].(json.Array)), 1)

	vn, errn := mcp_test_call_tool(t, &ctx, "activity_process", `{"pid":101}`)
	defer json.destroy_value(vn)
	testing.expect(t, !errn, "activity_process by PID should succeed")
	unmatched := vn.(json.Object)["current"].(json.Object)["orphaned_stopped"].(json.Object)
	testing.expect_value(t, unmatched["count"].(i64), i64(0))
	testing.expect_value(t, len(unmatched["processes"].(json.Array)), 0)

	va, erra := mcp_test_call_tool(t, &ctx, "activity_alerts", `{"kind":"orphaned_stopped"}`)
	defer json.destroy_value(va)
	if testing.expect(t, !erra, "the orphaned_stopped kind must be accepted") {
		alerts := va.(json.Object)
		testing.expect_value(t, alerts["total_matching"].(i64), i64(1))
		events := alerts["events"].(json.Array)
		if testing.expect_value(t, len(events), 1) {
			testing.expect_value(t, events[0].(json.Object)["kind"].(string), "orphaned_stopped")
		}
	}
}

@(test)
test_mcp_activity_history_and_buckets :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rollup := mcp_test_rollup()
	ctx := Mcp_Context{mock_rollup = &rollup}

	// Exited only + buckets
	v1, err1 := mcp_test_call_tool(t, &ctx, "activity_history", `{"exited_only":true,"include_buckets":true}`)
	testing.expect(t, !err1, "history exited_only should succeed")
	defer json.destroy_value(v1)
	g1 := v1.(json.Object)["groups"].(json.Array)
	testing.expect_value(t, len(g1), 1)
	row := g1[0].(json.Object)
	testing.expect_value(t, row["name"].(string), "exited_job")
	testing.expect_value(t, row["status"].(string), "exited")
	testing.expect_value(t, len(row["buckets"].(json.Array)), 1)

	// Sort by disk_write
	v2, err2 := mcp_test_call_tool(t, &ctx, "activity_history", `{"sort":"disk_write","limit":1}`)
	testing.expect(t, !err2, "history disk_write sort should succeed")
	defer json.destroy_value(v2)
	g2 := v2.(json.Object)["groups"].(json.Array)
	testing.expect_value(t, len(g2), 1)
	testing.expect_value(t, g2[0].(json.Object)["name"].(string), "exited_job")
}

@(test)
test_mcp_activity_alerts_and_process_and_config :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tmp_log := fmt.tprintf("/tmp/hw_am_mcp_test_%d.jsonl", os.get_pid())
	defer _ = os.remove(tmp_log)
	now_iso := mcp_iso(mcp_now() - 60)
	old_iso := "2020-01-01T00:00:00Z"
	lb := strings.builder_make(context.temp_allocator)
	strings.write_string(&lb, "not-json-line\n")
	strings.write_string(&lb, `{"time":"`)
	strings.write_string(&lb, old_iso)
	strings.write_string(&lb, `","event":"started","pid":100}` + "\n")
	strings.write_string(&lb, `{"time":"`)
	strings.write_string(&lb, old_iso)
	strings.write_string(&lb, `","event":"alert","kind":"cpu","name":"python3","processes":2,"cpu_percent":130.0}` + "\n")
	strings.write_string(&lb, `{"time":"`)
	strings.write_string(&lb, now_iso)
	strings.write_string(&lb, `","event":"alert","kind":"memory","name":"exited_job","processes":1,"memory_bytes":2000000000}` + "\n")
	write_err := os.write_entire_file(tmp_log, transmute([]byte)strings.to_string(lb))
	testing.expect(t, write_err == nil, "temp log write should succeed")

	snap := mcp_test_snapshot()
	rollup := mcp_test_rollup()
	ctx := Mcp_Context{
		log_path_override = tmp_log,
		mock_snapshot     = &snap,
		mock_rollup       = &rollup,
	}

	// Default activity_alerts returns only alerts, newest first
	va, erra := mcp_test_call_tool(t, &ctx, "activity_alerts", `{}`)
	testing.expect(t, !erra, "activity_alerts should succeed")
	defer json.destroy_value(va)
	oa := va.(json.Object)
	testing.expect_value(t, oa["total_matching"].(i64), i64(2))
	events := oa["events"].(json.Array)
	testing.expect_value(t, len(events), 2)
	testing.expect_value(t, events[0].(json.Object)["name"].(string), "exited_job")

	// since_hours filters out 2020 event
	va2, erra2 := mcp_test_call_tool(t, &ctx, "activity_alerts", `{"since_hours":1}`)
	testing.expect(t, !erra2, "since_hours should succeed")
	defer json.destroy_value(va2)
	testing.expect_value(t, va2.(json.Object)["total_matching"].(i64), i64(1))

	// activity_process by detail resolves python3 across current + history + alerts
	vp, errp := mcp_test_call_tool(t, &ctx, "activity_process", `{"name":"train_model"}`)
	testing.expect(t, !errp, "activity_process should succeed")
	defer json.destroy_value(vp)
	op := vp.(json.Object)
	testing.expect_value(t, len(op["current"].(json.Object)["groups"].(json.Array)), 1)
	testing.expect_value(t, len(op["history"].(json.Object)["groups"].(json.Array)), 1)
	testing.expect_value(t, len(op["alerts"].(json.Object)["events"].(json.Array)), 1)

	// activity_process missing name and pid returns tool error
	verr, is_err := mcp_test_call_tool(t, &ctx, "activity_process", `{}`)
	testing.expect(t, is_err, "activity_process without name or pid should error")
	json.destroy_value(verr)

	// activity_config with null arguments succeeds
	vc, errc := mcp_test_call_tool(t, &ctx, "activity_config", `null`)
	testing.expect(t, !errc, "activity_config with null args should succeed")
	defer json.destroy_value(vc)
	oc := vc.(json.Object)
	testing.expect_value(t, oc["daemon"].(json.Object)["ipc_reachable"].(bool), true)
	testing.expect_value(t, oc["files"].(json.Object)["log_exists"].(bool), true)
}

@(test)
test_mcp_frame_read_ndjson_and_content_length :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	input := strings.concatenate({
		`{"jsonrpc":"2.0","id":1,"method":"ping"}` + "\n",
		"Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n",
		"Content-Length: 40\r\n\r\n",
		`{"jsonrpc":"2.0","id":2,"method":"ping"}`,
	}, context.temp_allocator)

	sr: strings.Reader
	stream := strings.to_reader(&sr, input)
	br: bufio.Reader
	bufio.reader_init(&br, stream)
	defer bufio.reader_destroy(&br)

	// Frame 1: NDJSON
	b1, f1, ok1 := mcp_frame_read(&br)
	testing.expect(t, ok1, "NDJSON frame should read")
	testing.expect(t, !f1, "NDJSON should set framed=false")
	testing.expect_value(t, string(b1), `{"jsonrpc":"2.0","id":1,"method":"ping"}`)

	// Frame 2: multi-header Content-Length
	b2, f2, ok2 := mcp_frame_read(&br)
	testing.expect(t, ok2, "Content-Length frame should read")
	testing.expect(t, f2, "Content-Length should set framed=true")
	testing.expect_value(t, string(b2), `{"jsonrpc":"2.0","id":2,"method":"ping"}`)
	delete(b2)

	// EOF
	_, _, ok3 := mcp_frame_read(&br)
	testing.expect(t, !ok3, "EOF should return ok=false")
}

@(test)
test_mcp_frame_read_survives_garbage_and_oversized_lines :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	ping := `{"jsonrpc":"2.0","id":7,"method":"ping"}`
	input := strings.concatenate({
		"garbage\n", ping, "\n",
		strings.repeat("x", MCP_MAX_REQUEST + 1), "\n", ping, "\n",
	})
	sr: strings.Reader
	br: bufio.Reader
	bufio.reader_init(&br, strings.to_reader(&sr, input))
	defer bufio.reader_destroy(&br)

	ctx: Mcp_Context
	expected := [4]string{"-32700", `"id":7`, "-32700", `"id":7`}
	for want in expected {
		request, framed, ok := mcp_frame_read(&br)
		if !testing.expect(t, ok, "the session must continue") {
			return
		}
		testing.expect(t, !framed, "a plain line is not framed")
		reply, send := mcp_handle_request_json(request, &ctx)
		testing.expect(t, send, "every line gets a reply")
		testing.expect(t, strings.contains(reply, want), reply)
	}
	_, _, more := mcp_frame_read(&br)
	testing.expect(t, !more, "the input must be consumed")
}

@(test)
test_mcp_disk_fallback_marks_live_groups_and_keeps_exited_matches :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	pid := i32(os.get_pid())
	self_name := ""
	for group in mcp_live_groups() {
		if slice.contains(group.pids[:], pid) {
			self_name = group.name
		}
	}
	if !testing.expect(t, self_name != "", "the scan must find this process") {
		return
	}

	base := fmt.tprintf("/tmp/hw_am_mcp_disk_%d", pid)
	rollup_file := fmt.tprintf("%s.bin", base)
	defer _ = os.remove(rollup_file)
	log_file := fmt.tprintf("%s.jsonl", base)
	defer _ = os.remove(log_file)
	r: Rollup
	defer rollup_destroy(&r)
	rollup_append(&r, []Group_Sample{
		{name = self_name, cpu_percent = 50},
		{name = "python3", cpu_percent = 40},
		{name = "python3.11", cpu_percent = 30},
		{name = "hw_am_gone", cpu_percent = 20},
	}, mcp_now(), 10)
	testing.expect(t, rollup_save(&r, rollup_file), "the rollup must save")
	alert := strings.concatenate({
		`{"time":"`, mcp_iso(mcp_now()), `","event":"alert","kind":"cpu","name":"python3.11"}`, "\n",
	}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(log_file, transmute([]byte)alert) == nil, "the log must save")

	ctx := Mcp_Context{
		config_path_override = fmt.tprintf("%s.missing.json", base),
		log_path_override    = log_file,
		rollup_path_override = rollup_file,
		socket_path_override = fmt.tprintf("%s.missing.sock", base),
	}
	vh, errh := mcp_test_call_tool(t, &ctx, "activity_history", `{"active_only":true}`)
	defer json.destroy_value(vh)
	testing.expect(t, !errh, "offline history should succeed")
	history := vh.(json.Object)
	testing.expect_value(t, history["source"].(string), "disk_rollup")
	found := false
	for row in history["groups"].(json.Array) {
		name := row.(json.Object)["name"].(string)
		found |= name == self_name
		testing.expect(t, name != "hw_am_gone", "an exited group is not active")
	}
	testing.expect(t, found, "this process must be active offline")

	// A live python3 must not hide the exited python3.11.
	snap := mcp_test_snapshot()
	ctx.mock_snapshot = &snap
	vp, errp := mcp_test_call_tool(t, &ctx, "activity_process", `{"name":"python"}`)
	defer json.destroy_value(vp)
	testing.expect(t, !errp, "activity_process should succeed")
	process := vp.(json.Object)
	rows := process["history"].(json.Object)["groups"].(json.Array)
	live_seen, exited_seen := false, false
	for value in rows {
		row := value.(json.Object)
		switch row["name"].(string) {
		case "python3":
			live_seen = true
			testing.expect(t, row["active"].(bool), "python3 is live")
			testing.expect_value(t, row["active_count"].(i64), i64(2))
		case "python3.11":
			exited_seen = true
			testing.expect(t, !row["active"].(bool), "python3.11 has exited")
		}
	}
	testing.expect(t, live_seen && exited_seen, "both live and exited matches are returned")
	testing.expect_value(t, len(process["alerts"].(json.Object)["events"].(json.Array)), 1)

	// An unknown PID resolves to nothing and queries nothing.
	vu, erru := mcp_test_call_tool(t, &ctx, "activity_process", `{"pid":999999}`)
	defer json.destroy_value(vu)
	testing.expect(t, !erru, "an unknown PID is not an error")
	unknown := vu.(json.Object)
	testing.expect_value(t, unknown["history"].(json.Object)["source"].(string), "not_queried")
	testing.expect_value(t, len(unknown["history"].(json.Object)["groups"].(json.Array)), 0)
	testing.expect_value(t, len(unknown["alerts"].(json.Object)["events"].(json.Array)), 0)
}

@(test)
test_mcp_alerts_stop_after_stale_events :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	log_file := fmt.tprintf("/tmp/hw_am_mcp_stale_%d.jsonl", os.get_pid())
	defer _ = os.remove(log_file)
	recent := mcp_iso(mcp_now() - 60)
	times := [6]string{recent, "2020-01-01T00:00:00Z", "2020-01-01T00:00:01Z", "2020-01-01T00:00:02Z", recent, recent}
	b := strings.builder_make(context.temp_allocator)
	for moment in times {
		strings.write_string(&b, `{"time":"`)
		strings.write_string(&b, moment)
		strings.write_string(&b, `","event":"alert","kind":"cpu","name":"job"}`)
		strings.write_string(&b, "\n")
	}
	testing.expect(t, os.write_entire_file(log_file, transmute([]byte)strings.to_string(b)) == nil, "the log must save")

	// The out-of-order first line is only reachable by scanning past the stop.
	ctx := Mcp_Context{log_path_override = log_file}
	v, is_err := mcp_test_call_tool(t, &ctx, "activity_alerts", `{"since_hours":1}`)
	defer json.destroy_value(v)
	testing.expect(t, !is_err, "activity_alerts should succeed")
	testing.expect_value(t, v.(json.Object)["total_matching"].(i64), i64(2))
}

@(test)
test_mcp_read_log_tail_is_bounded_and_line_aligned :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	log_file := fmt.tprintf("/tmp/hw_am_mcp_tail_%d.jsonl", os.get_pid())
	defer _ = os.remove(log_file)
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< 30000 {
		strings.write_string(&b, "{\"time\":\"2020-01-01T00:00:00Z\",\"event\":\"alert\",\"kind\":\"cpu\",\"name\":\"filler\"}\n")
	}
	strings.write_string(&b, "{\"time\":\"2020-01-01T00:00:00Z\",\"event\":\"alert\",\"kind\":\"cpu\",\"name\":\"tail_marker\"}\n")
	if !testing.expect(t, os.write_entire_file(log_file, transmute([]byte)strings.to_string(b)) == nil, "the tail log must save") {
		return
	}
	tail, ok := mcp_read_log_tail(log_file, context.temp_allocator)
	if !testing.expect(t, ok, "the tail read must succeed") || !testing.expect(t, len(tail) > 0, "the tail must not be empty") {
		return
	}
	testing.expect(t, len(tail) <= MCP_ALERT_TAIL_BYTES, "the tail read must be bounded")
	testing.expect_value(t, tail[0], u8('{'))
	testing.expect(t, strings.contains(string(tail), "tail_marker"), "the newest line must survive the tail read")

	ctx := Mcp_Context{log_path_override = log_file}
	v, is_err := mcp_test_call_tool(t, &ctx, "activity_alerts", `{}`)
	defer json.destroy_value(v)
	testing.expect(t, !is_err, "bounded activity_alerts should succeed")
	alerts := v.(json.Object)
	testing.expect(t, alerts["total_matching"].(i64) < i64(30001), "alerts must scan only the bounded tail")
	events := alerts["events"].(json.Array)
	if testing.expect_value(t, len(events), 50) {
		testing.expect_value(t, events[0].(json.Object)["name"].(string), "tail_marker")
	}
}

@(test)
test_mcp_activity_history_name_query_caps_buckets_at_twenty :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	groups := make([]Ipc_Rollup_Group, 25, context.temp_allocator)
	for i in 0 ..< 25 {
		buckets := make([]Ipc_Rollup_Bucket, 1, context.temp_allocator)
		buckets[0] = {minute = 1_700_000_040, samples = 12, cpu_avg = 50, cpu_peak = 60}
		groups[i] = {
			rank       = i + 1,
			name       = fmt.tprintf("grp%d", i),
			buckets    = buckets,
			urgency    = f64(25 - i),
			cpu_seconds = f64(25 - i),
		}
	}
	rollup := Ipc_Rollup_Data{now_unix = mcp_now(), window_hours = 8, total_groups = 25, active_groups = 25, groups = groups}
	ctx := Mcp_Context{mock_rollup = &rollup}
	v, is_err := mcp_test_call_tool(t, &ctx, "activity_history", `{"name":"grp","include_buckets":true,"limit":200}`)
	defer json.destroy_value(v)
	if !testing.expect(t, !is_err, "named history with buckets should succeed") {
		return
	}
	rows := v.(json.Object)["groups"].(json.Array)
	testing.expect_value(t, len(rows), 25)
	with_buckets := 0
	for row in rows {
		if _, has := row.(json.Object)["buckets"]; has do with_buckets += 1
	}
	testing.expect_value(t, with_buckets, 20)
}
