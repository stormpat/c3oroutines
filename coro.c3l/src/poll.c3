<*
 Timers and fd readiness. sleep_ms(), read() and write() park the task instead of blocking its worker.
 A worker with nothing to run becomes the poller: it waits in kqueue for the nearest timer or a ready
 fd, like Go's netpoller. Only one worker polls at a time.

 Each fd is registered once, edge-triggered, like Go: no syscall per wait beyond the read or write itself.

 Close such fds with coro::close(): kqueue drops a closed fd silently, so after a plain close() a new fd
 with the same number could look registered and its waiters would never wake.

 shortcut: one waiting task per fd and direction; a second waiter replaces the first.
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
PriorityQueue{Timer} timers @private;
PollDesc[] descs @private; // indexed by fd, grown on demand
usz io_waiting @private;
bool polling @private; // a worker is inside poll_wait
Clock poll_until @private; // when that poll_wait times out

<*
 Parks the current task for at least ms milliseconds. Outside a task it sleeps the thread.
*>
fn void sleep_ms(long ms)
{
	Coro* c = current();
	if (!c)
	{
		thread::sleep_ms(ms);
		return;
	}
	Clock at = clock::now() + time::ms(ms);
	sched_lock.lock();
	timers.push({ at, c });
	if (polling && at < poll_until) poll_wake();
	park_locked(c);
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
	CInt err = libc::close(fd);
	if (fd < descs.len)
	{
		PollDesc* d = &descs[fd];
		foreach (w : (Coro*[]) { d.reader, d.writer })
		{
			if (!w) continue;
			wake(w);
			io_waiting--;
			notify();
		}
		*d = { };
	}
	if (err) return io::UNKNOWN_ERROR~;
}

// Starts watching fd, forgetting any state left by an earlier fd with the same number.
// Called with sched_lock held.
fn void? register(Fd fd) @private
{
	if (poll_register(fd)) return io::UNKNOWN_ERROR~;
	*desc(fd) = { .registered = true };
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
	Coro* c = current();
	if (!c) return io::WOULD_BLOCK~;
	sched_lock.lock();
	// An fd made non-blocking by someone else: kqueue reports its current state when it is added.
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
	*(write ? &d.writer : &d.reader) = c;
	io_waiting++;
	park_locked(c);
}

// Handles one kqueue event: wakes the waiter, or remembers the edge for the next wait.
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
	Clock now = clock::now();
	long timeout = block ? -1 : 0;
	if (block && timers.len()) timeout = max(0, (long)timers.first()!!.at - (long)now);
	polling = true;
	poll_until = timeout < 0 ? clock::FAR_FUTURE : (Clock)((long)now + timeout);
	sched_lock.unlock();

	CInt[64] events;
	CInt n = poll_wait(&events, events.len, timeout);
	if (n < 0) abort("kevent failed");

	sched_lock.lock();
	polling = false;
	foreach (ev : events[:n]) fd_ready(ev / 2, ev % 2 == 1);
	fire_timers();
	// Also rouses workers that went idle while we polled; one of them may need to poll next.
	if (@atomic_load(idle)) work_ready.broadcast();
}

// Queues every task whose timer has expired. Called with sched_lock held.
fn usz fire_timers() @private
{
	if (!timers.len()) return 0;
	Clock now = clock::now();
	usz n;
	while (try t = timers.first())
	{
		if (t.at > now) break;
		(void)timers.pop();
		wake(t.c);
		n++;
	}
	return n;
}

fn void wake(Coro* c) @private
{
	c.parked = false;
	atomic::fetch_sub(&parked_count, (usz)1);
	run_queue.push(c);
}
