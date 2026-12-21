# HTTP on Linux

Linux arm64 in Docker on an Apple M1 Pro, 8 CPUs, 2026-12-21 (make bench-http-linux).

| Server | Endpoint | Req/s | p99 | CPU/req |
|---|---|---|---|---|
| c3oroutines | GET / | 309k | 6.99ms | 12.9 µs |
| c3oroutines | POST /json | 288k | 3.89ms | 14.7 µs |
| Go | GET / | 513k | 2.10ms | 7.1 µs |
| Go | POST /json | 344k | 3.76ms | 11.9 µs |

Same servers and wrk settings as bench/RESULTS.md. Linux is faster for both servers than macOS, and
wrk no longer caps them, so the gap between the two shows.
