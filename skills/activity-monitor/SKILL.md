---
name: activity-monitor
description: >-
  Read live macOS process activity, CPU/GPU/memory/disk-write load, 10-minute trends,
  8-hour process history, runaway-process alerts, and watchdog budgets through the
  hw-activity-monitor MCP server. Use whenever asked about current process activity,
  what is using CPU/RAM/GPU/disk right now, a specific process or PID, recent spikes
  or leaks, or hw_activity_monitor alerts and configuration.
---

# Activity Monitor (`hw-activity-monitor` MCP)

Query live and historical macOS process metrics directly through the `hw-activity-monitor` MCP server instead of running ad-hoc `ps`/`top` shell commands.

## Tool selection

- **`activity_current`**: Live snapshot — total CPU %, groups ranked by urgency/CPU/memory/GPU/disk-write, 10-minute rolling trends (avg/peak CPU, memory growth/peak, disk write avg/peak), per-process rows with `pid`, `ppid`, `state`, script/cwd/role `detail`, active above-budget alert episodes, and `orphaned_stopped` summary (count, oldest age, pinned physical footprint, and PIDs of orphaned `T`-state processes). Filter with `name`, `pid`, `sort`, `limit`, `include_safelisted`, `min_cpu_percent`, or `min_memory_mb`.
- **`activity_history`**: 8-hour one-minute-bucketed rollup covering active and recently exited process groups (CPU core-seconds, avg/peak CPU, avg/peak memory, total/peak disk writes, active minutes, optional per-minute `buckets`). Narrow lookback with `hours` (`0.05`–`8`), `name`, `active_only`, or `exited_only`.
- **`activity_process`**: Single-call deep dive for one `name` substring or `pid` — combines live processes, 10-minute trend, active episodes, 8-hour per-minute timeline, and recent alerts.
- **`activity_alerts`**: Recent runaway-process alerts (`cpu`, `memory`, `disk_write`, `orphaned_stopped`) and daemon lifecycle events from the JSONL event log.
- **`activity_config`**: Active alert budgets, sustained/cooldown durations, sampling interval, safelist, and daemon IPC reachability.

## Reading the output

- Check `source` (`live_daemon` vs `on_demand_scan` or `disk_rollup`): `live_daemon` reflects the running daemon's in-memory state with full rolling trends and active episodes; `on_demand_scan` is a fresh 1-second libproc/GPU sample taken when the daemon IPC socket is unavailable.
- Group `cpu_percent` is summed across all processes sharing an executable name as a percentage of one core (e.g. `240%` = 2.4 cores); `summary.total_cpu_percent` is the share of all cores (0–100%, matching the menu bar).
- `hw_activity_monitor` is notify-only and read-only: report exact measured numbers and PIDs from the tool output.
