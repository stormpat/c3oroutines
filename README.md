# c3oroutines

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
- A task runs until it yields, parks (channel, lock, sleep, fd wait) or finishes. Tasks are not
  preempted, so one that computes without yielding holds its worker.
- Each worker has its own run queue; idle workers steal half of a busy one's. A task may continue on a
  different worker after any park or yield.
- An idle worker becomes the poller: it waits in kqueue (macOS) or epoll (Linux) for the nearest timer
  or a ready fd.
- When every remaining task is parked and nothing can wake them, `run()` returns `coro::DEADLOCK` and
  prints what they wait in, like Go's "all goroutines are asleep".

## API

[DOCS.md](DOCS.md) documents every call: what it does, an example, and its caveats, plus which errors
are faults and which abort. In short: `spawn`, `spawn_ptr`, `run`, `yield`, `sleep_ms` and `blocking`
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

These hold for every call; what holds for one call is in its caveats in DOCS.md.

- **Memory**: put big buffers on the heap, not in stack locals. `mem` is libc `malloc` on every thread by
  default, so one task may free what another allocated, on any worker. Only code that swaps its thread's
  allocator (say, a tracking allocator) has to keep such memory on one thread.
- **Temp allocator**: `tmem` and `@pool` are per thread. Never park or yield inside `@pool`. A std `List`
  never `init()`ed allocates from `tmem` on its first push, so `init(mem)` any list tasks share.
- **Thread-locals**: a task can resume on another thread after any park or yield, and a function looks
  up a `tlocal`'s address once, even at O0: after a move it reads and writes the old thread's variable,
  racing with that thread. Tasks on different workers also run in parallel: share memory through
  channels, `Lock` or atomics (DOCS.md, Memory model).
- **Locks**: never hold a std `Mutex` across anything that parks; use `coro::Lock`.
- **Blocking calls**: file I/O, DNS and other blocking calls hold their worker unless wrapped in
  `coro::blocking()`.
- **Stack size**: 64 KB by default; `spawn_ptr()` takes a bigger one. Formatting is the big user: one
  `io::printfn` takes about 40 KB at its peak. Calls in a row reuse the same space, so what counts is
  how deep the task already is when it formats. An overflow prints "coro: task stack overflow" and
  ends the process; a single frame over 64 KB can jump the guard page without the message, and a
  `Coro.init_on()` buffer has no guard at all.
- **Many tasks on Linux**: each task's stack is two memory mappings (the stack and its guard page), and
  Linux caps a process at `vm.max_map_count` mappings. The kernel default is 65,530, roughly 30,000
  tasks alive at once; Fedora 39+, Arch and recent Ubuntu ship 1,048,576, roughly 500,000. Check yours
  with `sysctl vm.max_map_count`. It counts tasks that exist at the same moment, not requests over
  time, but a server with one task per connection holds a task for every open connection, idle
  keep-alive ones included. Past the cap, `spawn()` fails, and so can any other `mmap` in the process:
  starting a thread fails with `EAGAIN` (a big `malloc` may still work, merged into an existing
  mapping). Raise it as root with `sysctl -w vm.max_map_count=1048576`, or permanently in
  `/etc/sysctl.d/`. In Docker or Kubernetes, set it on the host: containers can't. Go has no such cap:
  its runtime can grow and move goroutine stacks, which needs a GC that knows every pointer into them.

### What goes wrong

Each of these was run as written in a debug build (O0); the comments show what it printed. An optimised
build uses less stack, so the overflows come later there.

A big local, then formatting: 30 KB plus the formatter's 40 KB overflows the 64 KB stack.

```c3
fn void handler()
{
    char[30 * 1024] buf; // put it on the heap: mem::new_array(char, 30 * 1024)
    buf[0] = 'x';
    io::printfn("first byte %c", buf[0]); // coro: task stack overflow; give spawn_ptr() a bigger stack_size
}
```

Formatting at every level of a recursion: the levels add up, and the formatter comes on top.

```c3
fn void deep(int n)
{
    char[2048] scratch;
    scratch[0] = (char)n;
    if (n > 0) deep(n - 1);
    io::printfn("level %d %d", n, scratch[0]); // overflows from n = 11; use spawn_ptr() with a bigger stack
}
```

A pointer to a local that is gone when the task runs: no crash, just wrong data (see `spawn` in DOCS.md).

```c3
fn void read_later(int* p) => io::printfn("got %d", *p); // got 1588866478

fn void start_worker()
{
    int answer = 42;
    coro::spawn(&read_later, &answer)!!; // copies the pointer; pass answer itself to an int parameter
} // answer is gone here, before run() starts the task
```

Parking inside `@pool`: the first task to leave its pool resets the temp memory of the other, even on one
worker.

```c3
fn void pooled(String name)
{
    @pool()
    {
        String s = string::tformat("%s's string", name);
        coro::sleep_ms(10); // parks inside the pool; allocate s with mem instead
        io::printfn("%s sees: %s", name, s); // A sees: A's string, then B sees: ����������
    };
}
```

Two more of the same kind: a `tmem` string sent over a channel may be reset before the receiver reads
it, so send a `mem` copy; and a std `Mutex` held across a park breaks in every build: on one worker a
second locker hangs forever (O2) or aborts with "Mutex deadlock" (O0); on several, the unlock may run
on another thread and fail, or a waiter blocks its whole worker thread. Use `coro::Lock`.

A segfault in a task, say a null pointer, hangs at full CPU in a debug build on macOS instead of
crashing: c3c 0.8.7's backtrace printer faults inside the fault handler. A plain std thread does the
same. Optimised builds crash as they should, and a stack overflow still prints its message.

## Performance

Compared with Go 1.27 on an M1 Pro (`make bench`, full table in [bench/RESULTS.md](bench/RESULTS.md)):

| Benchmark | c3oroutines | Go |
|---|---|---|
| Spawn a task | 0.21 µs | 0.28 µs |
| Channel ping-pong | 250 ns | 242 ns |
| Memory per parked task | 15.0 KB | 2.7 KB |
| 100k tasks sleeping 10 ms | 400 ms | 40 ms |
| CPU scaling, all cores | 5.9x | 6.0x |
| TCP echo | 118k/s | 138k/s |
| HTTP `GET /`, wrk | 143k/s | 146k/s |
| HTTP CPU per request | 24.8 µs | 23.6 µs |

Each task's stack is a separate mapping with a guard page, so a fresh task costs one 16 KB page and a
page fault. With reused stacks, the 100k-sleeps run takes about 55 ms.

The TCP echo clients are tasks too, so every round trip crosses the runtime twice. The HTTP rows use
`wrk` as the client, on the same machine, so both servers run close to its limit and the CPU time each
server spends per request shows the real difference. Parsing a JSON body barely changes either
(`POST /json` in RESULTS.md).

On Linux (arm64 in Docker, 8 CPUs) both servers are faster and wrk no longer caps them, so the gap
shows: `GET /` runs at 309k/s for c3oroutines and 513k/s for Go, at 12.9 and 7.1 µs CPU per request
([bench/RESULTS-linux.md](bench/RESULTS-linux.md)).

## Not done yet

- No preemption: a task that never yields holds its worker.
- Stacks don't grow; give `spawn_ptr()` a bigger `stack_size` for deep recursion or big locals.
- Freed stacks go back to the OS only when `run()` returns, so the mapping count stays at its peak.

## Development

```sh
make test          # tests at O0 and O2
make test-linux    # tests on Linux x86_64 in Docker (emulated on Apple Silicon)
make test-linux-arm64  # tests on Linux arm64 in Docker, native on Apple Silicon
make test-tsan     # tests under ThreadSanitizer; run after changing the scheduler or a lock
make test-asan     # tests under AddressSanitizer: use-after-free, heap overflows
make stress        # run the tests 100 times; RUNS=, OPT=-O2, LOAD=load; also stress-linux(-arm64)
make examples      # build and run every example
make bench         # benchmarks against Go, writes bench/RESULTS.md; HTTP rows need wrk
make bench-http    # only the HTTP rows, printed
make bench-http-linux  # the HTTP rows on Linux arm64 in Docker, writes bench/RESULTS-linux.md
make fmt           # format with c3fmt
```

A run that fails or hangs during `make stress` leaves its full log in `out/stress/<time>/run-N.txt`:
the test output, commit, machine load and, for a hang, every thread's stack and the scheduler's
counters. Debug from the log, not by waiting for it to happen again.
