<*
 blocking() runs a call that can't be polled (file I/O, std sleep, DNS, a blocking libc call) on a pool
 thread while the task is parked, so the call doesn't hold a worker.
 Pool threads start on demand, up to MAX_POOL_THREADS, and then live until the process exits.

 shortcut: Go instead hands the worker's place to a fresh thread when a syscall blocks, with no call
 site marking needed; that needs a monitor thread that notices blocked workers.
*>
module coro;
import std::thread;

const int MAX_POOL_THREADS @private = 1024; // idle ones cost little: their stacks and temp pools are mostly untouched

struct Job @private
{
	CoroFn func;
	void* arg;
}

Mutex pool_lock @private;
ConditionVariable job_ready @private;
Queue jobs @private; // parked tasks whose Job (in xfer) waits for a pool thread
int job_count @private;
int pool_threads @private;
Thread[MAX_POOL_THREADS] pool_handles @private;
int pool_idle @private; // includes threads already signalled but not yet awake

fn void init_pool() @init @private
{
	pool_lock.init()!!;
	job_ready.init()!!;
}

<*
 Runs func(arg) on a pool thread and returns when it is done. The task is parked meanwhile.
 func runs on a plain thread, not in a task: it must not use channels or yield.
 Outside a task, or if no pool thread can be started, func runs right here.
*>
fn void blocking(CoroFn func, void* arg)
{
	if (!in_task())
	{
		func(arg);
		return;
	}
	Coro* c = current();
	pool_lock.lock();
	// Each idle thread takes one queued job; start another only when the queue outnumbers them.
	if (job_count >= pool_idle && pool_threads < MAX_POOL_THREADS)
	{
		// Not a local: the new thread reads its handle after create() returns, maybe after this frame is gone.
		Thread* t = &pool_handles[pool_threads];
		if (try t.create(&pool_thread, null))
		{
			t.detach();
			pool_threads++;
		}
	}
	if (!pool_threads)
	{
		pool_lock.unlock();
		func(arg);
		return;
	}
	Job job = { func, arg };
	c.xfer = &job;
	// Counted before parking, so a worker never sees this task as deadlocked.
	sched_lock.lock();
	offloaded++;
	sched_lock.unlock();
	jobs.push(c);
	job_count++;
	job_ready.signal();
	park(&pool_lock, BLOCKING); // the worker releases pool_lock
}

// New threads get no temp allocator by default; std calls such as tcp::connect need one.
fn int pool_thread(void* arg) @private
{
	@pool_init(task_heap(), TEMP_POOL_SIZE)
	{
		pool_worker();
	};
	return 0;
}

fn void pool_worker() @private
{
	pool_lock.lock();
	while (true)
	{
		Coro* c = jobs.pop();
		if (!c)
		{
			pool_idle++;
			job_ready.wait(&pool_lock);
			pool_idle--;
			continue;
		}
		job_count--;
		pool_lock.unlock();
		Job* job = c.xfer;
		@pool()
		{
			job.func(job.arg);
		}; // each job's temp allocations end with it
		sched_lock.lock();
		offloaded--;
		wake(c);
		notify();
		sched_lock.unlock();
		pool_lock.lock();
	}
}
