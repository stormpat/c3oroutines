# c3oroutines

> [!WARNING]
> Not for production use.
>
> This is a research project on how far you can drive CSP without compiler support and a GC.

Go-style concurrency for [C3](https://c3-lang.org): tasks, channels, select, non-blocking I/O, timers and
deadlines on a work-stealing scheduler. Also a thread pool for blocking calls, signal handling, and a
task-aware `Lock` and `WaitGroup`.

```c3
import std::io, coro, coro::chan;

fn void square(int n, Chan{int}* results)
{
    coro::sleep_ms(10); // parks this task, not the thread
    results.send(n * n);
}

fn void main()
{
    Chan{int} results;
    results.init(10)!!;
    defer results.free();
    for (int n = 1; n <= 10; n++) coro::spawn(&square, n, &results)!!; // like Go's `go square(n, results)`
    coro::run()!!; // one worker per CPU, returns when every task is done
    int sum;
    for (int i = 0; i < 10; i++) sum += results.recv()!!; // all 10 wait in the buffer
    io::printfn("sum %d", sum); // 385
}
```

## Requirements

- c3c 0.8.7
- macOS (arm64, x86_64) or Linux (x86_64, arm64). c3c ships no Linux arm64 release, so build it from
  source there (`Dockerfile.arm64` shows how).

## Using it

The library is the `coro.c3l` directory. Point c3c at the directory that holds it:

```sh
c3c compile-run --libdir path/to/c3oroutines --lib coro main.c3
```

or copy `coro.c3l` into your project's `lib/` and add `"coro"` to `dependencies` in `project.json`.

## How it works

- `spawn()` queues a task: a function and its arguments, on its own 64 KB stack. `run()` starts one
  worker thread per CPU (the calling thread is one of them) and returns once every task is done.
  There is no main task: code after `run()` runs when all tasks have finished.
- A task runs until it yields, parks (channel, lock, sleep, fd wait) or finishes. One that has run
  for about 20 ms is asked to yield at its next check point: a channel, lock, `WaitGroup` or I/O call
  that didn't park, or `coro::check()`. Nothing forces it, so a loop without one holds its worker.
- Each worker has its own run queue; idle workers steal half of a busy one's. A task may continue on a
  different worker after any park or yield.
- An idle worker becomes the poller: it waits in kqueue (macOS) or epoll (Linux) for the nearest timer
  or a ready fd.
- When every remaining task is parked and nothing can wake them, `run()` returns `coro::DEADLOCK` and
  prints what they wait in, like Go's "all goroutines are asleep".

## API

[DOCS.md](DOCS.md) documents every call: what it does, an example, and its caveats, plus which errors
are faults and which abort. In short: `spawn`, `spawn_ptr`, `run`, `yield`, `check`, `sleep_ms` and `blocking`
for tasks; `Chan{T}` and `select` for channels; `Lock` and `WaitGroup`; `nonblock`, `read`, `write`,
`close` and deadlines for fds; `listen`, `accept` and `connect` for TCP; `wait_signal`; and `Coro`, a
raw coroutine without the scheduler.

## Examples

`examples/` has one small program per feature. `make examples` builds and runs all but the two
servers, which run until stopped.

| File | Shows |
|---|---|
| `generator.c3` | A raw `Coro` as a generator |
| `custom_stack.c3` | A raw `Coro` on your own buffer, with its stack high-water mark |
| `tasks.c3` | `spawn`, `spawn_ptr` with a bigger stack, `run`, `yield` |
| `pipeline.c3` | Channels, buffered and unbuffered, `close` |
| `timeout.c3` | `recv_timeout` on a channel that goes quiet |
| `query_timeout.c3` | A timeout on a blocking call, like a slow SQL query |
| `select.c3` | `select_timeout` over two channels |
| `fanin.c3` | Go's fan-in: functions that take and return channels |
| `sleepers.c3` | 10,000 sleeping tasks on 2 workers |
| `bank.c3` | `Lock` held across a sleep, `WaitGroup` |
| `pipe.c3` | fd I/O on a pipe |
| `files.c3` | `blocking()` file I/O |
| `chat.c3` | TCP server and clients in one program |
| `deadlock.c3` | `DEADLOCK` and recovering from it |
| `echo.c3` | TCP echo server (`make echo`, then `nc localhost 8080`) |
| `graceful.c3` | Echo server that stops on Ctrl-C, giving connections 5 s to finish |

## Rules to know

Read [RULES.md](RULES.md) before writing tasks: stack size, memory, thread-locals, locks, blocking calls,
many tasks on Linux, and what goes wrong when they are broken.

## Performance

Against Go on macOS and Linux, measured with `make bench` and `make bench-http-linux`:
[bench/RESULTS.md](bench/RESULTS.md) and [bench/RESULTS-linux.md](bench/RESULTS-linux.md).

## Not done yet

- No forced preemption, unlike Go: a task yields only at `coro::check()` or a library call, so a loop
  without one holds its worker.
- Stacks don't grow; give `spawn_ptr()` a bigger `stack_size` for deep recursion or big locals.
- Freed stacks go back to the OS only when `run()` returns, so the mapping count stays at its peak.

## Development

```sh
make test              # tests at O0 and O2
make test-linux        # tests on Linux x86_64 in Docker
make test-linux-arm64  # tests on Linux arm64 in Docker
make test-tsan         # tests under ThreadSanitizer
make test-asan         # tests under AddressSanitizer
make stress            # run the tests 100 times
make examples          # build and run every example
make bench             # benchmarks against Go
make bench-http        # only the HTTP rows, printed
make bench-http-linux  # the HTTP rows on Linux arm64 in Docker
make fmt               # format with c3fmt
```

On Apple Silicon, `test-linux` is emulated and `test-linux-arm64` runs native. Run `test-tsan` after
changing the scheduler or a lock. `stress` takes `RUNS=`, `OPT=-O2` and `LOAD=load`, and has Linux
variants: `stress-linux` and `stress-linux-arm64`. `bench` writes bench/RESULTS.md and needs wrk for
its HTTP rows; `bench-http-linux` writes bench/RESULTS-linux.md.

A run that fails or hangs during `make stress` leaves its full log in `out/stress/<time>/run-N.txt`:
the test output, commit, machine load and, for a hang, every thread's stack and the scheduler's
counters. Debug from the log, not by waiting for it to happen again.
