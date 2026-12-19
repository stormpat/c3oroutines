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
	Coro* c;
}

fn bool Timer.less(self, Timer other) => self.at < other.at;

extern fn CInt poll_init() @cname("coro_poll_init") @private;
extern fn CInt poll_register(Fd fd) @cname("coro_poll_register") @private;
extern fn CInt poll_wait(CInt* out, CInt max, long timeout_ns) @cname("coro_poll_wait") @private;
extern fn void poll_wake() @cname("coro_poll_wake") @private;
extern fn void poll_forget(Fd fd) @cname("coro_poll_forget") @private;
extern fn CInt set_nonblock(Fd fd) @cname("coro_nonblock") @private;

// Poll state of one fd.
struct PollDesc @private
{
	Coro* reader;
	Coro* writer;
	bool can_read; // an edge arrived while no reader waited: the next wait returns at once
	bool can_write;
	bool registered;
}

// Guarded by sched_lock, like the run queue.
PollDesc[] descs @private; // indexed by fd, grown on demand
usz io_waiting @private;
// Atomic: sleep_ms() reads them without sched_lock.
bool polling @private; // a worker is inside poll_wait
Clock poll_until @private; // when that poll_wait times out
usz timer_count @private; // timers in all workers' heaps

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
	park_timed(null, ms, SLEEP);
}

<*
 Parks the current task until its timer fires in ms milliseconds. With a lock (a channel's, held by the
 caller), ready() can wake it sooner, after cancel_timer(); the lock is released once the timer is set.
*>
fn void park_timed(Mutex* lock, long ms, Wait wait) @private
{
	Coro* c = current();
	Proc* p = proc();
	// ~31 years: far below where ms to ns overflows, so a huge value can't wrap into the past.
	Clock at = clock::now() + time::ms(min(ms, 1_000_000_000_000));
	p.lock.lock();
	if (lock)
	{
		c.timer = p;
		lock.unlock(); // a waker now blocks on p.lock in cancel_timer() until the task has switched out
	}
	atomic::fetch_add(&timer_count, (usz)1);
	p.timers.push({ at, c });
	// A poller that scanned this heap before the push set polling first, so we see it and wake it.
	if (@atomic_load(polling) && at < @atomic_load(poll_until)) poll_wake();
	park(&p.lock, wait);
}

<*
 Cancels the timer of a task parked by park_timed() with a lock, before waking it. Called with that lock
 held. Returns false when the timer has fired already: it wakes the task, so the caller must not.

 shortcut: a linear search of the heap; fine for hundreds of timers per worker, an indexed heap beyond.
*>
fn bool cancel_timer(Coro* c) @private
{
	Proc* p = c.timer;
	if (!p) return true;
	p.lock.lock();
	defer p.lock.unlock();
	foreach (i, t : p.timers.heap)
	{
		if (t.c != c) continue;
		// Sift it to the root as if it were due first, then pop it. std's remove_at breaks the heap.
		for (sz j = i; j > 0; j = (j - 1) / 2) p.timers.heap.swap(j, (j - 1) / 2);
		(void)p.timers.pop();
		c.timer = null;
		atomic::fetch_sub(&timer_count, (usz)1);
		// A poller sleeping until this timer would keep run() waiting for nothing.
		if (@atomic_load(polling) && t.at <= @atomic_load(poll_until)) poll_wake();
		return true;
	}
	return false;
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
}

<*
 Closes fd and drops the poller's state for it. Tasks still waiting on it wake up, and their read() or
 write() fails. Use it for every fd given to nonblock(), listen(), accept() or connect().
*>
fn void? close(Fd fd)
{
	sched_lock.lock();
	defer sched_lock.unlock();
	// Closed under the lock: a woken waiter's retry can't reach wait_fd() before the fd is gone.
	if (fd >= 0 && fd < descs.len && descs[fd].registered) poll_forget(fd);
	CInt err = libc::close(fd);
	if (fd >= 0 && fd < descs.len)
	{
		PollDesc* d = &descs[fd];
		foreach (w : (Coro*[]) { d.reader, d.writer })
		{
			if (!w) continue;
			wake(w);
			io_waiting--;
			notify();
		}
		// notify() skips the poller while a worker is idle, but the poller may now wait on nothing.
		if (polling) poll_wake();
		*d = { };
	}
	if (err) return io::UNKNOWN_ERROR~;
}

// Starts watching fd, forgetting stale edges left by an earlier fd with the same number.
// Waiters stay: coro::close() clears them, so a live waiter means fd is still the same one.
// Called with sched_lock held.
fn void? register(Fd fd) @private
{
	if (poll_register(fd)) return io::UNKNOWN_ERROR~;
	PollDesc* d = desc(fd);
	*d = { .reader = d.reader, .writer = d.writer, .registered = true };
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
		if (n >= 0) return n;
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
	park(&sched_lock, FD);
}

// Handles one poller event: wakes the waiter, or remembers the edge for the next wait.
// Called with sched_lock held.
fn void fd_ready(Fd fd, bool write) @private
{
	if (fd >= descs.len) return;
	PollDesc* d = &descs[fd];
	Coro** waiter = write ? &d.writer : &d.reader;
	if (!*waiter)
	{
		*(write ? &d.can_write : &d.can_read) = true;
		return;
	}
	wake(*waiter);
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
	foreach (&p : procs)
	{
		p.lock.lock();
		if (try t = p.timers.first()) at = min(at, t.at);
		p.lock.unlock();
	}
	return at;
}

// Queues every task whose timer has expired, from all workers' heaps, on this worker.
// Called with sched_lock held, so only one worker fires at a time.
fn void fire_timers() @private
{
	if (!@atomic_load(timer_count)) return;
	Clock now = clock::now();
	Queue due;
	foreach (&p : procs)
	{
		p.lock.lock();
		while (try t = p.timers.first())
		{
			if (t.at > now) break;
			(void)p.timers.pop();
			due.push(t.c);
		}
		p.lock.unlock();
	}
	if (!due.len) return;
	atomic::fetch_sub(&timer_count, (usz)due.len);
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
