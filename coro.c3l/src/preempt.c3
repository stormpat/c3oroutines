<*
 Preemption at check points. A watchdog thread looks at every worker each WATCH_MS; a worker found
 running the same task PREEMPT_LOOKS times in a row gets its preempt flag set, and that task yields at
 its next check().
 The library calls check() where an operation returns without parking; a task that computes in a loop
 calls it itself. Tasks are never stopped by force: a task stopped inside malloc() or holding a
 lock would deadlock its thread.

 While no worker runs a task the watchdog doubles its sleep up to IDLE_WATCH_MS, like Go's sysmon, so an
 idle program wakes it 10 times a second. The cost: a task that starts computing after a quiet spell can
 run up to IDLE_WATCH_MS + PREEMPT_LOOKS * WATCH_MS before it is asked to yield.
*>
module coro;
import std::thread, std::time;

const WATCH_MS @private = 5;
const IDLE_WATCH_MS @private = 100;
// Looks in a row. The first look at a resumed task only notes it, so a slice is PREEMPT_LOOKS + 1 looks:
// about 20 ms, as each wait of WATCH_MS oversleeps by about 2 ms on macOS and Linux.
const PREEMPT_LOOKS @private = 2;

Mutex watch_lock @private;
ConditionVariable watch_wake @private;
bool watch_stop @private;

fn void init_watchdog() @init @private
{
	watch_lock.init()!!;
	watch_wake.init()!!;
}

<*
 Yields if this task has run for about 20 ms without parking, so the other tasks on its worker get a
 turn. Call it in loops that compute for long without parking. Cheap when there is nothing to do: one
 load. Outside a task it does nothing.
*>
fn void check()
{
	Proc* p = proc();
	if (!p || !@atomic_load(p.preempt, RELAXED)) return;
	if (!in_task()) return;
	yield();
}

// Starts the watchdog for this run(); false if the OS refused the thread: then tasks are never asked to yield.
fn bool start_watchdog(Thread* t) @private
{
	watch_stop = false;
	return @ok(t.create(&watchdog, null));
}

fn void stop_watchdog(Thread t) @private
{
	watch_lock.lock();
	watch_stop = true;
	watch_wake.signal();
	watch_lock.unlock();
	(void)t.join();
}

fn int watchdog(void* arg) @private
{
	watch_lock.lock();
	defer watch_lock.unlock();
	foreach (&p : procs) p.seen = @atomic_load(p.ticks, RELAXED);
	long ms = WATCH_MS;
	while (!watch_stop)
	{
		(void)watch_wake.wait_timeout(&watch_lock, time::ms(ms));
		bool busy;
		foreach (&p : procs) busy |= look(p);
		ms = busy ? WATCH_MS : min(ms * 2, IDLE_WATCH_MS);
	}
	return 0;
}

// Returns whether p is running a task.
fn bool look(Proc* p) @private
{
	uint ticks = @atomic_load(p.ticks, RELAXED);
	if (ticks % 2 == 0) return false;
	if (ticks != p.seen)
	{
		p.seen = ticks;
		p.same = 0;
		return true;
	}
	if (++p.same == PREEMPT_LOOKS) @atomic_store(p.preempt, true, RELAXED);
	return true;
}
