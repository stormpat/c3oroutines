<*
 Go-style channel. Capacity 0 is unbuffered: send waits until a receiver takes the value.
 recv() returns coro::CHANNEL_CLOSED once the channel is closed and drained.
 recv_timeout() returns coro::TIMEOUT when nothing arrives in time.
 Safe to use from tasks on any worker thread.

 shortcut: one wait slot per task (Coro.xfer); select needs a separate waiter per channel.
*>
module coro::chan <Type>;
import coro @public, std::thread; // @public: park, ready and Queue are private to coro

struct Chan
{
	Mutex lock;
	Type[] buf;
	sz head;
	sz len;
	Queue senders;
	Queue receivers;
	bool closed;
}

fn void? Chan.init(&self, sz capacity = 0)
{
	*self = { };
	self.lock.init()!;
	self.receivers.waits = true;
	if (capacity) self.buf = mem::new_array(Type, capacity);
}

fn void Chan.free(&self)
{
	self.lock.destroy();
	mem::free(self.buf.ptr);
}

<*
 Sends value. Parks while there is no waiting receiver and no buffer space.
*>
fn void Chan.send(&self, Type value)
{
	self.lock.lock();
	if (self.closed) abort("send on closed channel");
	Coro* r = self.pop_receiver();
	if (r)
	{
		*(Type*)r.xfer = value;
		r.xfer_ok = true;
		coro::ready(r);
		self.lock.unlock();
		return;
	}
	if (self.len < self.buf.len)
	{
		self.buf[(self.head + self.len) % self.buf.len] = value;
		self.len++;
		self.lock.unlock();
		return;
	}
	if (!coro::in_task()) abort("Chan.send would block outside a task");
	Coro* me = coro::current();
	me.xfer = &value;
	me.xfer_ok = false;
	self.senders.push(me);
	coro::park(&self.lock, CHAN_SEND); // the worker releases the lock
	if (!me.xfer_ok) abort("send on closed channel");
}

<*
 Receives a value. Parks while the channel is empty and open.
 Fails with CHANNEL_CLOSED once closed and drained: to wait for a close, use `(void)ch.recv()`, not `!!`.
*>
fn Type? Chan.recv(&self) => self.recv_timeout(-1);

<*
 Like recv(), but fails with TIMEOUT when nothing arrives within ms milliseconds. ms < 0 waits forever.
*>
fn Type? Chan.recv_timeout(&self, long ms)
{
	self.lock.lock();
	if (self.len)
	{
		Type value = self.buf[self.head];
		self.head = (self.head + 1) % self.buf.len;
		self.len--;
		// The freed slot goes to the longest-waiting sender.
		Coro* s = self.senders.pop();
		if (s)
		{
			self.buf[(self.head + self.len) % self.buf.len] = *(Type*)s.xfer;
			self.len++;
			s.xfer_ok = true;
			coro::ready(s);
		}
		self.lock.unlock();
		return value;
	}
	Coro* s = self.senders.pop();
	if (s)
	{
		// Copy before ready(): once readied, the sender may run and its stack slot change.
		Type value = *(Type*)s.xfer;
		s.xfer_ok = true;
		coro::ready(s);
		self.lock.unlock();
		return value;
	}
	if (self.closed)
	{
		self.lock.unlock();
		return coro::CHANNEL_CLOSED~;
	}
	if (!ms)
	{
		self.lock.unlock();
		return coro::TIMEOUT~;
	}
	if (!coro::in_task()) abort("Chan.recv would block outside a task");
	Type value;
	Coro* me = coro::current();
	me.xfer = &value;
	me.xfer_ok = false;
	self.receivers.push(me);
	if (ms < 0)
	{
		coro::park(&self.lock, CHAN_RECV); // the worker releases the lock
	}
	else
	{
		coro::park_timed(&self.lock, ms, CHAN_RECV);
	}
	if (me.timer)
	{
		// The timer woke us. A sender that lost the race to it has taken us off the queue already.
		self.lock.lock();
		self.receivers.remove(me);
		me.timer = null;
		self.lock.unlock();
		return coro::TIMEOUT~;
	}
	if (!me.xfer_ok) return coro::CHANNEL_CLOSED~;
	return value;
}

<*
 Closes the channel. Buffered values can still be received; waiting receivers get CHANNEL_CLOSED.
*>
fn void Chan.close(&self)
{
	self.lock.lock();
	if (self.closed) abort("close of closed channel");
	self.closed = true;
	for (Coro* c = self.pop_receiver(); c; c = self.pop_receiver()) coro::ready(c);
	// Woken senders see xfer_ok == false and abort, like Go's panic.
	for (Coro* c = self.senders.pop(); c; c = self.senders.pop()) coro::ready(c);
	self.lock.unlock();
}

// The longest-waiting receiver whose timeout hasn't fired, with its timer cancelled. Called with the lock held.
fn Coro* Chan.pop_receiver(&self)
{
	for (Coro* r = self.receivers.pop(); r; r = self.receivers.pop())
	{
		if (coro::cancel_timer(r)) return r;
	}
	return null;
}
