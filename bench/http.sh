#!/bin/sh
# Runs wrk against the c3oroutines and Go HTTP servers (bench/c3/http.c3, bench/go/http) and prints a
# Markdown table. DUR (default 10s) per endpoint, CONNS (default 100) keep-alive connections.
set -e
cd "$(dirname "$0")/.."
DUR=${DUR:-10s}
CONNS=${CONNS:-100}
command -v wrk > /dev/null || { echo "wrk not found: brew install wrk" >&2; exit 1; }
mkdir -p out
c3c compile -O2 --libdir . --lib coro bench/c3/http.c3 bench/c3/httpd.c3 -o out/http_c3 > out/http_build.log 2>&1 ||
	{ cat out/http_build.log >&2; exit 1; }
(cd bench/go && go build -o ../../out/http_go ./http)

# The server's CPU time so far in seconds, from ps's [[hh:]mm:]ss.
cpu() { ps -o time= -p "$pid" | awk -F: '{ s = 0; for (i = 1; i <= NF; i++) s = s * 60 + $i; print s }'; }

# Runs wrk on $pid's server with the arguments after the endpoint name and prints
# `| name | endpoint | req/s | p99 | CPU/req |`; fails on errors or non-2xx answers.
row() {
	name=$1 ep=$2
	shift 2
	before=$(cpu)
	wrk -t4 -c"$CONNS" -d"$DUR" --latency "$@" > out/wrk.txt
	awk -v name="$name" -v ep="$ep" -v before="$before" -v after="$(cpu)" '
		/requests in/ { reqs = $1 }
		/Requests\/sec/ { rps = $2 }
		/^ +99%/ { p99 = $2 }
		/Non-2xx|Socket errors/ { bad = $0 }
		END {
			if (bad) { print "wrk: " bad > "/dev/stderr"; exit 1 }
			printf "| %s | %s | %dk | %s | %.1f µs |\n", name, ep, rps / 1000, p99, (after - before) * 1e6 / reqs
		}' out/wrk.txt
}

echo "| Server | Endpoint | Req/s | p99 | CPU/req |"
echo "|---|---|---|---|---|"
for lang in c3 go; do
	./out/http_$lang & pid=$!
	until curl -s localhost:8080/ > /dev/null; do sleep 0.1; done
	name=$([ $lang = c3 ] && echo c3oroutines || echo Go)
	row "$name" "GET /" http://localhost:8080/
	row "$name" "POST /json" -s bench/post.lua http://localhost:8080/json
	kill -TERM $pid
	wait $pid
done
