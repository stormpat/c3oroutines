<*
 Go-style tasks on top of Coro: spawn() queues a task, run() drives every task to completion
 on a pool of worker threads. A task gives up its turn with coro::yield() and goes to the back
 of the queue; it may continue on a different worker.

 shortcut: one shared run queue behind one lock; per-worker queues with work stealing scale better.
*>
module coro;
import std::thread, std::os;

struct Queue
{
	Coro* head;
	Coro* tail;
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
}

fn Coro* Queue.pop(&self)
{
	Coro* c = self.head;
	if (!c) return null;
	self.head = c.next;
	if (!self.head) self.tail = null;
	return c;
}

faultdef DEADLOCK, CHANNEL_CLOSED;

// Guarded by sched_lock. Lock order: a channel's lock first, then sched_lock.
Mutex sched_lock @private;
ConditionVariable work_ready @private;
Queue run_queue @private;
usz parked_count @private;
usz running_count @private; // tasks a worker has popped and not yet put back
bool stopping @private;
bool deadlocked @private;

// Tasks are freed on whichever worker finishes them, so they can't use the per-thread `mem`.
// The cost: the test runner's leak tracker no longer sees task structs.
macro Allocator task_heap() @private => &allocators::LIBC_ALLOCATOR;

fn void init_sched() @init @private
{
	sched_lock.init()!!;
	work_ready.init()!!;
}

<*
 Takes the current task off the run queue until someone calls ready() on it.
 The caller holds lock (the channel's); the worker unlocks it only after the task has switched out,
 so another thread can't ready() and resume the task while it is still on this stack.

 @require current() != null : "park() called outside a task"
*>
fn void park(Mutex* lock)
{
	Coro* c = current();
	c.parked = true;
	c.park_lock = lock;
	sched_lock.lock();
	parked_count++;
	sched_lock.unlock();
	yield();
}

<*
 Puts a parked task back on the run queue.

 @require c.parked : "ready() on a task that isn't parked"
*>
fn void ready(Coro* c)
{
	sched_lock.lock();
	c.parked = false;
	parked_count--;
	run_queue.push(c);
	work_ready.signal();
	sched_lock.unlock();
}

<*
 Starts func(arg) as a new task. Spawned before run(), it starts when run() does.
*>
fn void? spawn(CoroFn func, void* arg, sz stack_size = DEFAULT_STACK_SIZE)
{
	Coro* c = alloc::new(task_heap(), Coro);
	if (catch err = c.init(func, arg, stack_size))
	{
		alloc::free(task_heap(), c);
		return err~;
	}
	sched_lock.lock();
	run_queue.push(c);
	work_ready.signal();
	sched_lock.unlock();
}

<*
 Runs tasks on `workers` threads (0 = one per CPU, the calling thread is one of them) until none
 are left, freeing each task as it finishes.
 Returns DEADLOCK when every remaining task is parked, like Go's "all goroutines are asleep".
 The tasks stay parked: wake one (say, close its channel) and call run() again.

 @require current() == null : "run() called from inside a coroutine"
*>
fn void? run(int workers = 0)
{
	if (workers <= 0) workers = os::num_cpu();
	stopping = false;
	deadlocked = false;
	Thread[] threads = mem::new_array(Thread, (sz)workers - 1);
	defer mem::free(threads.ptr);
	// If the OS refuses a thread, run with the ones we got.
	sz started;
	for (; started < threads.len; started++)
	{
		if (catch threads[started].create(&worker, null)) break;
	}
	worker(null);
	foreach (t : threads[:started]) (void)t.join();
	if (deadlocked) return DEADLOCK~;
}

fn int worker(void* arg) @private
{
	sched_lock.lock();
	while (true)
	{
		Coro* c = run_queue.pop();
		if (!c)
		{
			if (stopping) break;
			if (running_count)
			{
				work_ready.wait(&sched_lock);
				continue;
			}
			// Nothing queued and nothing running: all done, or everyone is parked.
			deadlocked = parked_count > 0;
			stopping = true;
			work_ready.broadcast();
			break;
		}
		running_count++;
		sched_lock.unlock();

		c.resume();
		bool done = c.done;
		Mutex* lock = c.park_lock;
		if (lock)
		{
			c.park_lock = null;
			lock.unlock(); // from here on c belongs to whoever readies it
		}
		if (done)
		{
			c.free();
			alloc::free(task_heap(), c);
		}

		sched_lock.lock();
		running_count--;
		if (!lock && !done) run_queue.push(c);
	}
	sched_lock.unlock();
	return 0;
}
