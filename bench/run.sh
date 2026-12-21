#!/bin/sh
# Builds the c3oroutines and Go benchmarks, runs each RUNS times (default 3), keeps the best value
# per benchmark and writes the table to bench/RESULTS.md.
set -e
cd "$(dirname "$0")/.."
RUNS=${RUNS:-3}
mkdir -p out
c3c compile -O2 --libdir . --lib coro bench/c3/bench.c3 -o out/bench_c3 > out/bench_build.log 2>&1 ||
	{ cat out/bench_build.log; exit 1; }
(cd bench/go && go build -o ../../out/bench_go .)

for lang in c3 go; do
	for i in $(seq "$RUNS"); do ./out/bench_$lang; done > out/bench_$lang.txt
done

# Each line is `key value min|max`; keep the best per key, then print one table row.
row() {
	awk -v name="$2" '
		{ if (!($1 in best) || ($3 == "min" ? $2 < best[$1] : $2 > best[$1])) best[$1] = $2 }
		END {
			printf "| %s | %.2f µs | %d ns | %.1f KB | %d ms | %.1fx | %dk/s |\n", name,
				best["spawn_ns"] / 1000, best["ping_ns"], best["mem_kb"], best["sleep_ms"],
				best["fib_x"], best["echo_krps"]
		}' "$1"
}

{
	echo "# Benchmarks"
	echo
	echo "$(sysctl -n machdep.cpu.brand_string 2>/dev/null || uname -m), $(uname -s), best of $RUNS runs, $(date +%Y-%m-%d)."
	echo
	echo "| Language | Spawn | Ping-pong | Mem/task | 100k sleeps | CPU scale | TCP echo |"
	echo "|----------|-------|-----------|----------|-------------|-----------|----------|"
	row out/bench_c3.txt "C3 $(c3c --version | awk '/C3 Compiler Version/ {print $NF}') (c3oroutines)"
	row out/bench_go.txt "$(go version | awk '{print $3}' | sed 's/go/Go /')"
	echo
	echo "- **Spawn**: start and finish one task, 200k tasks spawned by a task that yields every 100. Lower is better."
	echo "- **Ping-pong**: one round trip between two tasks over unbuffered channels, 500k rounds. Lower is better."
	echo "- **Mem/task**: peak RSS growth per task, with 100k tasks parked on a channel. Lower is better. A fresh task's stack touches one 16 KB page on macOS; the number varies from run to run."
	echo "- **100k sleeps**: wall time for 100k tasks that each sleep 10 ms. Lower is better; 10 ms is the floor. Mostly fresh stack memory: one page fault and one guard mprotect per task; with stacks reused from an earlier run, c3oroutines takes ~55 ms."
	echo "- **CPU scale**: 32 x fib(30) on one worker divided by the same on all cores. Higher is better."
	echo "- **TCP echo**: 32-byte round trips per second, 50 clients x 2000 over localhost. Higher is better. The clients are tasks too, so every round trip crosses the runtime twice."
	echo
	echo "All tasks run on every core (c3oroutines: one worker per CPU; Go: default GOMAXPROCS)."
	if command -v wrk > /dev/null; then
		echo
		echo "## HTTP"
		echo
		bench/http.sh
		echo
		echo "wrk, 4 threads and 100 keep-alive connections for 10 s per row, on the same machine as the server,"
		echo "so the servers likely run at wrk's limit: CPU/req, the server's CPU time per request, shows the cost."
		echo "\`GET /\` answers a fixed text; \`POST /json\` parses bench/order.json into a struct and answers a JSON"
		echo "summary. Both servers parse HTTP the same minimal way (bench/c3/httpd.c3, bench/go/http)."
		echo
		echo "On Linux both servers are faster and wrk no longer caps them: see bench/RESULTS-linux.md."
	fi
} > bench/RESULTS.md
cat bench/RESULTS.md
