# Idea: server and runtime health on the console

Status: idea, not planned. Nobody needs it yet. Noted 2026-12-26.

## What a site reports today

Core's built-in items (`PhoenixKit.ConsoleAgent.CoreItems`) cover site info, versions,
migration state, failed jobs, job queues and user counts. Nothing describes the health of
the server the site runs on: no memory or CPU figures, and no out-of-memory kills.

## Two levels

### 1. The app's own runtime (small)

Add one core item, for example `core.runtime`, built from numbers the BEAM reports for
free:

- `:erlang.memory/0`: total, processes, binaries, ets
- `:erlang.system_info(:process_count)` against `:process_limit`
- uptime
- run queue length and scheduler utilisation

Its numbers would be charted through the console's existing history. It shows the app
growing or leaking memory, but not what else is using the machine. It needs no console
change beyond what `stat` and `key_values` cards already render.

### 2. The machine (a bigger feature)

Memory limits and OOM kills are read differently on every setup:

- cgroup v2 `memory.current`, `memory.max` and `memory.events` (`oom_kill`) in Docker
  and LXC
- `/proc/meminfo` on plain Linux
- other sources on macOS
- often nothing at all on hosted platforms

That means a reader per source, with fallbacks, and the item has to say which source it
used. Alerting on it needs thresholds (memory over N %, the OOM count rising) and a
rule for how they relate to "stopped checking in".

## Until then

Site-sent notices (`PhoenixKit.ConsoleAgent.notify/2`) already cover the urgent case.
A host that watches its own memory can send "memory at 95 %" or "restarted after an
out-of-memory kill" with one call.

## When to pick it up

- Level 1: when someone asks to see app memory or process growth on the console.
- Level 2: if a hosted console becomes a paid service, where server health is part of
  what is offered.
