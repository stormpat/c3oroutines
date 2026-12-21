<*
 Go-style channels and select. Capacity 0 is unbuffered: send waits until a receiver takes the value.
 recv() returns coro::CHANNEL_CLOSED once the channel is closed and drained, and recv_timeout() returns
 coro::TIMEOUT when nothing arrives in time. Safe to use from tasks on any worker thread.

 Every operation is a select() of one or more cases. A task that has to wait queues each case on its
 channel, like Go's sudog, and parks; the first waker to claim the task completes that case, and the task
 takes the others off their queues when it wakes.
*>
module coro;
import std::thread, std::core::mem::vm;

<*
 One operation for select(). Make it with Chan.send_case() or Chan.recv_case().
*>
struct Case
{
	ChanCore* ch;
	void* slot; // the value to send, or where a received one goes
	bool* ok; // recv: set false when the channel was closed, true otherwise
	bool send;
	// While queued on ch:
	Coro* c;
	Case* next;
	bool closed; // completed by close()
}

struct CaseQueue @private
{
	Case* head;
	Case* tail;
}

fn void CaseQueue.push(&self, Case* k)
{
	k.next = null;
	if (self.tail)
	{
		self.tail.next = k;
	}
	else
	{
		self.head = k;
	}
	self.tail = k;
}

fn Case* CaseQueue.pop(&self)
{
	Case* k = self.head;
	if (!k) return null;
	self.head = k.next;
	if (!self.head) self.tail = null;
	return k;
}

// Takes k off the queue if it is on it.
fn void CaseQueue.remove(&self, Case* k)
{
	Case* prev;
	for (Case* it = self.head; it; prev = it, it = it.next)
	{
		if (it != k) continue;
		if (prev)
		{
			prev.next = k.next;
		}
		else
		{
			self.head = k.next;
		}
		if (self.tail == k) self.tail = prev;
		return;
	}
}

// The longest-waiting case whose task no other case or timer has taken. Called with its channel locked.
fn Case* CaseQueue.take(&self)
{
	for (Case* k = self.pop(); k; k = self.pop())
	{
		if (claim(k.c)) return k;
	}
	return null;
}

// The untyped part of Chan{Type}: values are copied as size bytes.
struct ChanCore @private
{
	Mutex lock;
	char* buf;
	sz size;
	sz cap;
	sz head;
	sz len;
	CaseQueue senders;
	CaseQueue receivers;
	bool closed;
}

fn void? ChanCore.init(&self, sz size, sz cap)
{
	if (cap < 0) return vm::INVALID_ARGS~;
	if (size && cap > sz::max / size) return mem::OUT_OF_MEMORY~; // size * cap would wrap to a small buffer
	*self = { .size = size, .cap = cap };
	if (cap) self.buf = alloc::calloc_try(mem, size * cap)!; // mem::calloc() aborts instead
	defer catch mem::free(self.buf);
	self.lock.init()!;
}

fn void ChanCore.free(&self)
{
	self.lock.destroy();
	mem::free(self.buf);
}

fn void ChanCore.close(&self)
{
	self.lock.lock();
	defer self.lock.unlock();
	if (self.closed) abort("close of closed channel");
	self.closed = true;
	// Woken senders abort, like Go's panic.
	foreach (q : (CaseQueue*[]) { &self.receivers, &self.senders })
	{
		for (Case* k = q.take(); k; k = q.take())
		{
			k.closed = true;
			finish(k);
		}
	}
}

fn void* ChanCore.at(&self, sz i) => self.buf + (self.head + i) % self.cap * self.size;

// Completes k at once if it can. Called with k.ch locked.
fn bool ChanCore.try_case(&self, Case* k)
{
	if (k.send)
	{
		if (self.closed) abort("send on closed channel");
		Case* r = self.receivers.take();
		if (r)
		{
			mem::copy(r.slot, k.slot, self.size);
			finish(r);
			return true;
		}
		if (self.len == self.cap) return false;
		mem::copy(self.at(self.len), k.slot, self.size);
		self.len++;
		return true;
	}
	if (self.len)
	{
		mem::copy(k.slot, self.at(0), self.size);
		self.head = (self.head + 1) % self.cap;
		self.len--;
		// The freed slot goes to the longest-waiting sender.
		Case* s = self.senders.take();
		if (!s) return true;
		mem::copy(self.at(self.len), s.slot, self.size);
		self.len++;
		finish(s);
		return true;
	}
	Case* s = self.senders.take();
	if (s)
	{
		// Copy before finish(): once readied, the sender may run and its value change.
		mem::copy(k.slot, s.slot, self.size);
		finish(s);
		return true;
	}
	k.closed = self.closed;
	return self.closed;
}

// Takes c for a waker; false when another case or the timer has. Called with a channel of c's locked.
fn bool claim(Coro* c) @private
{
	// No gate: c parked holding the one channel lock its waker holds now, and has no timer.
	// A gate from an earlier run(), or outside one, is freed; a task left parked by a deadlock has no timer.
	// shortcut: a plain thread waking a task while run() returns can still read a gate being freed; DOCS says
	// such wake-ups don't count, so a lock around the free would only serve misuse.
	if (!c.gate || c.gate_run != @atomic_load(runs))
	{
		bool won = !c.claimed;
		c.claimed = true;
		return won;
	}
	Proc* p = c.gate;
	p.lock.lock(); // also waits until c has switched out: its worker holds the lock until then
	defer p.lock.unlock();
	if (c.claimed) return false;
	c.claimed = true;
	if (c.timed) remove_timer(p, { .c = c });
	return true;
}

// Readies k's task, claimed already, with k as the case that completed.
fn void finish(Case* k) @private
{
	k.c.won = k;
	ready(k.c);
}

// Locks each distinct channel of cases once, in address order, so two selects can't deadlock.
fn void lock_all(Case[] cases) @private
{
	uptr last;
	while (true)
	{
		uptr next;
		foreach (&k : cases)
		{
			if ((uptr)k.ch > last && (!next || (uptr)k.ch < next)) next = (uptr)k.ch;
		}
		if (!next) return;
		((ChanCore*)next).lock.lock();
		last = next;
	}
}

fn void unlock_all(Case[] cases) @private
{
	foreach (i, &k : cases)
	{
		bool seen;
		foreach (&e : cases[:i]) seen |= e.ch == k.ch;
		if (!seen) k.ch.lock.unlock();
	}
}

fn CaseQueue* Case.queue(&self) => self.send ? &self.ch.senders : &self.ch.receivers;

tlocal sz rotor @private;

<*
 Waits until one of cases can complete, completes it and returns its index, like Go's select. When several
 can, each gets its turn. Fails with TIMEOUT after ms milliseconds; at once when ms is 0, like Go's default
 case. ms < 0 waits forever. A recv case on a closed channel completes with a zero value and sets *ok to
 false; a send case on one aborts.

 shortcut: takes turns round-robin per thread where Go picks at random.
 @require cases.len > 0 : "select() of no cases"
*>
fn sz? select_timeout(long ms, Case ...cases)
{
	lock_all(cases);
	sz start = rotor++ % cases.len;
	for (sz i = 0; i < cases.len; i++)
	{
		Case* k = &cases[(start + i) % cases.len];
		k.closed = false;
		if (!k.ch.try_case(k)) continue;
		unlock_all(cases);
		sz won = done(cases, k);
		check(); // it didn't park: a loop of such calls could hold the worker forever
		return won;
	}
	if (!ms)
	{
		unlock_all(cases);
		check();
		return TIMEOUT~;
	}
	if (!in_task()) abort("a channel operation would block outside a task");
	Coro* c = current();
	foreach (&k : cases)
	{
		k.c = c;
		k.queue().push(k);
	}
	Wait wait = cases.len > 1 ? SELECT : cases[0].send ? CHAN_SEND : CHAN_RECV;
	Proc* p = proc();
	// A lone case without a timer, as in send() and recv(), parks on its channel lock alone: no gate needed.
	bool lone = cases.len == 1 && ms < 0;
	*c = {
		...*c,
		.gate = lone ? null : p,
		.gate_run = @atomic_load(runs),
		.claimed = false,
		.timed = ms > 0,
		.won = null
	};
	if (lone)
	{
		park(&cases[0].ch.lock, wait);
	}
	else
	{
		p.lock.lock();
		unlock_all(cases);
		if (c.timed) add_timer(p, ms);
		park(&p.lock, wait);
	}
	Case* won = c.won;
	// The waker took its case off the queue; the others, or a lone one the timer won, are still on.
	if (cases.len > 1 || !won)
	{
		lock_all(cases);
		foreach (&k : cases) k.queue().remove(k);
		unlock_all(cases);
	}
	if (!won) return TIMEOUT~;
	return done(cases, won);
}

<*
 select_timeout() without a timeout.
 @require cases.len > 0 : "select() of no cases"
*>
fn sz select(Case ...cases) => select_timeout(-1, ...cases)!!;

// Finishes k, the case that completed, and returns its index.
fn sz done(Case[] cases, Case* k) @private
{
	if (k.closed)
	{
		if (k.send) abort("send on closed channel");
		mem::clear(k.slot, k.ch.size);
	}
	if (k.ok) *k.ok = !k.closed;
	return k - cases.ptr;
}

module coro::chan <Type>;
import coro @public; // @public: ChanCore's internals are private to coro

struct Chan
{
	ChanCore core;
}

fn void? Chan.init(&self, sz capacity = 0) => self.core.init(Type::size, capacity);

fn void Chan.free(&self) => self.core.free();

<*
 Sends value. Parks while there is no waiting receiver and no buffer space.
*>
fn void Chan.send(&self, Type value) => (void)coro::select(self.send_case(&value));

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
	Type value;
	bool ok;
	coro::select_timeout(ms, self.recv_case(&value, &ok))!;
	if (!ok) return coro::CHANNEL_CLOSED~;
	return value;
}

<*
 Closes the channel. Buffered values can still be received; waiting receivers get CHANNEL_CLOSED.
*>
fn void Chan.close(&self) => self.core.close();

<*
 A select() case that sends *value. value must stay valid until select() returns.
*>
fn Case Chan.send_case(&self, Type* value) => { .ch = &self.core, .slot = value, .send = true };

<*
 A select() case that receives into *value, and sets *ok (when given) to false if the channel is closed.
*>
fn Case Chan.recv_case(&self, Type* value, bool* ok = null) => { .ch = &self.core, .slot = value, .ok = ok };
