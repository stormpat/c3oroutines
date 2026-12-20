<*
 Asymmetric stackful coroutines: resume() runs a coroutine until it calls yield() or finishes.

 shortcut: the temp allocator (tmem, @pool) is per thread, not per coroutine, and a task can move between
 worker threads at any yield. Never yield inside @pool(); give each coroutine its own temp allocator when needed.
*>
module coro;
import std::core::mem::vm, std::thread, std::collections::list, std::sort, std::core::sanitizer, std::core::sanitizer::asan;

alias CoroFn = fn void(void* arg);

// Pages are only backed by memory once touched, so a task that uses 4K costs 4K of RAM, not 64K.
const sz DEFAULT_STACK_SIZE = 64 * 1024;
// PROT_NONE below each stack. C3 emits no stack probes, so a frame bigger than this guard can jump it
// and write into the next stack of a batch. It costs address space only.
// shortcut: a frame over 64 KB (several big locals) can still jump it; Go checks the stack in each prologue.
const sz GUARD_SIZE @private = 64 * 1024;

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
	Wait wait; // why it is parked
	Mutex* park_lock; // unlocked by the worker once the task has switched out
	void* xfer; // the Job while parked in blocking()
	// While parked in select(), guarded by gate.lock: the worker it parked on, which holds that lock until
	// the task has switched out.
	Proc* gate;
	uint gate_run; // the run() gate belongs to
	bool claimed; // a waker or the timer has taken the task
	bool timed; // its timer is in gate's heap
	Case* won; // the case that completed, null when the timer fired
	void* fiber @feat(TSAN); // ThreadSanitizer's for this stack, and for whoever resumed it
	void* caller_fiber @feat(TSAN);
	// AddressSanitizer's: this stack, its fake frames, and the stack that last resumed it.
	void* asan_bottom @feat(ASAN);
	sz asan_size @feat(ASAN);
	void* asan_fake @feat(ASAN);
	void* caller_bottom @feat(ASAN);
	sz caller_size @feat(ASAN);
}

// Freed default-size stacks, reused by the next init() to skip mmap/mprotect/munmap. munmap is the
// costly one (a TLB flush on every core), so the cache grows without limit and trim_stacks() unmaps it.
// Each worker keeps up to LOCAL_STACKS of its own without a lock and trades half with the global cache
// when it runs dry or fills up, like Go's per-P stack cache.
// shortcut: memory only goes back to the OS when run() returns, so a long-running server keeps its
// peak; Go returns memory in the background.
const int KEPT_STACKS @private = 256;
const int LOCAL_STACKS @private = 32;
// One mmap per 64 stacks (8 MB of address space) instead of one per stack, for bursts of spawns.
const int STACK_BATCH @private = 64;
Mutex stack_lock @private;
List{VirtualMemory} stack_cache @private;

fn void init_stacks() @init @private
{
	stack_lock.init()!!;
	stack_cache.init(&allocators::LIBC_ALLOCATOR);
}

tlocal Coro* tls_current @private;

// Thread-locals go through @noinline: the compiler may cache a thread-local's address
// across coro_switch, which breaks once a coroutine resumes on another thread.
fn Coro* current() @noinline => tls_current;
fn void set_current(Coro* c) @noinline @private => tls_current = c;

extern fn void switch_to(void** save_sp, void* new_sp) @cname("coro_switch");
// ThreadSanitizer keeps a call stack per thread: without these it mixes up the coroutines' calls and crashes.
extern fn void* tsan_current_fiber() @cname("__tsan_get_current_fiber") @feat(TSAN);
extern fn void* tsan_create_fiber(CUInt flags) @cname("__tsan_create_fiber") @feat(TSAN);
extern fn void tsan_destroy_fiber(void* fiber) @cname("__tsan_destroy_fiber") @feat(TSAN);
extern fn void tsan_switch_to_fiber(void* fiber, CUInt flags) @cname("__tsan_switch_to_fiber") @feat(TSAN);
extern fn void tsan_release(void* addr) @cname("__tsan_release") @feat(TSAN);
extern fn void tsan_ignore_sync_begin(ZString file, CInt line) @cname("AnnotateIgnoreSyncBegin") @feat(TSAN);
extern fn void tsan_ignore_sync_end(ZString file, CInt line) @cname("AnnotateIgnoreSyncEnd") @feat(TSAN);

extern fn void trampoline() @cname("coro_trampoline");

<*
 Sets up a coroutine that will run func(arg) on its own stack. Nothing runs until the first resume().
 The stack gets a 64 KB guard below it, so an overflow crashes instead of corrupting memory.
*>
fn void? Coro.init(&self, CoroFn func, void* arg, sz stack_size = DEFAULT_STACK_SIZE)
{
	if (stack_size <= 0 || stack_size > sz::max / 2) return vm::INVALID_ARGS~; // no room to add the guard and round up
	VirtualMemory stack = new_stack(stack_size)!;
	self.init_on(func, arg, ((char*)stack.ptr)[:stack.size]);
	self.stack = stack;
}

<*
 Like init(), but runs on stack, memory the caller owns: a local or static buffer, an arena, memory to
 inspect afterwards. It must outlive the coroutine, and free() leaves it alone. There is no guard page,
 so an overflow silently overwrites whatever lies below the buffer.

 @require stack.len >= 4096 : "a stack needs at least 4 KB"
*>
fn void Coro.init_on(&self, CoroFn func, void* arg, char[] stack)
{
	*self = { .func = func, .arg = arg };

	// Fake the frame coro_switch pops, so the first switch "returns" into coro_trampoline.
	// Slot layout must match c/switch.c. Both ABIs want the stack 16-byte aligned.
	ulong* top = (ulong*)((uptr)(stack.ptr + stack.len) & ~(uptr)15);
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
	$if env::THREAD_SANITIZER:
		self.fiber = tsan_create_fiber(0);
	$endif
	$if env::ADDRESS_SANITIZER:
		self.asan_bottom = stack.ptr;
		self.asan_size = stack.len;
		asan::unpoison_memory_region(stack.ptr, stack.len); // a reused stack keeps the poison of frames that never returned
	$endif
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
	$if env::THREAD_SANITIZER:
		self.caller_fiber = tsan_current_fiber();
		tsan_switch_to_fiber(self.fiber, 0);
	$endif
	$if env::ADDRESS_SANITIZER:
		void* fake;
		sanitizer::__sanitizer_start_switch_fiber(&fake, self.asan_bottom, self.asan_size);
	$endif
	switch_to(&self.caller_sp, self.sp);
	$if env::ADDRESS_SANITIZER:
		sanitizer::__sanitizer_finish_switch_fiber(fake, null, null);
	$endif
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
	$if env::THREAD_SANITIZER:
		tsan_switch_to_fiber(c.caller_fiber, 0);
	$endif
	$if env::ADDRESS_SANITIZER:
		// A finished coroutine passes null, so ASan frees its fake frames.
		sanitizer::__sanitizer_start_switch_fiber(c.done ? null : &c.asan_fake, c.caller_bottom, c.caller_size);
	$endif
	switch_to(&c.sp, c.caller_sp);
	$if env::ADDRESS_SANITIZER:
		sanitizer::__sanitizer_finish_switch_fiber(c.asan_fake, &c.caller_bottom, &c.caller_size);
	$endif
}

fn bool Coro.is_done(&self) => self.done;

<*
 Frees the stack, unless init_on() was given it. A suspended coroutine is dropped where it stands: its
 defers do not run.
 Freeing it again does nothing.

 @require !self.running : "Can't free a running coroutine"
*>
fn void Coro.free(&self)
{
	$if env::THREAD_SANITIZER:
		if (self.fiber) tsan_destroy_fiber(self.fiber);
		self.fiber = null;
	$endif
	VirtualMemory stack = self.stack;
	if (!stack.ptr) return;
	self.stack = { };
	if (stack.size != DEFAULT_STACK_SIZE + GUARD_SIZE)
	{
		(void)stack.destroy();
		return;
	}
	Proc* p = proc();
	if (p && p.stack_count < LOCAL_STACKS)
	{
		p.stacks[p.stack_count++] = stack;
		return;
	}
	stack_lock.lock();
	defer stack_lock.unlock();
	stack_cache.push(stack);
	// This worker's cache is full: hand half of it over, so its next frees stay local.
	if (p) while (p.stack_count > LOCAL_STACKS / 2) stack_cache.push(p.stacks[--p.stack_count]);
}

// Moves a worker's cached stacks to the global cache. Called by run() once its workers are gone.
fn void Proc.flush_stacks(&self)
{
	stack_lock.lock();
	defer stack_lock.unlock();
	while (self.stack_count) stack_cache.push(self.stacks[--self.stack_count]);
}

// Keeps KEPT_STACKS cached stacks and unmaps the rest, with one munmap per run of adjacent stacks.
fn void trim_stacks() @private
{
	stack_lock.lock();
	defer stack_lock.unlock();
	if (stack_cache.len() <= KEPT_STACKS) return;
	VirtualMemory[] all = stack_cache.array_view();
	mergesort(
		all,
		fn int (VirtualMemory a, VirtualMemory b) => a.ptr < b.ptr ? -1 : (int)(a.ptr > b.ptr),
		buffer_allocator: task_heap()
	);
	VirtualMemory span = all[KEPT_STACKS];
	foreach (s : all[KEPT_STACKS + 1..])
	{
		if (s.ptr == span.ptr + span.size)
		{
			span.size += s.size;
			continue;
		}
		(void)span.destroy();
		span = s;
	}
	(void)span.destroy();
	stack_cache.size = KEPT_STACKS;
}

// A stack with a guard below it, from the cache when the size is the default.
fn VirtualMemory? new_stack(sz stack_size) @private
{
	if (stack_size == DEFAULT_STACK_SIZE)
	{
		Proc* p = proc();
		if (p && p.stack_count) return p.stacks[--p.stack_count];
		stack_lock.lock();
		defer stack_lock.unlock();
		VirtualMemory stack = stack_cache.pop() ?? new_batch()!;
		// Refill this worker's cache, so its next spawns skip the lock.
		if (p) while (p.stack_count < LOCAL_STACKS / 2
			&& stack_cache.len()) p.stacks[p.stack_count++] = stack_cache.pop()!!;
		return stack;
	}
	VirtualMemory stack = vm::virtual_alloc(stack_size + GUARD_SIZE, READWRITE)!;
	if (catch err = stack.protect(0, GUARD_SIZE, PROTECTED))
	{
		(void)stack.destroy();
		return err~;
	}
	return stack;
}

// Maps STACK_BATCH default stacks at once and caches all but the one it returns.
// munmap works on part of a mapping, so stacks of a batch can be unmapped on their own or together.
fn VirtualMemory? new_batch() @private
{
	sz size = DEFAULT_STACK_SIZE + GUARD_SIZE;
	VirtualMemory batch = vm::virtual_alloc(size * STACK_BATCH, READWRITE)!;
	for (int i = 0; i < STACK_BATCH; i++)
	{
		VirtualMemory stack = { batch.ptr + i * size, size, READWRITE };
		if (catch err = stack.protect(0, GUARD_SIZE, PROTECTED))
		{
			// Unmap the stacks not guarded yet; stack 0 and the cached ones stay valid.
			(void)vm::release(stack.ptr, size * (sz)(STACK_BATCH - i));
			if (!i) return err~;
			break;
		}
		if (i) stack_cache.push(stack);
	}
	return { batch.ptr, size, READWRITE };
}

// For the fault handler in c/overflow.c: is addr in the guard of the running coroutine's stack?
fn bool in_guard(void* addr) @export("coro_in_guard") @private
{
	Coro* c = current();
	return c && c.stack.ptr && addr >= c.stack.ptr && addr < c.stack.ptr + GUARD_SIZE; // init_on() stacks have no guard
}

fn void entry(Coro* c) @private
{
	$if env::ADDRESS_SANITIZER:
		sanitizer::__sanitizer_finish_switch_fiber(null, &c.caller_bottom, &c.caller_size);
	$endif
	c.func(c.arg);
	c.done = true;
	yield();
	unreachable("finished coroutine was resumed");
}
