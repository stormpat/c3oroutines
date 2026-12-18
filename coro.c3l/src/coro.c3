<*
 Asymmetric stackful coroutines: resume() runs a coroutine until it calls yield() or finishes.

 shortcut: the temp allocator (tmem, @pool) is per thread, not per coroutine, and a task can move between
 worker threads at any yield. Never yield inside @pool(); give each coroutine its own temp allocator when needed.
*>
module coro;
import std::core::mem::vm, std::thread;

alias CoroFn = fn void(void* arg);

const sz DEFAULT_STACK_SIZE = 64 * 1024;

struct Coro
{
	void* sp;
	void* caller_sp;
	Coro* prev;
	Coro* next; // link in a run queue
	CoroFn func;
	void* arg;
	VirtualMemory stack;
	bool running;
	bool done;
	bool parked;
	Mutex* park_lock; // unlocked by the worker once the task has switched out
	void* xfer; // channel value slot while parked in send/recv
	bool xfer_ok; // false when woken by close
}

tlocal Coro* tls_current @private;

// Thread-locals go through @noinline: the compiler may cache a thread-local's address
// across coro_switch, which breaks once a coroutine resumes on another thread.
fn Coro* current() @noinline => tls_current;
fn void set_current(Coro* c) @noinline @private => tls_current = c;

extern fn void switch_to(void** save_sp, void* new_sp) @cname("coro_switch");
extern fn void trampoline() @cname("coro_trampoline");

<*
 Sets up a coroutine that will run func(arg) on its own stack. Nothing runs until the first resume().
 The stack gets a guard page below it, so an overflow crashes instead of corrupting memory.
*>
fn void? Coro.init(&self, CoroFn func, void* arg, sz stack_size = DEFAULT_STACK_SIZE)
{
	sz page = mem::os_pagesize();
	VirtualMemory stack = vm::virtual_alloc(stack_size + page, READWRITE)!;
	if (catch err = stack.protect(0, page, PROTECTED))
	{
		(void)stack.destroy();
		return err~;
	}
	*self = { .func = func, .arg = arg, .stack = stack };

	// Fake the frame coro_switch pops, so the first switch "returns" into coro_trampoline.
	// Slot layout must match c/switch.c.
	ulong* top = (ulong*)(stack.ptr + stack.size);
	$switch:
		$case env::AARCH64:
			ulong* frame = top - 20;
			mem::clear(frame, 20 * ulong::size);
			frame[0] = (ulong)(uptr)self; // x19: arg for entry
			frame[1] = (ulong)(uptr)&entry; // x20: function to call
			frame[11] = (ulong)(uptr)&trampoline; // x30: return address
		$case env::X86_64:
			ulong* frame = top - 8;
			mem::clear(frame, 8 * ulong::size);
			frame[0] = 0x037F_00001F80; // default x87 control word and MXCSR
			frame[4] = (ulong)(uptr)&entry; // r12: function to call
			frame[5] = (ulong)(uptr)self; // rbx: arg for entry
			frame[7] = (ulong)(uptr)&trampoline; // return address
		$default:
			unsupported("c3oroutines needs aarch64 or x86_64");
	$endswitch
	self.sp = frame;
}

<*
 Runs the coroutine until it yields or finishes. Coroutines may resume other coroutines.

 @require !self.done : "Coroutine has already finished"
 @require !self.running : "Coroutine is already running"
*>
fn void Coro.resume(&self)
{
	self.prev = current();
	self.running = true;
	set_current(self);
	switch_to(&self.caller_sp, self.sp);
	set_current(self.prev);
	self.running = false;
}

<*
 Suspends the current coroutine and returns to whoever resumed it.

 @require current() != null : "yield() called outside a coroutine"
*>
fn void yield()
{
	Coro* c = current();
	switch_to(&c.sp, c.caller_sp);
}

fn bool Coro.is_done(&self) => self.done;

<*
 Frees the stack. A suspended coroutine is dropped where it stands: its defers do not run.

 @require !self.running : "Can't free a running coroutine"
*>
fn void Coro.free(&self)
{
	(void)self.stack.destroy();
}

fn void entry(Coro* c) @private
{
	c.func(c.arg);
	c.done = true;
	switch_to(&c.sp, c.caller_sp);
	unreachable("finished coroutine was resumed");
}
