#!/bin/sh
# Runs the tests many times and keeps everything about each run that fails or hangs, so a rare failure
# can be debugged from its log instead of waiting for it to happen again.
# Usage: test/stress.sh [runs] [opt] [load]   e.g. test/stress.sh 100 -O2 load
#   load: keeps every CPU busy meanwhile, which shifts timings and finds races a quiet machine hides.
#   HANG=60: seconds before a run counts as hung. A hung run gets all thread stacks and the scheduler
#   counters (lldb on macOS, gdb if installed on Linux) before it is killed.
# Logs: out/stress/<time>/run-N.txt, one per bad run.
set -u
runs=${1:-100}
opt=${2:--O0}
load=${3:-}
hang=${HANG:-60}
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d /tmp/stress.XXXXXX) # tests write out/*.bin: an own dir lets stress runs go in parallel
logs=$root/out/stress/$(date +%Y%m%d-%H%M%S)
mkdir -p "$work/out" "$logs"
cd "$work" || exit 1

burners=""
cleanup() {
	[ -n "$burners" ] && kill $burners 2>/dev/null
	rm -rf "$work"
}
trap cleanup EXIT INT TERM

echo "building $opt in $work"
if ! c3c compile-test "$opt" --libdir "$root" --lib coro --build-dir "$work/build" -o "$work/testrun" \
	"$root"/test/*.c3 "$root"/bench/c3/httpd.c3 >build.txt 2>&1; then
	cp build.txt "$logs/build.txt"
	echo "build or first run failed: $logs/build.txt"
	exit 1
fi

if [ "$load" = load ]; then
	for _ in $(seq 1 "$(getconf _NPROCESSORS_ONLN)"); do
		yes >/dev/null &
		burners="$burners $!"
	done
fi

dump() {
	echo
	echo "=== hung after ${hang}s: stacks and counters ==="
	if command -v lldb >/dev/null && [ "$(uname)" = Darwin ]; then
		lldb -p "$1" --batch -o "command script import $root/test/lldb_vars.py" -o coro_vars \
			-o "thread backtrace all" 2>&1
	elif command -v gdb >/dev/null; then
		gdb -p "$1" -batch -ex "thread apply all bt" 2>&1
	else
		echo "no debugger: only the output above"
	fi
}

# Docker has no git: make stress-linux passes COMMIT in.
commit=${COMMIT:-$(git -C "$root" describe --always --dirty 2>/dev/null || echo unknown)}
bad=0
for i in $(seq 1 "$runs"); do
	./testrun >run.txt 2>&1 &
	pid=$!
	ticks=0
	while kill -0 "$pid" 2>/dev/null && [ "$ticks" -lt $((hang * 10)) ]; do
		sleep 0.1
		ticks=$((ticks + 1))
	done
	what=failed
	: >dump.txt
	if kill -0 "$pid" 2>/dev/null; then
		what=hung
		dump "$pid" >dump.txt # not into run.txt: the process writes on there after the debugger lets go
		kill -9 "$pid"
	fi
	wait "$pid" 2>/dev/null
	rc=$?
	cat dump.txt >>run.txt
	grep -q "Test Result: PASSED" run.txt && continue
	[ "$what" = failed ] && [ "$rc" -gt 128 ] && what="crashed (signal $((rc - 128)))"
	bad=$((bad + 1))
	log=$logs/run-$i.txt
	{
		echo "run $i of $runs: $what, exit $rc"
		echo "commit $commit, $opt, load: ${load:-none}, $(uname -sm), $(date)"
		echo "machine load: $(uptime 2>/dev/null || cat /proc/loadavg)"
		echo
		cat run.txt
	} >"$log"
	# The failing test, or the one that was running when it hung or crashed.
	test=$(grep -E "\[FAIL\]" run.txt | head -1)
	[ -z "$test" ] && test=$(grep "^Testing" run.txt | tail -1)
	test=$(echo "$test" | sed 's/^Testing \([^ ]*\).*/\1/')
	echo "run $i $what: $test -> $log"
done
echo "$bad of $runs runs bad ($opt${load:+, load})"
[ "$bad" -eq 0 ] && rmdir "$logs" 2>/dev/null
[ "$bad" -eq 0 ]
