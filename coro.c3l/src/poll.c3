<*
 Timers and fd readiness. sleep_ms(), read() and write() park the task instead of blocking its worker.
 A worker with nothing to run becomes the poller: it waits in kqueue or epoll for the nearest timer or a ready
 fd, like Go's netpoller. Only one worker polls at a time.

 Each worker keeps its own timer heap, so sleeping tasks on different cores don't share a lock. A worker
 that looks for work fires the expired timers of every heap and queues the woken tasks on itself.

 Each fd is registered once, edge-triggered, like Go: no syscall per wait beyond the read or write itself.

 Close such fds with coro::close(): it drops the poller's registration and state for the fd, so after a
 plain close() a new fd with the same number could look registered and its waiters would never wake.

 shortcut: one waiting task per fd and direction; a second one gets io::BUSY. Go queues them.
 shortcut: an fd number reused by another thread between coro::close() and a woken waiter's retry
 could be mistaken for the old fd; Go guards against this with a reference count per fd.
*>
module coro;
import std::time, std::thread, std::io, std::atomic, std::collections::priorityqueue, libc;

struct Timer @private
{
	Clock at;
	Coro* c; // the task to wake, null for an fd's deadline timer
	Fd fd;
	bool write;
}

fn bool Timer.less(self, Timer other) => self.at < other.at;

extern fn CInt poll_init() @cname("coro_poll_init") @private;
extern fn CInt poll_register(Fd fd) @cname("coro_poll_register") @private;
extern fn CInt poll_wait(CInt* out, CInt max, long timeout_ns) @cname("coro_poll_wait") @private;
extern fn void poll_wake() @cname("coro_poll_wake") @private;
extern fn void poll_forget(Fd fd) @cname("coro_poll_forget") @private;
extern fn CInt set_nonblock(Fd fd) @cname("coro_nonblock") @private;
// shortcut: set after the fd exists, so a fork() and exec() on another thread in between still passes it on;
// accept4() and SOCK_CLOEXEC would close that gap, once std uses them.
extern fn CInt set_cloexec(Fd fd) @cname("coro_cloexec") @private;

// Poll state of one fd.
struct PollDesc @private
{
	Coro* reader;
	Coro* writer;
	bool can_read; // an edge arrived while no reader waited: the next wait returns at once
	bool can_write;
	bool registered;
	Clock read_at; // read and accept deadline, 0 for none
	Clock write_at;
	// The deadline timer and the heap holding it, null for none. It stays between waits and moves on
	// when it fires before the deadline, so a deadline pushed forward on every request costs no heap
	// operation per wait, like Go's.
	Proc* read_timer;
	Proc* write_timer;
	Clock read_timer_at;
	Clock write_timer_at;
}

// Guarded by sched_lock, like the run queue.
PollDesc[] descs @private; // indexed by fd, grown on demand
usz io_waiting @private;
// Atomic: sleep_ms() reads them without sched_lock.
bool polling @private; // a worker is inside poll_wait
Clock poll_until @private; // when that poll_wait times out
usz timer_count @private; // timers in all workers' heaps
// fd deadline timers among them. Only a waiter needs one, and io_waiting counts those, so these don't
// keep run() going or hide a deadlock.
usz fd_timers @private;

<*
 Parks the current task for at least ms milliseconds. Outside a task it sleeps the thread.
*>
fn void sleep_ms(long ms)
{
	if (!in_task())
	{
		thread::sleep_ms(ms);
		return;
	}
	Proc* p = proc();
	p.lock.lock();
	add_timer(p, ms);
	park(&p.lock, SLEEP);
}

// Wakes the current task in ms milliseconds. Called with p.lock held, p = proc().
fn void add_timer(Proc* p, long ms) @private
{
	// ~31 years: far below where ms to ns overflows, so a huge value can't wrap into the past or future.
	add_timer_at(p, { .at = clock::now() + time::ms(min(max(ms, 0), 1_000_000_000_000)), .c = current() });
}

// Called with p.lock held.
fn void add_timer_at(Proc* p, Timer t) @private
{
	atomic::fetch_add(&timer_count, (usz)1);
	if (!t.c) atomic::fetch_add(&fd_timers, (usz)1);
	p.timers.push(t);
	p.note_first();
	// A poller that scanned this heap before the push set polling first, so we see it and wake it.
	if (@atomic_load(polling) && t.at < @atomic_load(poll_until)) poll_wake();
}

<*
 Takes the timer of key's task, or of key's fd and direction, out of p's heap, so it won't fire. Called
 with p.lock held, before the timer fired.

 shortcut: a linear search of the heap; fine for hundreds of timers per worker, an indexed heap beyond.
*>
fn void remove_timer(Proc* p, Timer key) @private
{
	foreach (i, t : p.timers.heap)
	{
		if (t.c != key.c || t.fd != key.fd || t.write != key.write) continue;
		// Sift it to the root as if it were due first, then pop it. std's remove_at breaks the heap.
		for (sz j = i; j > 0; j = (j - 1) / 2) p.timers.heap.swap(j, (j - 1) / 2);
		(void)p.timers.pop();
		p.note_first();
		atomic::fetch_sub(&timer_count, (usz)1);
		if (!key.c) atomic::fetch_sub(&fd_timers, (usz)1);
		// A poller sleeping until this timer would keep run() waiting for nothing.
		if (@atomic_load(polling) && t.at <= @atomic_load(poll_until)) poll_wake();
		return;
	}
	abort("coro: timer to remove not found");
}

<*
 Makes fd non-blocking and registers it with the poller, so read() and write() on it park the task
 instead of the worker. Close it with coro::close().
*>
fn void? nonblock(Fd fd)
{
	if (set_nonblock(fd)) return io::UNKNOWN_ERROR~;
	sched_lock.lock();
	defer sched_lock.unlock();
	register(fd)!;
	*desc(fd) = { ...*desc(fd), .read_at = (Clock)0, .write_at = (Clock)0 };
}

<*
 Closes fd and drops the poller's state for it. Tasks still waiting on it wake up, and their read() or
 write() fails. Use it for every fd given to nonblock(), listen(), accept() or connect().
*>
fn void? close(Fd fd)
{
	sched_lock.lock();
	defer sched_lock.unlock();
	// Closed under the lock: no waiter wakes before the fd is gone.
	if (fd >= 0 && fd < descs.len && descs[fd].registered) poll_forget(fd);
	CInt err = libc::close(fd);
	if (fd >= 0 && fd < descs.len)
	{
		PollDesc* d = &descs[fd];
		foreach (w : (Coro*[]) { d.reader, d.writer })
		{
			if (!w) continue;
			io_waiting--;
			w.closed = true;
			wake(w);
			notify();
		}
		disarm(fd, false);
		disarm(fd, true);
		// notify() skips the poller while a worker is idle, but the poller may now wait on nothing.
		if (polling) poll_wake();
		*d = { };
	}
	if (err) return io::UNKNOWN_ERROR~;
}

// Starts watching fd, forgetting stale edges left by an earlier fd with the same number.
// Waiters stay: coro::close() clears them, so a live waiter means fd is still the same one. Deadlines
// stay too: one set before wait_fd() registers an fd made non-blocking elsewhere is the caller's.
// Called with sched_lock held.
fn void? register(Fd fd) @private
{
	if (poll_register(fd)) return io::UNKNOWN_ERROR~;
	PollDesc* d = desc(fd);
	d.can_read = false;
	d.can_write = false;
	d.registered = true;
}

fn PollDesc* desc(Fd fd) @private
{
	if (fd < descs.len) return &descs[fd];
	PollDesc[] grown = alloc::new_array(task_heap(), PollDesc, max((sz)fd + 1, descs.len * 2, 64));
	grown[:descs.len] = descs[..];
	alloc::free(task_heap(), descs.ptr);
	descs = grown;
	return &descs[fd];
}

<*
 Reads up to buf.len bytes, parking while a non-blocking fd has no data. Returns 0 at end of file.
 Fails with io::BUSY when another task already waits on fd in the same direction.
*>
fn sz? read(Fd fd, char[] buf)
{
	while (true)
	{
		sz n = libc::read(fd, buf.ptr, buf.len);
		if (n >= 0)
		{
			check(); // data was ready, so it didn't park: a read loop could hold the worker forever
			return n;
		}
		wait_fd(fd, false)!;
	}
}

<*
 Writes all of buf, parking while a non-blocking fd is full.
 Fails with io::BUSY when another task already waits on fd in the same direction.
*>
fn sz? write(Fd fd, char[] buf)
{
	sz done;
	while (done < buf.len)
	{
		sz n = libc::write(fd, buf.ptr + done, (usz)(buf.len - done));
		if (n < 0)
		{
			wait_fd(fd, true)!;
			continue;
		}
		done += n;
	}
	check();
	return done;
}

// Called after a failed read or write: parks on EAGAIN, returns at once on EINTR so the caller retries.
fn void? wait_fd(Fd fd, bool write) @private
{
	switch (libc::errno())
	{
		case EINTR:  return;
		case EAGAIN: break;
		default:     return io::UNKNOWN_ERROR~;
	}
	if (!in_task()) return io::WOULD_BLOCK~;
	Coro* c = current();
	sched_lock.lock();
	// An fd made non-blocking by someone else: the poller reports its current state when it is added.
	if (!desc(fd).registered)
	{
		if (catch err = register(fd))
		{
			sched_lock.unlock();
			return err~;
		}
	}
	PollDesc* d = desc(fd);
	Clock at = write ? d.write_at : d.read_at;
	if (at && at <= clock::now())
	{
		sched_lock.unlock();
		return TIMEOUT~;
	}
	bool* ready = write ? &d.can_write : &d.can_read;
	if (*ready)
	{
		*ready = false; // it became ready after the failed call: the caller retries
		sched_lock.unlock();
		return;
	}
	Coro** waiter = write ? &d.writer : &d.reader;
	if (*waiter)
	{
		sched_lock.unlock();
		return io::BUSY~;
	}
	*waiter = c;
	io_waiting++;
	c.timed = false; // set by whoever times us out
	c.closed = false;
	if (at) arm(fd, write, at);
	park(&sched_lock, FD); // every waker holds sched_lock and clears the waiter slot, so none can run before the switch
	if (c.timed) return TIMEOUT~;
	// Not a retry: the fd number may belong to a new fd already, opened by the task that closed it.
	if (c.closed) return io::UNKNOWN_ERROR~;
}

// Makes fd's deadline timer for one direction fire by at. Called with sched_lock held.
fn void arm(Fd fd, bool write, Clock at) @private
{
	PollDesc* d = &descs[fd];
	Proc** p = write ? &d.write_timer : &d.read_timer;
	Clock* due = write ? &d.write_timer_at : &d.read_timer_at;
	if (*p && *due <= at) return; // it fires in time, and moves on if the deadline is later by then
	disarm(fd, write);
	*p = proc() ?: &procs[0];
	*due = at;
	(*p).lock.lock();
	add_timer_at(*p, { .at = at, .fd = fd, .write = write });
	(*p).lock.unlock();
}

// Removes fd's deadline timer for one direction. Called with sched_lock held.
fn void disarm(Fd fd, bool write) @private
{
	PollDesc* d = &descs[fd];
	Proc** slot = write ? &d.write_timer : &d.read_timer;
	Proc* p = *slot;
	if (!p) return;
	*slot = null;
	p.lock.lock();
	remove_timer(p, { .fd = fd, .write = write });
	p.lock.unlock();
}

<*
 fd's deadline timer for one direction fired on p: times out the waiter once the deadline has passed, or
 moves the timer on to a later deadline. Returns the task to wake, if any. Called with sched_lock and
 p.lock held.
*>
fn Coro* fd_deadline(Proc* p, Timer t, Clock now) @private
{
	PollDesc* d = &descs[t.fd];
	*(t.write ? &d.write_timer : &d.read_timer) = null;
	Coro** waiter = t.write ? &d.writer : &d.reader;
	Clock at = t.write ? d.write_at : d.read_at;
	if (!*waiter || !at) return null; // the next wait arms it again
	if (at > now)
	{
		*(t.write ? &d.write_timer : &d.read_timer) = p;
		*(t.write ? &d.write_timer_at : &d.read_timer_at) = at;
		add_timer_at(p, { .at = at, .fd = t.fd, .write = t.write });
		return null;
	}
	Coro* c = *waiter;
	*waiter = null;
	io_waiting--;
	c.timed = true;
	return c;
}

<*
 Sets the deadline for read() and accept() on fd: once at has passed they fail with TIMEOUT, including a
 call already waiting. A deadline in the past wakes such a call now, which also cancels it. at = 0 clears
 the deadline. A read that can complete without waiting still does. The deadline stays until changed or
 until coro::close(fd).
*>
fn void set_read_deadline(Fd fd, Clock at) => set_deadlines(fd, at, true, false);

<*
 Like set_read_deadline(), for write(). A write that times out partway has sent part of its buffer.
*>
fn void set_write_deadline(Fd fd, Clock at) => set_deadlines(fd, at, false, true);

<*
 Sets both the read and the write deadline.
*>
fn void set_deadline(Fd fd, Clock at) => set_deadlines(fd, at, true, true);

fn void set_deadlines(Fd fd, Clock at, bool read, bool write) @private
{
	if (fd < 0) return; // a contract is gone at O2, and desc(-1) would write before the array
	sched_lock.lock();
	defer sched_lock.unlock();
	PollDesc* d = desc(fd);
	if (read) d.read_at = at;
	if (write) d.write_at = at;
	foreach (dir : (bool[]) { false, true })
	{
		if (dir ? !write : !read) continue;
		if (!at)
		{
			disarm(fd, dir); // no deadline now: a waiter waits for the fd alone
			continue;
		}
		Coro** waiter = dir ? &d.writer : &d.reader;
		Coro* c = *waiter;
		if (!c) continue; // the next wait arms the timer
		if (at > clock::now())
		{
			arm(fd, dir, at);
			continue;
		}
		// Due already: time it out now, as its timer would.
		*waiter = null;
		io_waiting--;
		c.timed = true;
		wake(c);
		notify();
		if (polling) poll_wake(); // a poller with no timer waits for this fd alone, like in close()
	}
}

// Handles one poller event: wakes the waiter, or remembers the edge for the next wait.
// Called with sched_lock held.
fn void fd_ready(Fd fd, bool write) @private
{
	if (fd >= descs.len) return;
	PollDesc* d = &descs[fd];
	Coro** waiter = write ? &d.writer : &d.reader;
	Coro* c = *waiter;
	if (!c)
	{
		// Nobody waits, or the deadline beat this edge: keep it for the next wait.
		*(write ? &d.can_write : &d.can_read) = true;
		return;
	}
	wake(c);
	*waiter = null;
	io_waiting--;
}

<*
 Waits for the nearest timer or a ready fd (or only checks, when !block) and queues the tasks they wake.
 Called with sched_lock held; drops it while waiting.
*>
fn void poll(bool block) @private
{
	// Until the real deadline is known, any new timer wakes the poll.
	@atomic_store(polling, true);
	@atomic_store(poll_until, clock::FAR_FUTURE);
	Clock now = clock::now();
	long timeout = block ? -1 : 0;
	if (block)
	{
		Clock at = next_timer();
		if (at != clock::FAR_FUTURE) timeout = max(0, (long)at - (long)now);
		// The timer that sent us here was cancelled since: nothing would end the wait.
		if (at == clock::FAR_FUTURE && !io_waiting) timeout = 0;
	}
	@atomic_store(poll_until, timeout < 0 ? clock::FAR_FUTURE : (Clock)((long)now + timeout));
	sched_lock.unlock();

	CInt[64] events;
	CInt n = poll_wait(&events, events.len, timeout);
	if (n < 0) abort("poll_wait failed");

	sched_lock.lock();
	@atomic_store(polling, false);
	foreach (ev : events[:n]) fd_ready(ev / 2, ev % 2 == 1);
	fire_timers();
	// Also rouses workers that went idle while we polled; one of them may need to poll next.
	if (@atomic_load(idle)) work_ready.broadcast();
}

// The nearest timer of any worker, or FAR_FUTURE. Called with sched_lock held.
fn Clock next_timer() @private
{
	Clock at = clock::FAR_FUTURE;
	foreach (&p : procs) at = min(at, @atomic_load(p.first));
	return at;
}

// run() frees the heaps, and with them the fd deadline timers left in them. Called once its workers are gone.
fn void drop_fd_timers() @private
{
	foreach (&d : descs)
	{
		d.read_timer = null;
		d.write_timer = null;
	}
	timer_count = 0; // only fd timers can be left: a task's timer keeps run() going
	fd_timers = 0;
}

// Publishes when p's earliest timer is due. Called with p.lock held, after each change to p.timers.
fn void Proc.note_first(&self) @private
{
	Clock at = clock::FAR_FUTURE;
	if (try t = self.timers.first()) at = t.at;
	@atomic_store(self.first, at);
}

// Queues every task whose timer has expired, from all workers' heaps, on this worker.
// Called with sched_lock held, so only one worker fires at a time.
fn void fire_timers() @private
{
	if (!@atomic_load(timer_count)) return;
	Clock now = clock::now();
	Queue due;
	usz fired;
	usz fired_fd;
	foreach (&p : procs)
	{
		if (@atomic_load(p.first) > now) continue; // nothing due: skip its lock
		p.lock.lock();
		while (try t = p.timers.first())
		{
			if (t.at > now) break;
			(void)p.timers.pop();
			fired++;
			if (!t.c)
			{
				fired_fd++;
				Coro* c = fd_deadline(p, t, now);
				if (c) due.push(c);
				continue;
			}
			t.c.claimed = true; // a select() waker now leaves it to us
			due.push(t.c);
		}
		p.note_first();
		p.lock.unlock();
	}
	if (fired) atomic::fetch_sub(&timer_count, fired);
	if (fired_fd) atomic::fetch_sub(&fd_timers, fired_fd);
	if (!due.len) return;
	Proc* me = proc();
	for (Coro* c = due.pop(); c; c = due.pop())
	{
		unpark(c);
		me.push(c);
	}
	if (@atomic_load(idle)) work_ready.broadcast(); // so idle workers steal a share
}

fn void wake(Coro* c) @private
{
	unpark(c);
	run_queue.push(c);
}
