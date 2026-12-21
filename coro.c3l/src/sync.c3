<*
 Task-aware Lock (Go's sync.Mutex) and WaitGroup: a task that has to wait parks instead of blocking its
 worker, so a Lock may be held across a park (sleep_ms, read, a channel op) and unlocked on another worker.
 Outside a task they work only while they don't have to wait: waiting there aborts, like Chan.
*>
module coro;
import std::thread;

struct Lock
{
	Mutex guard;
	bool locked;
	Queue waiters;
}

fn void? Lock.init(&self)
{
	*self = { };
	self.guard.init()!;
}

fn void Lock.destroy(&self) => self.guard.destroy();

<*
 Locks, parking while another task holds the lock. Not reentrant: locking it twice in one task parks
 that task for good, and run() returns DEADLOCK.
*>
fn void Lock.lock(&self)
{
	check(); // before taking it: a task that yields holding it would keep its waiters parked
	self.guard.lock();
	if (!self.locked)
	{
		self.locked = true;
		self.guard.unlock();
		return;
	}
	if (!in_task()) abort("Lock.lock would block outside a task");
	self.waiters.push(current());
	park(&self.guard, LOCK); // unlock() hands the lock over: it stays locked for us
}

<*
 Unlocks, handing the lock to the longest-waiting task. Any task may unlock, not only the one that locked.
*>
fn void Lock.unlock(&self)
{
	self.guard.lock();
	defer self.guard.unlock();
	if (!self.locked) abort("unlock of unlocked Lock");
	Coro* c = self.waiters.pop();
	if (c)
	{
		ready(c);
		return;
	}
	self.locked = false;
}

<*
 Counts outstanding work: add() before starting it, done() when it finishes, wait() until the count is 0.
*>
struct WaitGroup
{
	Mutex guard;
	long count;
	Queue waiters;
}

fn void? WaitGroup.init(&self)
{
	*self = { };
	self.guard.init()!;
}

fn void WaitGroup.destroy(&self) => self.guard.destroy();

fn void WaitGroup.add(&self, long n = 1)
{
	self.guard.lock();
	defer self.guard.unlock();
	self.count += n;
	if (self.count < 0) abort("WaitGroup count below zero");
	if (self.count) return;
	for (Coro* c = self.waiters.pop(); c; c = self.waiters.pop()) ready(c);
}

fn void WaitGroup.done(&self) => self.add(-1);

// Parks until the count is 0.
fn void WaitGroup.wait(&self)
{
	check(); // a count already at 0 returns without parking
	self.guard.lock();
	if (!self.count)
	{
		self.guard.unlock();
		return;
	}
	if (!in_task()) abort("WaitGroup.wait would block outside a task");
	self.waiters.push(current());
	park(&self.guard, WAIT_GROUP);
}
