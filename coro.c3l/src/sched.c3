<*
 Go-style tasks on top of Coro: spawn() queues a task, run() drives every task to completion
 on a pool of worker threads. A task gives up its turn with coro::yield() and goes to the back
 of the queue; it may continue on a different worker.

 Each worker has its own queue: tasks spawned or readied by a task go to that worker's queue, and an
 idle worker steals half of a busy one's. Tasks made runnable outside a worker go to a shared queue.

 Never hold a std Mutex across anything that parks (sleep_ms, read, write, blocking, a channel op):
 the task may resume on another thread, and other tasks block their worker waiting for it.
 Use coro::Lock instead: it parks the task.
*>
module coro;
import std::io, std::thread, std::os, std::atomic, std::time, std::collections::priorityqueue, std::core::sanitizer::tsan;

struct Queue @private
{
	Coro* head;
	Coro* tail;
	sz len;
}

fn void Queue.push(&self, Coro* c)
{
	c.next = null;
	if (self.tail)
	{
		self.tail.next = c;
	}
	else
	{
		self.head = c;
	}
	self.tail = c;
	self.len++;
}

fn Coro* Queue.pop(&self)
{
	Coro* c = self.head;
	if (!c) return null;
	self.head = c.next;
	if (!self.head) self.tail = null;
	self.len--;
	return c;
}

faultdef DEADLOCK, CHANNEL_CLOSED, TIMEOUT;

// What a parked task waits in. Only the last five can be left when run() finds a deadlock.
enum Wait : char (String what) @private
{
	SLEEP { "sleep_ms" },
	FD { "read/write" },
	BLOCKING { "blocking" },
	CHAN_SEND { "Chan.send" },
	CHAN_RECV { "Chan.recv" },
	LOCK { "Lock.lock" },
	WAIT_GROUP { "WaitGroup.wait" },
	SELECT { "select" },
}

// A worker's own run queue. Only its owner pushes; idle workers steal from the queue, never from next.
// shortcut: a mutex per queue; Go uses a lock-free ring buffer.
// shortcut: next is never stolen, so it waits until the current task yields; Go lets a thief take it
// after a few microseconds. Matters only for tasks that compute for long without yielding.
struct Proc @private
{
	Mutex lock; // guards queue, next and timers
	Queue queue;
	Coro* next; // a task readied by the running one: runs right after it, on this core
	PriorityQueue{Timer} timers; // sleep_ms() and recv timeouts of tasks on this worker
	Clock first; // atomic: when the earliest timer is due, FAR_FUTURE for none; read without the lock
	// Owner only, no lock: free default-size stacks; see Coro.free().
	VirtualMemory[LOCAL_STACKS] stacks;
	int stack_count;
	uint ticks; // atomic, written by the owner only: bumped before and after each resume, so odd while a task runs
	bool preempt; // atomic: the watchdog asks the running task to yield at its next check()
	uint seen; // watchdog only: ticks at its last look
	int same; // watchdog only: looks in a row that found the same task running
}

fn void Proc.push(&self, Coro* c)
{
	self.lock.lock();
	self.queue.push(c);
	self.lock.unlock();
}

// Makes c the next task; returns true when that bumped an earlier one onto the queue.
fn bool Proc.push_next(&self, Coro* c)
{
	self.lock.lock();
	defer self.lock.unlock();
	Coro* old = self.next;
	self.next = c;
	if (old) self.queue.push(old);
	return old != null;
}

fn Coro* Proc.pop(&self)
{
	self.lock.lock();
	defer self.lock.unlock();
	Coro* c = self.next;
	if (!c) return self.queue.pop();
	self.next = null;
	return c;
}

fn Coro* Proc.pop_queue(&self)
{
	self.lock.lock();
	defer self.lock.unlock();
	return self.queue.pop();
}

// Guarded by sched_lock. Lock order: a channel's lock, then sched_lock, then a worker's queue lock.
Mutex sched_lock @private;
ConditionVariable work_ready @private;
Queue run_queue @private; // shared: tasks made runnable outside a worker
Proc[] procs @private;
usz active @private; // workers not idle; only they push to their own queue
usz offloaded @private; // parked tasks whose blocking() call runs on a pool thread
bool stopping @private;
bool deadlocked @private;
bool running @private; // inside run(); a second run() (say from a blocking() job) would hang
// Atomic: claim() reads it from plain threads too. Odd while run()'s workers exist, bumped again on the way
// out, so a gate saved in an earlier run(), or read outside one, never matches: it points into freed procs.
uint runs @private;
// Atomic: changed without sched_lock.
usz[Wait::len] parked @private; // parked tasks by what they wait in
usz idle @private; // workers waiting on work_ready
bool waking @private; // a worker was signalled and hasn't left its wait yet

tlocal Proc* tls_proc @private;

// @noinline for the same reason as current(): a task may resume on another worker.
fn Proc* proc() @noinline @private => tls_proc;
fn void set_proc(Proc* p) @noinline @private => tls_proc = p;

// Tasks are freed on whichever worker finishes them, so they can't use the per-thread `mem`.
// The cost: the test runner's leak tracker no longer sees task structs.
macro Allocator task_heap() @private => &allocators::LIBC_ALLOCATOR;

const sz TEMP_POOL_SIZE @private = 256 * 1024; // std's default for the main thread

fn void init_sched() @init @private
{
	sched_lock.init()!!;
	work_ready.init()!!;
	if (poll_init()) abort("poller init failed");
	(void)fault_init(); // without it an overflow still crashes, just with no message
	(void)alt_stack_on(); // for the main thread's raw Coros, outside run()
}

extern fn CInt fault_init() @cname("coro_fault_init") @private;
extern fn CInt alt_stack_on() @cname("coro_alt_stack_on") @private;
extern fn void alt_stack_off() @cname("coro_alt_stack_off") @private;

// Wakes a worker for a task on the shared queue. Called with sched_lock held.
fn void notify() @private
{
	work_ready.signal();
	if (polling && !@atomic_load(idle)) poll_wake();
}

<*
 Makes c runnable: on this worker's own queue when called from a worker (a task spawning or readying
 another), else on the shared queue. With next, c runs right after the current task, and no idle worker
 is woken for it: a channel handoff then stays on one core instead of bouncing between two.
*>
fn void enqueue(Coro* c, bool next = false) @private
{
	Proc* p = proc();
	if (!p)
	{
		sched_lock.lock();
		run_queue.push(c);
		notify();
		sched_lock.unlock();
		return;
	}
	if (next)
	{
		if (!p.push_next(c)) return;
	}
	else
	{
		p.push(c);
	}
	// Pairs with the fence in find_work(): either we see the idle worker, or it sees this task.
	thread::fence(SEQ_CONSISTENT);
	if (!@atomic_load(idle))
	{
		// No idle worker to steal it, but the poller may sit in kevent/epoll_wait with nothing to do.
		if (@atomic_load(polling)) poll_wake();
		return;
	}
	// One wake-up at a time: the woken worker steals this task, or wakes the next worker once it
	// finds work (see find_work). Go keeps a spinning worker for the same reason.
	if (@atomic_load(waking) || mem::compare_exchange(&waking, false, true)) return;
	sched_lock.lock();
	wake_one();
	sched_lock.unlock();
}

// Signals one idle worker for the waking flag the caller just set. Called with sched_lock held.
fn void wake_one() @private
{
	// idle only changes under sched_lock, so a worker counted here waits, or is about to clear waking.
	if (@atomic_load(idle))
	{
		work_ready.signal();
		return;
	}
	@atomic_store(waking, false);
}

// A worker found work by stealing or from the shared queue: more may be waiting, so wake the next.
// Called with sched_lock held.
fn void wake_next() @private
{
	if (!@atomic_load(idle) || @atomic_load(waking) || mem::compare_exchange(&waking, false, true)) return;
	wake_one();
}

// True in a task a worker resumed, the only place park() works: not outside run(), not on a pool
// thread, not in a raw Coro, which would park by yielding to whoever resumed it.
fn bool in_task() @private => proc() && current() && !current().prev;

<*
 Takes the current task off the run queue until someone calls ready() on it.
 The caller holds lock (the channel's, or sched_lock for an fd); the worker unlocks it only after the
 task has switched out, so another thread can't ready() and resume the task while it is still on this stack.

 @require current() != null : "park() called outside a task"
*>
fn void park(Mutex* lock, Wait wait) @private
{
	Coro* c = current();
	c.parked = true;
	c.wait = wait;
	c.park_lock = lock;
	atomic::fetch_add(&parked[wait.ordinal], (usz)1);
	// ThreadSanitizer only takes an unlock from the fiber that locked: this task, not its worker.
	tsan::mutex_pre_unlock(lock, (MutexFlags)0);
	tsan::mutex_post_unlock(lock, (MutexFlags)0);
	yield();
}

fn void unpark(Coro* c) @private
{
	c.parked = false;
	atomic::fetch_sub(&parked[c.wait.ordinal], (usz)1);
}

<*
 Puts a parked task back on a run queue.

 @require c.parked : "ready() on a task that isn't parked"
*>
fn void ready(Coro* c) @private
{
	unpark(c);
	enqueue(c, next: true);
}

<*
 Starts func(arg) as a new task, like spawn() but with a pointer arg and a stack size. Spawned before run(),
 it starts when run() does. arg must stay valid until the task is done with it: not a local of a function
 that returns first.

 The task runs on a stack of stack_size bytes (64 KB by default). Overflowing it prints "coro: task stack
 overflow" and kills the process with SIGBUS or SIGSEGV, unless a frame is bigger
 than the 64 KB guard and jumps it. std's formatting (io::printfn) alone needs about 40 KB.
 A stack_size of 0 or less fails with vm::INVALID_ARGS.
*>
fn void? spawn_ptr(CoroFn func, void* arg, sz stack_size = DEFAULT_STACK_SIZE)
{
	Coro* c = alloc::new(task_heap(), Coro);
	if (catch err = c.init(func, arg, stack_size))
	{
		alloc::free(task_heap(), c);
		return err~;
	}
	enqueue(c);
}

<*
 Runs tasks on `workers` threads (0 = one per CPU, the calling thread is one of them) until none
 are left, freeing each task as it finishes. Unlike Go there is no main task: run() returns only when
 every task has finished, so a task that loops forever keeps it running.
 Returns DEADLOCK when every remaining task is parked, like Go's "all goroutines are asleep", and prints
 what they wait in to stderr, say "coro: deadlock, every task is parked: 2 in Chan.recv, 1 in Lock.lock".
 The tasks stay parked: wake one (say, close its channel) and call run() again.
 Wake-ups that only a plain thread (not a task, not blocking()) would send don't count: run() reports
 DEADLOCK even if such a thread sends on a channel later.

 @require current() == null : "run() called from inside a coroutine"
*>
fn void? run(int workers = 0)
{
	if (mem::compare_exchange(&running, false, true)) abort("run() called while run() is running");
	defer @atomic_store(running, false);
	if (workers <= 0) workers = os::num_cpu();
	procs = mem::new_array(Proc, workers);
	defer
	{
		mem::free(procs.ptr);
		procs = { };
	}
	foreach (&p : procs)
	{
		p.lock.init()!;
		p.timers.init(task_heap());
		p.first = clock::FAR_FUTURE;
	}
	defer foreach (&p : procs)
	{
		p.lock.destroy();
		p.timers.free();
	}
	atomic::fetch_add(&runs, (uint)1);
	defer atomic::fetch_add(&runs, (uint)1); // before the locks are destroyed and procs freed
	Thread[] threads = mem::new_array(Thread, (sz)workers - 1);
	defer mem::free(threads.ptr);

	// Workers block on sched_lock until active is set.
	sched_lock.lock();
	stopping = false;
	deadlocked = false;
	// If the OS refuses a thread, run with the ones we got.
	sz started;
	for (; started < threads.len; started++)
	{
		if (catch threads[started].create(&worker_thread, &procs[started + 1])) break;
	}
	active = (usz)started + 1;
	sched_lock.unlock();
	Thread watch;
	bool watching = start_watchdog(&watch);

	worker(&procs[0]);
	foreach (t : threads[:started]) (void)t.join();
	if (watching) stop_watchdog(watch);
	drop_fd_timers();
	foreach (&p : procs) p.flush_stacks();
	trim_stacks();
	if (!deadlocked) return;
	// Go prints every blocked goroutine; this says at least what the tasks wait in.
	io::eprint("coro: deadlock, every task is parked");
	String sep = ": ";
	foreach (w : Wait::values)
	{
		usz n = parked[w.ordinal];
		if (!n) continue;
		io::eprintf("%s%d in %s", sep, n, w.what);
		sep = ", ";
	}
	io::eprintn();
	return DEADLOCK~;
}

// Gives the new thread a temp allocator like the main thread's. Tasks may still not yield inside @pool.
fn int worker_thread(void* arg) @private
{
	@pool_init(task_heap(), TEMP_POOL_SIZE)
	{
		worker(arg);
	};
	return 0;
}

fn int worker(void* arg) @private
{
	Proc* me = arg;
	set_proc(me);
	defer set_proc(null);
	// The fault handler's stack: an overflowing task's own is full.
	bool own_alt = alt_stack_on() != 0;
	defer if (own_alt) alt_stack_off();
	int ticks;
	while (true)
	{
		Coro* c;
		// The last task ran a whole slice, so timers and fds may be overdue: 61 slices would be ~1.3 s.
		bool hot = @atomic_load(me.preempt, RELAXED);
		// Every 61 rounds look at the shared queue, timers and fds, then this worker's queue, so neither
		// a busy worker nor a pair of tasks readying each other through next can starve them.
		if (++ticks % 61 == 0) c = check_shared() ?: me.pop_queue();
		if (!c && hot) c = check_shared(); // falls through to pop(), so next still runs
		if (!c) c = me.pop();
		if (!c) c = find_work(me);
		if (!c) return 0;

		@atomic_store(me.preempt, false, RELAXED);
		@atomic_store(me.ticks, me.ticks + 1, RELAXED);
		c.resume();
		@atomic_store(me.ticks, me.ticks + 1, RELAXED);
		bool done = c.done;
		Mutex* lock = c.park_lock;
		if (lock)
		{
			c.park_lock = null;
			// park() told ThreadSanitizer the task let go of lock; this worker takes it over to unlock it.
			tsan::mutex_pre_lock(lock, (MutexFlags)0);
			tsan::mutex_post_lock(lock, (MutexFlags)0, 0);
			lock.unlock(); // from here on c belongs to whoever readies it
		}
		if (done)
		{
			c.free();
			alloc::free(task_heap(), c);
		}
		if (!lock && !done) me.push(c);
	}
}

fn Coro* check_shared() @private
{
	// Whoever holds sched_lock is firing timers, polling or taking from the shared queue anyway.
	if (!sched_lock.try_lock()) return null;
	defer sched_lock.unlock();
	fire_timers();
	if (io_waiting && !polling) poll(false);
	Coro* c = run_queue.pop();
	if (run_queue.head && @atomic_load(idle)) work_ready.signal();
	return c;
}

<*
 Finds work for a worker whose own queue is empty: the shared queue, then stealing, then waiting on
 timers, fds or other workers. Returns null once everything is done or deadlocked.
*>
fn Coro* find_work(Proc* me) @private
{
	sched_lock.lock();
	defer sched_lock.unlock();
	while (true)
	{
		fire_timers();
		Coro* c = me.pop_queue();
		if (c) return c;
		c = run_queue.pop();
		if (c)
		{
			// Take our share of the rest too, so tasks that yield don't run ahead of the shared queue.
			for (sz n = run_queue.len / procs.len; n > 0; n--) me.push(run_queue.pop());
			wake_next();
			return c;
		}
		c = steal(me);
		if (c)
		{
			wake_next();
			return c;
		}
		if (stopping) return null;
		active--;
		if (!polling && (@atomic_load(timer_count) > @atomic_load(fd_timers) || io_waiting))
		{
			poll(true);
			active++;
			continue;
		}
		if (!active && !polling && !offloaded)
		{
			// Every worker is idle and nothing waits on a timer, fd or pool thread: all done, or deadlocked.
			usz n;
			foreach (&count : parked) n += @atomic_load(*count);
			deadlocked = n > 0;
			stopping = true;
			work_ready.broadcast();
			return null;
		}
		atomic::fetch_add(&idle, (usz)1);
		thread::fence(SEQ_CONSISTENT);
		c = steal(me); // a worker may have queued a task after our first look; see enqueue()
		if (!c)
		{
			work_ready.wait(&sched_lock);
			@atomic_store(waking, false);
		}
		atomic::fetch_sub(&idle, (usz)1);
		active++;
		if (c) return c;
	}
}

// Takes half of another worker's queue: returns one task and queues the rest on me.
// Called with sched_lock held.
fn Coro* steal(Proc* me) @private
{
	foreach (&victim : procs)
	{
		if (victim == me) continue;
		Queue got;
		victim.lock.lock();
		for (sz n = (victim.queue.len + 1) / 2; n > 0; n--) got.push(victim.queue.pop());
		victim.lock.unlock();
		Coro* c = got.pop();
		if (!c) continue;
		for (Coro* rest = got.pop(); rest; rest = got.pop()) me.push(rest);
		return c;
	}
	return null;
}
