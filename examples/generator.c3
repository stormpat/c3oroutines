<*
 A raw Coro as a generator: resume() runs it until the next yield(), no scheduler involved.
 A raw Coro takes a void* arg, like spawn_ptr().
 Run: c3c compile-run --libdir . --lib coro examples/generator.c3
*>
module generator;
import std::io, coro;

struct Fib
{
	int count;
	long value; // the generator's output slot
}

fn void fibonacci(void* arg)
{
	Fib* fib = arg;
	long a = 0;
	long b = 1;
	for (int i = 0; i < fib.count; i++)
	{
		fib.value = a;
		coro::yield();
		long next = a + b;
		a = b;
		b = next;
	}
}

fn void main()
{
	Fib fib = { .count = 10 };
	Coro gen;
	gen.init(&fibonacci, &fib)!!;
	defer gen.free();
	while (true)
	{
		gen.resume();
		if (gen.is_done()) break;
		io::printf("%d ", fib.value);
	}
	io::printn();
}
