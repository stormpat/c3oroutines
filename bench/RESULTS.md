# Benchmarks

Apple M1 Pro, Darwin, best of 3 runs, 2026-12-19.

| Language | Spawn | Ping-pong | Mem/task | 100k sleeps | CPU scale | TCP echo |
|----------|-------|-----------|----------|-------------|-----------|----------|
| C3 0.8.7 (c3oroutines) | 0.28 µs | 192 ns | 12.3 KB | 412 ms | 6.0x | 118k/s |
| Go 1.27.3 | 0.26 µs | 248 ns | 2.7 KB | 40 ms | 6.0x | 136k/s |

- **Spawn**: start and finish one task, 200k tasks spawned by a task that yields every 100. Lower is better.
- **Ping-pong**: one round trip between two tasks over unbuffered channels, 500k rounds. Lower is better.
- **Mem/task**: peak RSS growth per task, with 100k tasks parked on a channel. Lower is better.
- **100k sleeps**: wall time for 100k tasks that each sleep 10 ms. Lower is better; 10 ms is the floor. Mostly fresh stack memory: one page fault and one guard mprotect per task; with stacks reused from an earlier run, c3oroutines takes ~55 ms.
- **CPU scale**: 32 x fib(30) on one worker divided by the same on all cores. Higher is better.
- **TCP echo**: 32-byte round trips per second, 50 clients x 2000 over localhost. Higher is better.

All tasks run on every core (c3oroutines: one worker per CPU; Go: default GOMAXPROCS).
