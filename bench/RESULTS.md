# Benchmarks

Apple M1 Pro, Darwin, best of 3 runs, 2026-12-20.

| Language | Spawn | Ping-pong | Mem/task | 100k sleeps | CPU scale | TCP echo |
|----------|-------|-----------|----------|-------------|-----------|----------|
| C3 0.8.7 (c3oroutines) | 0.31 µs | 244 ns | 10.4 KB | 372 ms | 5.9x | 116k/s |
| Go 1.27.3 | 0.27 µs | 251 ns | 2.7 KB | 40 ms | 6.1x | 135k/s |

- **Spawn**: start and finish one task, 200k tasks spawned by a task that yields every 100. Lower is better.
- **Ping-pong**: one round trip between two tasks over unbuffered channels, 500k rounds. Lower is better.
- **Mem/task**: peak RSS growth per task, with 100k tasks parked on a channel. Lower is better.
- **100k sleeps**: wall time for 100k tasks that each sleep 10 ms. Lower is better; 10 ms is the floor. Mostly fresh stack memory: one page fault and one guard mprotect per task; with stacks reused from an earlier run, c3oroutines takes ~55 ms.
- **CPU scale**: 32 x fib(30) on one worker divided by the same on all cores. Higher is better.
- **TCP echo**: 32-byte round trips per second, 50 clients x 2000 over localhost. Higher is better.

All tasks run on every core (c3oroutines: one worker per CPU; Go: default GOMAXPROCS).

## HTTP

| Server | Endpoint | Req/s | p99 | CPU/req |
|---|---|---|---|---|
| c3oroutines | GET / | 141k | 1.64ms | 26.1 µs |
| c3oroutines | POST /json | 141k | 1.71ms | 25.2 µs |
| Go | GET / | 151k | 1.55ms | 20.8 µs |
| Go | POST /json | 147k | 2.18ms | 21.8 µs |

wrk, 4 threads and 100 keep-alive connections for 10 s per row, on the same machine as the server,
so the servers likely run at wrk's limit: CPU/req, the server's CPU time per request, shows the cost.
`GET /` answers a fixed text; `POST /json` parses bench/order.json into a struct and answers a JSON
summary. Both servers parse HTTP the same minimal way (bench/c3/httpd.c3, bench/go/http).
