<*
 Asymmetric stackful coroutines: resume() runs a coroutine until it calls yield() or finishes.

 shortcut: the temp allocator (tmem, @pool) is per thread, not per coroutine, and a task can move between
 worker threads at any yield. Never yield inside @pool(); give each coroutine its own temp allocator when needed.
*>
module coro;
import std::core::mem::vm, std::thread;

alias CoroFn = fn void(void* arg);

// Pages are only backed by memory once touched, so a task that uses 4K costs 4K of RAM, not 64K.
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

// Freed default-size stacks, reused by the next init() to skip mmap/mprotect/munmap.
// shortcut: one global cache behind a mutex, and cached stacks keep their touched pages (up to 16 MB);
// Go keeps a cache per worker and returns memory to the OS in the background.
const int MAX_CACHED_STACKS @private = 256;
Mutex stack_lock @private;
VirtualMemory[MAX_CACHED_STACKS] stack_cache @private;
int cached_stacks @private;

fn void init_stacks() @init @private => stack_lock.init()!!;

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
	VirtualMemory stack = new_stack(stack_size)!;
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
	VirtualMemory stack = self.stack;
	if (stack.size == DEFAULT_STACK_SIZE + mem::os_pagesize())
	{
		stack_lock.lock();
		defer stack_lock.unlock();
		if (cached_stacks < MAX_CACHED_STACKS)
		{
			stack_cache[cached_stacks++] = stack;
			return;
		}
	}
	(void)stack.destroy();
}

// A stack with a guard page below it, from the cache when the size is the default.
fn VirtualMemory? new_stack(sz stack_size) @private
{
	if (stack_size == DEFAULT_STACK_SIZE)
	{
		stack_lock.lock();
		defer stack_lock.unlock();
		if (cached_stacks) return stack_cache[--cached_stacks];
	}
	sz page = mem::os_pagesize();
	VirtualMemory stack = vm::virtual_alloc(stack_size + page, READWRITE)!;
	if (catch err = stack.protect(0, page, PROTECTED))
	{
		(void)stack.destroy();
		return err~;
	}
	return stack;
}

fn void entry(Coro* c) @private
{
	c.func(c.arg);
	c.done = true;
	switch_to(&c.sp, c.caller_sp);
	unreachable("finished coroutine was resumed");
}
