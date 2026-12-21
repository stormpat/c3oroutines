# Benchmarks

Apple M1 Pro, Darwin, best of 3 runs, 2026-12-21.

| Language | Spawn | Ping-pong | Mem/task | 100k sleeps | CPU scale | TCP echo |
|----------|-------|-----------|----------|-------------|-----------|----------|
| C3 0.8.7 (c3oroutines) | 0.21 µs | 250 ns | 15.0 KB | 400 ms | 5.9x | 118k/s |
| Go 1.27.3 | 0.28 µs | 242 ns | 2.7 KB | 40 ms | 6.0x | 138k/s |

- **Spawn**: start and finish one task, 200k tasks spawned by a task that yields every 100. Lower is better.
- **Ping-pong**: one round trip between two tasks over unbuffered channels, 500k rounds. Lower is better.
- **Mem/task**: peak RSS growth per task, with 100k tasks parked on a channel. Lower is better. A fresh task's stack touches one 16 KB page on macOS; the number varies from run to run.
- **100k sleeps**: wall time for 100k tasks that each sleep 10 ms. Lower is better; 10 ms is the floor. Mostly fresh stack memory: one page fault and one guard mprotect per task; with stacks reused from an earlier run, c3oroutines takes ~55 ms.
- **CPU scale**: 32 x fib(30) on one worker divided by the same on all cores. Higher is better.
- **TCP echo**: 32-byte round trips per second, 50 clients x 2000 over localhost. Higher is better. The clients are tasks too, so every round trip crosses the runtime twice.

All tasks run on every core (c3oroutines: one worker per CPU; Go: default GOMAXPROCS).

## HTTP

| Server | Endpoint | Req/s | p99 | CPU/req |
|---|---|---|---|---|
| c3oroutines | GET / | 143k | 1.72ms | 24.8 µs |
| c3oroutines | POST /json | 141k | 2.69ms | 25.9 µs |
| Go | GET / | 146k | 1.78ms | 23.6 µs |
| Go | POST /json | 143k | 2.10ms | 26.9 µs |

wrk, 4 threads and 100 keep-alive connections for 10 s per row, on the same machine as the server,
so the servers likely run at wrk's limit: CPU/req, the server's CPU time per request, shows the cost.
`GET /` answers a fixed text; `POST /json` parses bench/order.json into a struct and answers a JSON
summary. Both servers parse HTTP the same minimal way (bench/c3/httpd.c3, bench/go/http).

On Linux both servers are faster and wrk no longer caps them: see bench/RESULTS-linux.md.
