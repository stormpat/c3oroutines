<*
 A raw Coro as a generator: resume() runs it until the next yield(), no scheduler involved.
 Run: c3c compile-run --libdir . --lib coro examples/generator.c3
*>
module generator;
import std::io, coro;

long value; // the generator's output slot

fn void fibonacci(void* arg)
{
	long a = 0;
	long b = 1;
	for (int i = 0; i < (int)(iptr)arg; i++)
	{
		value = a;
		coro::yield();
		long next = a + b;
		a = b;
		b = next;
	}
}

fn void main()
{
	Coro gen;
	gen.init(&fibonacci, (void*)(iptr)10)!!;
	defer gen.free();
	while (true)
	{
		gen.resume();
		if (gen.is_done()) break;
		io::printf("%d ", value);
	}
	io::printn();
}
