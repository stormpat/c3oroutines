# c3oroutines API

Every public call in the `coro` module, grouped by what it is for. Each entry says what the call does,
shows it in use, and lists its caveats. The rules that cut across every call (stack size, memory,
`@pool`, std `Mutex`, blocking calls, many tasks on Linux) are in [RULES.md](RULES.md).

```c3
import coro, coro::chan; // coro::chan only for Chan{T}
```

The examples also use std modules (`std::time`, `std::os::posix`, `libc`, ...) without showing the import.

- **Task**: a function started with `spawn()` and run by `run()` on one of its worker threads.
- **Park**: a task waits (channel, lock, sleep, fd) without holding its worker; the worker runs other
  tasks meanwhile. A task may continue on a different worker after any park or yield.
- **Outside a task**: `main()`, code after `run()`, a plain thread, a `blocking()` job, or a raw `Coro`.

| Group | Calls |
|---|---|
| [Tasks](#tasks) | `spawn`, `spawn_ptr`, `run`, `yield`, `check`, `sleep_ms`, `blocking` |
| [Channels](#channels) | `Chan{T}`: `init`, `send`, `recv`, `recv_timeout`, `close`, `free`, `send_case`, `recv_case`; `select`, `select_timeout` |
| [Lock and WaitGroup](#lock-and-waitgroup) | `Lock`: `init`, `lock`, `unlock`, `destroy`; `WaitGroup`: `init`, `add`, `done`, `wait`, `destroy` |
| [fd I/O](#fd-io) | `nonblock`, `read`, `write`, `close`, `set_read_deadline`, `set_write_deadline`, `set_deadline` |
| [TCP](#tcp) | `listen`, `accept`, `connect` |
| [Signals](#signals) | `wait_signal` |
| [Raw coroutines](#raw-coroutines) | `Coro`: `init`, `init_on`, `resume`, `is_done`, `free`; `yield`, `current` |
| [Types and constants](#types-and-constants) | `CoroFn`, `DEFAULT_STACK_SIZE`, `Case`, faults |
| [Errors](#errors) | faults against aborts |
| [Memory model](#memory-model) | what each call orders between tasks |

## Tasks

### `spawn`

```c3
macro void? spawn($func, ...)
```

Starts `func(args...)` as a new task, like Go's `go f(a, b)`. The arguments are copied now, so
locals and temporaries are fine to pass. A task spawned before `run()` starts when `run()` does; one
spawned by a task starts on that task's worker, or is stolen by an idle one.

```c3
fn void greet(String name, int times)
{
    for (int i = 0; i < times; i++) io::printfn("hello %s", name);
}

fn void main()
{
    coro::spawn(&greet, "Ada", 2)!!;
    coro::spawn(&greet, "Linus", 1)!!;
    coro::run()!!;
}
```

Caveats:
- Up to four arguments; pass a struct, or a pointer to one, for more.
- A pointer argument is copied as a pointer: what it points to must stay valid until the task is done
  with it. `main()`'s locals qualify, since `run()` returns only after every task; a local of a function
  that returns before its tasks run does not.
- The stack is 64 KB. For more, use `spawn_ptr()`.
- The function can't return an optional (`int?`): handle the fault inside, or send it over a channel.
- Fails with a `vm::` fault when the stack can't be mapped; on Linux that is usually the mapping limit
  ([RULES.md](RULES.md), Many tasks on Linux).

### `spawn_ptr`

```c3
fn void? spawn_ptr(CoroFn func, void* arg, sz stack_size = DEFAULT_STACK_SIZE)
```

Starts `func(arg)` as a new task, like `spawn()` but with one `void*` argument and a choice of stack
size. Nothing is copied: `arg` is passed as it is.

```c3
struct Job
{
    int id;
    long sum;
}

fn void crunch(void* arg)
{
    Job* job = arg;
    char[32 * 1024] scratch; // with io::printfn's 40 KB on top, too much for the default 64 KB stack
    foreach (i, &c : scratch) *c = (char)i;
    foreach (c : scratch) job.sum += c;
    io::printfn("job %d: %d", job.id, job.sum);
}

fn void main()
{
    Job job = { .id = 1 };
    coro::spawn_ptr(&crunch, &job, 256 * 1024)!!;
    coro::run()!!; // job outlives the task: run() returns after it
}
```

Caveats:
- `arg` must stay valid until the task is done with it, as for `spawn()`'s pointers.
- Stacks of the default size are reused from a cache; any other size costs an `mmap` when the task
  starts and a `munmap` when it ends.
- Fails with `vm::INVALID_ARGS` for a `stack_size` of 0 or less.

### `run`

```c3
fn void? run(int workers = 0)
```

Runs every task on `workers` threads until none is left, then returns. 0 or less means one worker per CPU.
The calling thread is one of the workers, so `run()` blocks it. There is no main task as in Go: code
after `run()` runs once every task has finished, and `run()` can be called again for new tasks.

When every remaining task is parked and nothing can wake them, `run()` prints what they wait in, say
`coro: deadlock, every task is parked: 2 in Chan.recv, 1 in Lock.lock`, and returns `coro::DEADLOCK`.
The tasks stay parked: wake one and call `run()` again.

```c3
fn void waiter(Chan{int}* never)
{
    if (catch err = never.recv()) io::printfn("waiter woke up: %s", err);
}

fn void main()
{
    Chan{int} never;
    never.init()!!;
    defer never.free();
    coro::spawn(&waiter, &never)!!;
    if (catch err = coro::run()) io::printfn("run() returned %s", err); // DEADLOCK: nobody sends
    never.close(); // wakes the waiter with CHANNEL_CLOSED
    coro::run()!!;
}
```

Caveats:
- A task that never finishes keeps `run()` from returning, and one that computes without reaching a
  check point (see [`check`](#check)) also holds its worker.
- `run()` inside `run()` aborts, from a task or a `blocking()` job alike.
- Wake-ups that only a plain thread would send don't count: `run()` reports `DEADLOCK` even if such a
  thread sends on a channel later. Wake-ups from `blocking()` jobs, timers and fds do count, and so
  does a task in `wait_signal()`: `run()` then waits for a signal instead of reporting `DEADLOCK`.
- If the OS refuses some worker threads, `run()` goes on with the ones it got.

### `yield`

```c3
fn void yield()
```

In a task: lets the other tasks run, and puts this one at the back of its worker's queue. In a raw
`Coro`: returns to whoever resumed it (see [Raw coroutines](#raw-coroutines)).

```c3
fn void crunch(long* total)
{
    for (long i = 0; i < 10_000_000; i++)
    {
        *total += i;
        if (i % 100_000 == 0) coro::yield(); // let the other tasks on this worker run
    }
}
```

Caveats:
- Outside any coroutine it is a contract violation: an abort in safe builds, undefined with `-O2`.
- The task may continue on another worker, so don't yield inside `@pool` or while holding a std
  `Mutex`.

### `check`

```c3
fn void check()
```

Yields if this task has run for about 20 ms without parking, so the other tasks on its worker get a
turn; otherwise it returns at once, at the cost of one load. A watchdog thread that `run()` starts
decides when: it looks at every worker each 5 ms, and backs off to 100 ms while they are all idle.

```c3
fn void crunch(long* total)
{
    for (long i = 0; i < 10_000_000; i++)
    {
        *total += i;
        coro::check(); // cheap enough for every round
    }
}
```

Caveats:
- The library checks too, wherever a call returns without parking: channel sends and receives,
  `select`, `Lock.lock()`, `WaitGroup.wait()`, `read()`, `write()` and `accept()`. Each of them may
  therefore yield, and the task may continue on another worker, as after any park.
- Nothing forces a task to yield: a loop with no check point holds its worker for good.
- After a quiet spell, a task can run up to about 110 ms before it is asked to yield.
- Outside a task it does nothing.

### `sleep_ms`

```c3
fn void sleep_ms(long ms)
```

Parks the task for at least `ms` milliseconds. Outside a task it sleeps the calling thread.

```c3
fn void ticker()
{
    for (int i = 0; i < 3; i++)
    {
        io::printn("tick");
        coro::sleep_ms(100); // the worker runs other tasks meanwhile
    }
}
```

Caveats:
- In a raw `Coro`, even one resumed by a task, it sleeps the thread.
- Timers fire when a worker looks for work, so workers busy with tasks that don't yield delay them.
- Values above about 31 years are cut to that.

### `blocking`

```c3
fn void blocking(CoroFn func, void* arg)
```

Runs `func(arg)` on a pool thread and returns when it has finished; the task is parked meanwhile, so
the call doesn't hold a worker. Use it for anything that blocks and can't be polled: file I/O, DNS,
a C database client, std's `thread::sleep_ms`. Pool threads start as needed, up to 1,024, and live until
the process exits.

```c3
struct Load
{
    String path;
    char[] data;
    fault err;
}

fn void load_file(void* arg)
{
    Load* l = arg;
    char[]? data = file::load(mem, l.path);
    if (catch err = data)
    {
        l.err = err;
        return;
    }
    l.data = data;
}

fn void handler()
{
    Load l = { .path = "config.json" };
    coro::blocking(&load_file, &l); // a local is fine: blocking() returns after load_file()
    if (l.err) return;
    defer free(l.data);
    io::printfn("%d bytes", l.data.len);
}
```

Caveats:
- `func` runs on a plain thread, not in a task: it must not use channels, `Lock`, `WaitGroup` or
  `yield()`, which abort or misbehave there.
- It can't be stopped. A timeout can only stop waiting for it: run it in its own task and wait on a
  channel with `recv_timeout()` (`examples/query_timeout.c3`).
- Fd deadlines don't reach a call running here.
- At most 1,024 jobs run at once; more wait for a free thread. Jobs that wait on each other can then
  hang for good: 1,024 jobs blocked on reads whose writers are jobs still in the queue.
- While a job runs, `run()` never reports a deadlock: it can't tell a slow job from a stuck one. A job
  that never returns hangs `run()` silently, as a goroutine stuck in a system call does in Go.
- Outside a task, or if no pool thread can be started, `func` runs right away on the calling thread.
- Each job runs in its own `@pool`: its `tmem` allocations end with it.

## Channels

`Chan{T}` is Go's `chan T`: a typed queue with an optional buffer, safe from tasks on any worker.
Values are copied in and out as bytes.

### `Chan.init`

```c3
fn void? Chan.init(&self, sz capacity = 0)
```

Sets up the channel. Capacity 0 is unbuffered: a send waits until a receiver takes the value. With a
capacity, up to that many values wait in the buffer without a receiver. Fails with `mem::OUT_OF_MEMORY`
when the buffer can't be allocated, and `vm::INVALID_ARGS` for a negative capacity.

```c3
fn void main()
{
    Chan{String} jobs;
    jobs.init(16)!!; // up to 16 values wait without a receiver
    defer jobs.free();
}
```

Caveats:
- Don't copy a `Chan` after `init()`: it holds a mutex. Pass `&ch`, and loop with `foreach (&ch : chans)`,
  not `foreach (ch : chans)`, which copies each one.

### `Chan.free`

```c3
fn void Chan.free(&self)
```

Frees the buffer and the lock.

Caveats:
- No task may still use or wait on the channel.
- Values still in the buffer are dropped, not freed: drain the channel first if they own memory.

### `Chan.send`

```c3
fn void Chan.send(&self, Type value)
```

Sends `value`. Parks while there is no waiting receiver and no room in the buffer.

```c3
fn void producer(Chan{int}* ch)
{
    for (int i = 0; i < 3; i++) ch.send(i);
    ch.close(); // tells the receiver there is no more
}
```

Caveats:
- A send on a closed channel aborts, like Go's panic. So does a send parked on a channel when it is
  closed: only the sending side should close.
- Outside a task it works while it doesn't have to wait; waiting there aborts.
- The value is copied as bytes: a `String` or pointer shares its memory with the receiver. Don't send
  `tmem` memory; it may be reset before the receiver reads it.

### `Chan.recv`

```c3
fn Type? Chan.recv(&self)
```

Receives a value, parking while the channel is empty and open. Fails with `coro::CHANNEL_CLOSED` once
the channel is closed and drained, so a loop reads until the sender closes it:

```c3
fn void consumer(Chan{int}* ch)
{
    while (try v = ch.recv()) io::printfn("got %d", v);
}
```

Caveats:
- To wait only for the close, write `(void)ch.recv()`; `!!` would abort on `CHANNEL_CLOSED`.
- Outside a task it works while it doesn't have to wait; waiting there aborts.
- No way to check for closed without receiving, as in Go: `recv_timeout(0)` or `select_timeout(0, ...)`
  come closest, and take a value if there is one.

### `Chan.recv_timeout`

```c3
fn Type? Chan.recv_timeout(&self, long ms)
```

Like `recv()`, but fails with `coro::TIMEOUT` when nothing arrives within `ms` milliseconds. 0 doesn't
wait at all, so it also works outside a task; below 0 waits forever.

```c3
fn void watch(Chan{int}* events)
{
    while (true)
    {
        int? ev = events.recv_timeout(1000);
        if (try ev)
        {
            io::printfn("event %d", ev);
            continue;
        }
        if (@catch(ev) != coro::TIMEOUT) return; // closed
        io::printn("quiet for 1 s");
    }
}
```

### `Chan.close`

```c3
fn void Chan.close(&self)
```

Closes the channel. Values in the buffer can still be received; after them every receiver, waiting or
new, gets `CHANNEL_CLOSED`. So a close wakes all receivers at once, which makes a channel of nothing
Go's "done" channel:

```c3
fn void worker(int id, Chan{int}* done)
{
    (void)done.recv(); // returns CHANNEL_CLOSED once stop() closes it
    io::printfn("worker %d stops", id);
}

fn void stop(Chan{int}* done)
{
    coro::sleep_ms(100);
    done.close();
}
```

Caveats:
- Closing a closed channel aborts.
- Senders parked on the channel abort when it closes; close from the sending side, after the last send.

### `Chan.send_case` and `Chan.recv_case`

```c3
fn Case Chan.send_case(&self, Type* value)
fn Case Chan.recv_case(&self, Type* value, bool* ok = null)
```

Make one operation for `select()`: send `*value`, or receive into `*value`. With `ok`, a receive sets
it to false when the channel was closed (and `*value` to zero) and to true otherwise.

```c3
fn void try_send(Chan{int}* ch, int v)
{
    if (catch coro::select_timeout(0, ch.send_case(&v))) io::printfn("full, dropped %d", v);
}
```

Caveats:
- `value` and `ok` must stay valid until `select()` returns; a local of the calling function is.
- A send case on a closed channel aborts, as `send()` does.

### `select`

```c3
fn sz select(Case ...cases)
```

Waits until one of the cases can complete, completes it and returns its index, like Go's `select`.
When several are ready, they take turns. A receive case on a closed channel completes at once.

```c3
fn void route(Chan{int}* nums, Chan{String}* words)
{
    while (true)
    {
        int n;
        String w;
        bool open;
        switch (coro::select(nums.recv_case(&n, &open), words.recv_case(&w)))
        {
            case 0:
                if (!open) return; // nums closed
                io::printfn("number %d", n);
            case 1:
                io::printfn("word %s", w);
        }
    }
}
```

Caveats:
- It needs at least one case.
- There is no nil case, as in Go: a zeroed `Case` crashes. To leave a case out, build the list and pass
  `...cases[:n]`.
- Outside a task it works while a case is ready; waiting there aborts.
- Ready cases take turns round-robin per thread, where Go picks at random.

### `select_timeout`

```c3
fn sz? select_timeout(long ms, Case ...cases)
```

Like `select()`, but fails with `coro::TIMEOUT` when no case completes within `ms` milliseconds. 0
doesn't wait, like Go's `default` case, and also works outside a task; below 0 waits forever.

```c3
fn void poll_both(Chan{int}* nums, Chan{String}* words)
{
    int n;
    String w;
    sz? i = coro::select_timeout(100, nums.recv_case(&n), words.recv_case(&w));
    if (catch i) io::printn("nothing for 100 ms");
}
```

## Lock and WaitGroup

Go's `sync.Mutex` and `sync.WaitGroup` for tasks: a task that has to wait parks instead of blocking
its worker. Outside a task they work while they don't have to wait; waiting there aborts.

### `Lock.init` and `Lock.destroy`

```c3
fn void? Lock.init(&self)
fn void Lock.destroy(&self)
```

Set up and tear down the lock. `destroy()` only when no task holds or waits for it. Don't copy a
`Lock` after `init()`.

### `Lock.lock` and `Lock.unlock`

```c3
fn void Lock.lock(&self)
fn void Lock.unlock(&self)
```

`lock()` takes the lock, parking while another task holds it. `unlock()` hands it to the
longest-waiting task, or leaves it free. Unlike a std `Mutex`, it may be held across anything that
parks, and any task may unlock it, not only the one that locked it.

```c3
struct Account
{
    Lock lock;
    long balance;
}

fn void deposit(Account* a, long amount)
{
    a.lock.lock();
    defer a.lock.unlock();
    long b = a.balance;
    coro::sleep_ms(1); // parks while holding the lock: fine with coro::Lock
    a.balance = b + amount;
}

fn void main()
{
    Account a;
    a.lock.init()!!;
    defer a.lock.destroy();
    for (int i = 0; i < 10; i++) coro::spawn(&deposit, &a, 100)!!;
    coro::run()!!;
    io::printfn("balance %d", a.balance); // 1000
}
```

Caveats:
- Not reentrant: locking it twice in one task parks that task for good, and `run()` returns
  `DEADLOCK`.
- Unlocking a lock that isn't locked aborts.
- Waiters get it in order, always, like Go's starvation mode. No `try_lock`, read-write lock or `Once`.

### `WaitGroup.init` and `WaitGroup.destroy`

```c3
fn void? WaitGroup.init(&self)
fn void WaitGroup.destroy(&self)
```

Set up and tear down the group. `destroy()` only when no task waits on it. Don't copy a `WaitGroup`
after `init()`.

### `WaitGroup.add`, `WaitGroup.done` and `WaitGroup.wait`

```c3
fn void WaitGroup.add(&self, long n = 1)
fn void WaitGroup.done(&self)
fn void WaitGroup.wait(&self)
```

Count outstanding work: `add()` before starting a piece, `done()` when it has finished, and `wait()`
parks until the count is back at 0, then wakes every waiter.

```c3
fn void fetch(int id, WaitGroup* wg)
{
    defer wg.done();
    coro::sleep_ms(10 * (long)id);
}

fn void gather()
{
    WaitGroup wg;
    wg.init()!!;
    defer wg.destroy();
    for (int i = 1; i <= 3; i++)
    {
        wg.add();
        coro::spawn(&fetch, i, &wg)!!;
    }
    wg.wait(); // wg outlives the fetch tasks: gather() waits for them here
    io::printn("all fetched");
}
```

Caveats:
- Call `add()` before `spawn()`, not in the new task: otherwise `wait()` may see 0 before the task has
  started.
- A count below 0 aborts.

## fd I/O

`read()` and `write()` park the task while an fd isn't ready, instead of blocking the worker. One
worker at a time waits in kqueue (macOS) or epoll (Linux) for ready fds and timers, like Go's
netpoller.

### `nonblock`

```c3
fn void? nonblock(Fd fd)
```

Makes `fd` non-blocking and registers it with the poller, so `read()` and `write()` on it park the
task. `listen()`, `accept()` and `connect()` do this for their sockets already.

```c3
fn void main()
{
    CInt[2] fds;
    if (posix::pipe(&fds)) return;
    coro::nonblock(fds[0])!!;
    coro::nonblock(fds[1])!!;
    // ... spawn tasks that read fds[0] and write fds[1], then run() ...
    (void)coro::close(fds[0]);
    (void)coro::close(fds[1]);
}
```

Caveats:
- Close the fd with `coro::close()`, not `libc::close()` or std's `close()`; see `close`.
- It resets the fd's deadlines: set them after.
- Fails with `io::UNKNOWN_ERROR` when the OS refuses. It is for pipes, sockets and terminals: macOS
  refuses `/dev/null`, and Linux refuses regular files. Read files with `blocking()`.

### `read`

```c3
fn sz? read(Fd fd, char[] buf)
```

Reads up to `buf.len` bytes, parking while a non-blocking fd has no data, and returns how many it
read; 0 means end of file, or an empty `buf`.

```c3
fn void reader(CInt fd)
{
    char[64] buf;
    while (true)
    {
        sz? n = coro::read(fd, &buf);
        if (catch n) return;
        if (!n) return; // the writer closed its end
        io::printfn("read %s", (String)buf[:n]);
    }
}
```

Caveats:
- On a blocking fd it blocks the whole worker: call `nonblock()` first.
- Only one task may wait per fd and direction; a second gets `io::BUSY`.
- Fails with `coro::TIMEOUT` after the read deadline, and with `io::WOULD_BLOCK` outside a task when
  there is no data.
- Every other OS error is `io::UNKNOWN_ERROR`; `libc::errno()` right after holds the cause.

### `write`

```c3
fn sz? write(Fd fd, char[] buf)
```

Writes all of `buf`, parking whenever a non-blocking fd is full, and returns `buf.len`.

```c3
fn void writer(CInt fd)
{
    foreach (word : (String[]) { "one", "two", "three" }) coro::write(fd, word)!!;
    (void)coro::close(fd);
}
```

Caveats:
- When it fails partway (a deadline, a closed peer), part of `buf` was sent, and it doesn't say how
  much.
- The same as `read()` for blocking fds, `io::BUSY`, `io::WOULD_BLOCK` and other OS errors.
- A write to a closed socket or pipe fails with an error instead of killing the process: the library
  catches `SIGPIPE`.

### `close`

```c3
fn void? close(Fd fd)
```

Closes `fd` and drops the poller's state for it. Tasks still waiting on it wake, and their `read()` or
`write()` fails. Use it for every fd given to `nonblock()`, `listen()`, `accept()` or `connect()`.

```c3
fn void serve_one(TcpSocket conn)
{
    defer (void)coro::close(conn.sock);
    coro::write(conn.sock, "hello\n")!!;
}
```

Caveats:
- After a plain `close()`, the poller still knows the fd: a new fd with the same number could look
  registered, and its waiters never wake.
- A task still waiting on the fd fails, even if a new fd has its number already. A task that calls
  `read()` or `write()` with the fd after the close can reach that new fd, as after any `close()`.
- It also clears the fd's deadlines.

### `set_read_deadline`, `set_write_deadline` and `set_deadline`

```c3
fn void set_read_deadline(Fd fd, Clock at)
fn void set_write_deadline(Fd fd, Clock at)
fn void set_deadline(Fd fd, Clock at)
```

Deadlines work like Go's `SetDeadline`: a point in time, not a duration per call, so one deadline
covers a whole request. Once `at` has passed, `read()` and `accept()` fail with `coro::TIMEOUT` (the
read deadline), and so does `write()` (the write deadline). `set_deadline()` sets both. `(Clock)0`
clears a deadline.

Setting one also reaches a call already waiting: a deadline in the past wakes it at once, which is how
another task cancels it, for example to stop an `accept()` loop on shutdown.

```c3
fn void handle(TcpSocket conn)
{
    defer (void)coro::close(conn.sock);
    char[512] buf;
    coro::set_read_deadline(conn.sock, clock::now() + time::sec(5));
    sz? n = coro::read(conn.sock, &buf); // coro::TIMEOUT after 5 s without data
    if (catch err = n) io::printfn("read: %s", err);
}

fn void stop_accepting(TcpServerSocket* server)
{
    coro::set_read_deadline(server.sock, clock::now()); // accept() in another task returns TIMEOUT now
}
```

Caveats:
- A deadline stays until changed, or until `coro::close()` or `nonblock()` on the fd; set it after
  `nonblock()`.
- A call that can complete without waiting still does after the deadline.
- A negative fd is ignored.
- `connect()` and `blocking()` jobs run on pool threads, out of a deadline's reach.

## TCP

On top of std's `std::net::tcp`, with non-blocking sockets: use `coro::read()`, `coro::write()` and
`coro::close()` on `sock.sock`.

### `listen`

```c3
fn TcpServerSocket? listen(String host, int port, int backlog = 128)
```

Listens on `host:port`, with `SO_REUSEADDR`. Port 0 picks a free port; std's `local_port()` says which.

```c3
fn void main()
{
    TcpServerSocket server = coro::listen("127.0.0.1", 0)!!;
    defer (void)coro::close(server.sock);
    io::printfn("listening on %d", server.local_port()!!);
}
```

Caveats:
- Fails with std's net faults, say when the port is taken.

### `accept`

```c3
fn TcpSocket? accept(TcpServerSocket* server)
```

Waits for the next connection, parking the task while none is pending, and returns it non-blocking.

```c3
fn void echo(TcpSocket conn)
{
    defer (void)coro::close(conn.sock);
    char[512] buf;
    while (true)
    {
        sz n = coro::read(conn.sock, &buf) ?? 0;
        if (!n || @catch(coro::write(conn.sock, buf[:n]))) return;
    }
}

fn void accept_loop(TcpServerSocket* server)
{
    while (true)
    {
        TcpSocket? conn = coro::accept(server);
        if (catch conn) return; // a read deadline on server stops the loop
        coro::spawn(&echo, conn)!!;
    }
}
```

Caveats:
- It follows the server socket's read deadline, the way to stop an accept loop from another task.
- Only one task may wait in `accept()` per server; a second gets `io::BUSY`.
- Fails like `read()`: `TIMEOUT`, `BUSY`, `WOULD_BLOCK` outside a task, `UNKNOWN_ERROR`.

### `connect`

```c3
fn TcpSocket? connect(String host, int port)
```

Connects to `host:port` and returns a non-blocking socket. The DNS lookup and the connect run on a
pool thread, as with `blocking()`, so they don't hold a worker.

```c3
fn void client(int port)
{
    TcpSocket sock = coro::connect("127.0.0.1", port)!!;
    defer (void)coro::close(sock.sock);
    coro::write(sock.sock, "ping")!!;
}
```

Caveats:
- Deadlines don't reach it, and it can't be cancelled; a host that doesn't answer takes the OS's
  connect timeout.
- Fails with std's net faults, say when the connection is refused.

## Signals

### `wait_signal`

```c3
fn CInt? wait_signal(CInt ...sigs)
```

Parks the task until a signal arrives, and returns its number. Each signal in `sigs` is caught from the
first call that names it: it no longer kills the process or runs another handler, but waits for the
next call. A signal that comes while no task waits is kept for the next call.

```c3
fn void stop_on_signal(TcpServerSocket* server)
{
    CInt sig = coro::wait_signal(libc::SIGINT, libc::SIGTERM)!!;
    io::printfn("signal %d, stopping", sig);
    coro::set_read_deadline(server.sock, clock::now()); // ends the accept loop
}
```

Caveats:
- Before that first call, the signals still have their default action, which for `SIGINT` and
  `SIGTERM` ends the process: spawn the waiting task first, or call it once outside a task.
- A call returns any caught signal, not only those in `sigs`, so let one task wait for all of them; a
  second waiting task gets `io::BUSY`.
- Outside a task it returns a signal that is already waiting, or fails with `io::WOULD_BLOCK`; either
  way it has started catching `sigs`.
- Signals stay caught for the life of the process.
- Fails with `vm::INVALID_ARGS` for a signal number outside 1 to 64, and with `io::UNKNOWN_ERROR` for
  one the OS doesn't have or won't let a program catch, like `SIGKILL` or 64 on macOS.
- Don't wait for `SIGSEGV`, `SIGBUS`, `SIGFPE` or `SIGILL`: a real fault then repeats forever at full
  CPU instead of crashing, and the stack overflow message is lost.

## Raw coroutines

A `Coro` is a coroutine without the scheduler: `resume()` runs it on the calling thread until it calls
`yield()` or finishes. Useful for generators and state machines. Tasks are built on it.

### `Coro.init`

```c3
fn void? Coro.init(&self, CoroFn func, void* arg, sz stack_size = DEFAULT_STACK_SIZE)
```

Sets up a coroutine that will run `func(arg)` on its own stack, with a guard page below it. Nothing
runs until the first `resume()`.

```c3
struct Fib
{
    int count;
    long value; // the generator's output
}

fn void fibonacci(void* arg)
{
    Fib* fib = arg;
    long a = 0;
    long b = 1;
    for (int i = 0; i < fib.count; i++)
    {
        fib.value = a;
        coro::yield();
        long next = a + b;
        a = b;
        b = next;
    }
}

fn void main()
{
    Fib fib = { .count = 10 };
    Coro gen;
    gen.init(&fibonacci, &fib)!!;
    defer gen.free();
    while (true)
    {
        gen.resume();
        if (gen.is_done()) break;
        io::printf("%d ", fib.value); // 0 1 1 2 3 5 8 13 21 34
    }
    io::printn();
}
```

Caveats:
- Inside a raw `Coro`, `sleep_ms()` sleeps the thread, and channels, `Lock` and `WaitGroup` abort when
  they would wait, even when a task resumed it: only tasks park.
- Fails with `vm::INVALID_ARGS` for a `stack_size` of 0 or less, or a `vm::` fault when the stack can't
  be mapped.

### `Coro.init_on`

```c3
fn void Coro.init_on(&self, CoroFn func, void* arg, char[] stack)
```

Like `init()`, but runs on `stack`, memory you own: a local or static buffer, an arena, memory to look
at afterwards (`examples/custom_stack.c3` measures how deep a coroutine went this way).

```c3
fn void count(void* arg)
{
    int* n = arg;
    for (*n = 0; *n < 3; (*n)++) coro::yield();
}

fn void main()
{
    char[16 * 1024] stack; // no printing in count(): formatting needs about 40 KB
    int n;
    Coro c;
    c.init_on(&count, &n, &stack);
    for (c.resume(); !c.is_done(); c.resume()) io::printfn("n = %d", n); // n = 0, 1, 2
}
```

Caveats:
- No guard page: an overflow silently overwrites whatever lies below the buffer.
- The buffer must outlive the coroutine; `free()` leaves it alone.
- At least 4 KB, a contract checked in safe builds.

### `Coro.resume`

```c3
fn void Coro.resume(&self)
```

Runs the coroutine until it yields or finishes. A coroutine may resume another one; each `yield()`
returns to its own resumer.

Caveats:
- Resuming a finished or running coroutine is a contract violation: an abort in safe builds,
  undefined with `-O2`.

### `Coro.is_done`

```c3
fn bool Coro.is_done(&self)
```

True once the coroutine's function has returned.

### `Coro.free`

```c3
fn void Coro.free(&self)
```

Frees the stack, unless `init_on()` was given it. Freeing twice does nothing.

Caveats:
- A coroutine freed before it finished is dropped where it stands: its `defer`s don't run, and what it
  allocated leaks.
- Freeing a running coroutine is a contract violation.

### `yield`

See [`yield`](#yield) under Tasks: in a raw `Coro` it returns to the resumer.

### `current`

```c3
fn Coro* current()
```

The coroutine running on this thread, raw or task, or null outside any.

```c3
fn void where()
{
    io::printn(coro::current() ? "in a coroutine" : "on a plain thread");
}
```

## Types and constants

| Name | What it is |
|---|---|
| `CoroFn` | `fn void(void* arg)`: what `spawn_ptr()`, `blocking()` and `Coro.init()` run |
| `DEFAULT_STACK_SIZE` | 64 KB, the stack of `spawn()` and the default elsewhere |
| `Case` | One `select()` operation, from `send_case()` or `recv_case()` |
| `coro::TIMEOUT` | A timeout or deadline passed |
| `coro::CHANNEL_CLOSED` | `recv()` on a closed, drained channel |
| `coro::DEADLOCK` | `run()` found every remaining task parked for good |

A stack only uses memory for the pages a task touches, so 64 KB of stack costs about one page per
parked task: 4 KB on Linux and x86_64, 16 KB on Apple Silicon, where 100,000 parked tasks take 1.6 GB.

## Errors

The split is Go's: what can happen in a correct program is a fault, handled with `?` and `catch`; a
programming mistake ends the process.

| Fault | From |
|---|---|
| `coro::TIMEOUT` | `recv_timeout`, `select_timeout`, fd deadlines |
| `coro::CHANNEL_CLOSED` | `recv` on a closed, drained channel |
| `coro::DEADLOCK` | `run()`, when every task left is parked for good |
| `io::BUSY` | a second waiter on an fd and direction, or for signals |
| `io::WOULD_BLOCK` | `read`, `write`, `accept` outside a task, fd not ready |
| `io::UNKNOWN_ERROR` | any other OS error in fd calls |

`spawn()` passes on the `vm::` fault when it can't map a stack, and `listen`, `accept` and `connect`
pass on std's net faults. `read()` returns 0 at end of file, not a fault.

`io::UNKNOWN_ERROR` hides which OS error it was: a peer that reset the connection looks the same as a
bad fd. `libc::errno()` read right after the failed call still holds the cause.

These abort, in every build:
- `send` on a closed channel, or `close` of a closed one, like Go's panic;
- `unlock` of a `Lock` that isn't locked, or a `WaitGroup` count below zero;
- a channel, `Lock.lock` or `WaitGroup.wait` that would have to wait outside a task;
- `run()` while `run()` is running;
- a task stack overflow, with the message `coro: task stack overflow`.

`@require` contracts (`yield()` outside a coroutine, `select()` with no cases, a raw `Coro` resumed
after it finished) abort only in safe builds; with `-O2` or above, breaking one is undefined.

## Memory model

C3 uses the C11 memory model: two threads touching the same memory, at least one writing, with no
happens-before between them, is a data race and undefined behaviour. Tasks on different workers run on
different threads at the same time, so this holds between tasks too. Cooperative scheduling doesn't
make plain shared variables safe, unless `run(1)` keeps every task on one thread.

Like Go's memory model, these calls order memory: everything a task wrote before the first is visible
after the second.

- `spawn()` happens before the task starts.
- A send happens before the receive of that value returns, in `recv`, `recv_timeout` or `select`.
- `close()` happens before a receive that reports the channel closed.
- `Lock.unlock()` happens before the next `Lock.lock()` returns.
- `WaitGroup.done()` happens before the `wait()` it releases returns.
- A `blocking()` job happens before `blocking()` returns.
- Every task's end happens before `run()` returns.

Anything else shared between tasks needs one of these, a std `Mutex` not held across a park, or
`std::atomic`.

Caveats:
- A task can resume on a different thread after any park or yield, but C3 assumes a function stays on
  one thread. A `tlocal` read across a park may be the old thread's, or a cached address of it. Read
  thread-locals only between parks; this is also why `tmem` and `@pool` must not span one.
