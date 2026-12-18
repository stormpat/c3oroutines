<*
 Go-style tasks on top of Coro: spawn() queues a task, run() drives every task to completion.
 A task gives up its turn with coro::yield() and goes to the back of the queue.

 shortcut: one run queue on the thread that calls run(); becomes per-worker queues with worker threads.
*>
module coro;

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

Queue run_queue @private;
usz parked_count @private;

<*
 Takes the current task off the run queue until someone calls ready() on it.

 @require current() != null : "park() called outside a task"
*>
fn void park()
{
	Coro* c = current();
	c.parked = true;
	parked_count++;
	yield();
}

<*
 Puts a parked task back on the run queue.

 @require c.parked : "ready() on a task that isn't parked"
*>
fn void ready(Coro* c)
{
	c.parked = false;
	parked_count--;
	run_queue.push(c);
}

<*
 Starts func(arg) as a new task. It first runs on run()'s next turn, also when spawned from inside a task.
*>
fn void? spawn(CoroFn func, void* arg, sz stack_size = DEFAULT_STACK_SIZE)
{
	Coro* c = mem::new(Coro);
	if (catch err = c.init(func, arg, stack_size))
	{
		mem::free(c);
		return err~;
	}
	run_queue.push(c);
}

<*
 Runs tasks round robin until none are left, freeing each one as it finishes.
 Returns DEADLOCK when every remaining task is parked, like Go's "all goroutines are asleep".
 The tasks stay parked: wake one (say, close its channel) and call run() again.

 @require current() == null : "run() called from inside a coroutine"
*>
fn void? run()
{
	while (true)
	{
		Coro* c = run_queue.pop();
		if (!c && parked_count) return DEADLOCK~;
		if (!c) return;
		c.resume();
		if (c.parked) continue;
		if (!c.done)
		{
			run_queue.push(c);
			continue;
		}
		c.free();
		mem::free(c);
	}
}
