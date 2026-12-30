package activity_monitor

import "core:testing"

@(private="file")
expect_detail :: proc(t: ^testing.T, name: string, args: []string, label: string, needs_cwd: bool, loc := #caller_location) {
	got, got_cwd := process_detail_label(name, args, context.temp_allocator)
	testing.expect_value(t, got, label, loc = loc)
	testing.expect_value(t, got_cwd, needs_cwd, loc = loc)
}

@(test)
test_interpreter_options :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	expect_detail(t, "node", {"node", "-r", "dotenv/config", "server.js"}, "server.js", true)
	expect_detail(t, "bun", {"bun", "--import", "setup", "-C", "dev", "main.ts"}, "main.ts", true)
	expect_detail(t, "deno", {"deno", "--eval", "secret", "arg"}, "--eval", true)
	expect_detail(t, "python3", {"python3", "-W", "ignore", "-X", "dev", "-m", "worker"}, "-m worker", true)
	expect_detail(t, "ruby", {"ruby", "-I", "lib", "-r", "json", "main.rb"}, "main.rb", true)
	expect_detail(t, "ruby", {"ruby", "-e", "secret"}, "-e", true)
	expect_detail(t, "node", nil, "", false)
}

@(test)
test_process_detail_label :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	expect_detail(t, "python3.12", {"python3.12", "/srv/app/worker.py", "--fast"}, "app/worker.py", true)
	expect_detail(t, "python3.12", {"python3.12", "-m", "http.server"}, "-m http.server", true)
	expect_detail(t, "node", {"node", "--inspect", "/p/web/server.js"}, "web/server.js", true)
	expect_detail(t, "2.1.289", {"claude"}, "claude", true)
	expect_detail(t, "Helper", {"Helper", "--type=gpu-process"}, "gpu", false)
	expect_detail(t, "Brave Browser Helper", {"/A/Brave Browser Helper", "--type=utility", "--utility-sub-type=network.mojom.NetworkService"}, "NetworkService", false)
	expect_detail(t, "Brave Browser Helper (Renderer)", {"/A/Brave Browser Helper (Renderer)", "--type=renderer"}, "", false)
	expect_detail(t, "ghostty", {"/Applications/Ghostty.app/Contents/MacOS/ghostty"}, "", false)
	testing.expect_value(t, with_cwd("claude", "proj", context.temp_allocator), "claude (proj)")
	testing.expect_value(t, with_cwd("claude", "", context.temp_allocator), "claude")
}
