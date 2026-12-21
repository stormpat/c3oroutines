# Rules to know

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
- **Long loops**: a loop that computes for long without parking holds its worker, and the tasks queued
  on it wait. Call `coro::check()` in it: it yields once the task has run for about 10 ms.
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
- **Test with sanitizers**: tasks run in parallel and move between threads, so a race can hide until the
  load changes. Run your tests with `c3c compile-test --sanitize=thread`, and again with
  `--sanitize=address`. The library tells both about its task switches, so their reports point at your
  code. A rare race may not show in one ThreadSanitizer run: run it several times. They catch races and
  memory errors, not `tmem` or `@pool` misuse: a reset doesn't free the memory. On Linux, build with
  `--cc clang` and clang's runtime installed; c3c 0.8.7 has no AddressSanitizer on Linux arm64.

## What goes wrong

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
