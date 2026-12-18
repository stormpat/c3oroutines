<*
 Timers and fd readiness. sleep_ms(), read() and write() park the task instead of blocking its worker.
 A worker with nothing to run becomes the poller: it waits in kqueue for the nearest timer or a ready
 fd, like Go's netpoller. Only one worker polls at a time.

 shortcut: one waiting task per fd and direction; a second waiter replaces the first's kqueue event.
 shortcut: a task waiting on an fd that gets closed is never woken.
*>
module coro;
import std::time, std::thread, std::io, std::atomic, std::collections::priorityqueue, libc;

struct Timer
{
	Clock at;
	Coro* c;
}

fn bool Timer.less(self, Timer other) => self.at < other.at;

extern fn CInt poll_init() @cname("coro_poll_init") @private;
extern fn CInt poll_add(Fd fd, CInt write, void* task) @cname("coro_poll_add") @private;
extern fn CInt poll_wait(void** out, CInt max, long timeout_ns) @cname("coro_poll_wait") @private;
extern fn void poll_wake() @cname("coro_poll_wake") @private;
extern fn CInt set_nonblock(Fd fd) @cname("coro_nonblock") @private;

// Guarded by sched_lock, like the run queue.
PriorityQueue{Timer} timers @private;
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
 Makes fd non-blocking, so read() and write() on it park the task instead of the worker.
*>
fn void? nonblock(Fd fd)
{
	if (set_nonblock(fd)) return io::UNKNOWN_ERROR~;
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
	if (poll_add(fd, (CInt)write, c))
	{
		sched_lock.unlock();
		return io::UNKNOWN_ERROR~;
	}
	io_waiting++;
	park_locked(c);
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

	void*[64] woken;
	CInt n = poll_wait(&woken, woken.len, timeout);
	if (n < 0) abort("kevent failed");

	sched_lock.lock();
	polling = false;
	io_waiting -= (usz)n;
	foreach (c : woken[:n]) wake(c);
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
