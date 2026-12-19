module coro_test;
import coro @public; // @public: the stack cache tests reach trim_stacks

fn void count(void* arg)
{
	int* n = arg;
	for (int i = 0; i < 3; i++)
	{
		(*n)++;
		coro::yield();
	}
}

fn void test_yield_and_finish() @test
{
	int n;
	Coro c;
	c.init(&count, &n)!!;
	defer c.free();
	for (int i = 1; i <= 3; i++)
	{
		c.resume();
		assert(n == i);
		assert(!c.is_done());
	}
	c.resume();
	assert(c.is_done());
	assert(n == 3);
}

fn void outer(void* arg)
{
	int* n = arg;
	Coro inner;
	inner.init(&count, n)!!;
	defer inner.free();
	while (!inner.is_done())
	{
		inner.resume();
		coro::yield();
	}
}

fn void test_nested() @test
{
	int n;
	Coro c;
	c.init(&outer, &n)!!;
	defer c.free();
	int steps;
	while (!c.is_done())
	{
		c.resume();
		steps++;
	}
	assert(n == 3);
	assert(steps == 5);
	assert(coro::current() == null);
}

fn void spin_floats(void* arg)
{
	double x = 1.5;
	while (true)
	{
		x = x * 3.0 - 1.0;
		coro::yield();
	}
}

// Floats live in callee-saved registers across calls, so a broken switch shows up here.
fn void test_floats_survive_switch() @test
{
	Coro c;
	c.init(&spin_floats, null)!!;
	defer c.free();
	double a = 0.25;
	double b = 2.0;
	for (int i = 0; i < 100; i++)
	{
		c.resume();
		a += b;
		b *= 0.5;
	}
	assert(a > 4.2499 && a < 4.2501);
}

// A freed default-size stack goes to the next init(); a reused stack still runs a coroutine from scratch.
fn void test_stack_reused() @test
{
	int n;
	Coro a;
	a.init(&count, &n)!!;
	void* first = a.stack.ptr;
	a.resume(); // dirty the stack, then drop the coroutine half way
	a.free();

	Coro b;
	b.init(&count, &n)!!;
	defer b.free();
	assert(b.stack.ptr == first);
	n = 0;
	while (!b.is_done()) b.resume();
	assert(n == 3);

	Coro big;
	big.init(&count, &n, 128 * 1024)!!; // other sizes skip the cache
	assert(big.stack.ptr != first);
	big.free();
}

// Past KEPT_STACKS, trim_stacks() unmaps the extra stacks; the kept ones still run coroutines.
fn void test_stack_trim() @test
{
	int n;
	Coro[500] many;
	foreach (&c : many) c.init(&count, &n)!!;
	foreach (&c : many) c.free();
	coro::trim_stacks();
	assert(coro::stack_cache.len() == coro::KEPT_STACKS);

	Coro[coro::KEPT_STACKS] kept;
	foreach (&c : kept) c.init(&count, &n)!!;
	n = 0;
	foreach (&c : kept)
	{
		while (!c.is_done()) c.resume();
		c.free();
	}
	assert(n == 3 * coro::KEPT_STACKS);
}

// free() twice caches the stack once, so two later coroutines never share it.
fn void test_double_free() @test
{
	int n;
	Coro a;
	a.init(&count, &n)!!;
	a.free();
	a.free();
	Coro b;
	Coro c;
	b.init(&count, &n)!!;
	c.init(&count, &n)!!;
	defer
	{
		b.free();
		c.free();
	}
	assert(b.stack.ptr != c.stack.ptr);
}

// The fault handler's check: only the running coroutine's guard counts as an overflow.
bool guard_ok;

fn void check_guard(void* arg)
{
	void* low = coro::current().stack.ptr;
	void* high = low + coro::GUARD_SIZE; // the first usable byte
	guard_ok = coro::in_guard(low) && coro::in_guard(high - 1) && !coro::in_guard(high);
	guard_ok &= !coro::in_guard(low - 1);
}

fn void test_in_guard() @test
{
	Coro c;
	c.init(&check_guard, null)!!;
	defer c.free();
	c.resume();
	assert(guard_ok);
	assert(!coro::in_guard(c.stack.ptr)); // no coroutine running
}

fn void bump(void* arg) => (*(int*)arg)++;

fn void test_init_on_own_stack() @test
{
	char[8192] stack;
	stack[..] = 0xAA;
	int n;
	Coro c;
	c.init_on(&bump, &n, &stack);
	c.resume();
	assert(c.is_done() && n == 1);
	assert(stack[^1] != 0xAA || stack[^17] != 0xAA); // the coroutine's frame went at the top of the buffer
	c.free(); // must not unmap or cache a stack it doesn't own
	c.free();
	stack[0] = 1; // still ours
}
