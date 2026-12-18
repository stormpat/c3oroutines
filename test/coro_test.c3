module coro_test;
import coro;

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
