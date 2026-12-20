<*
 A raw Coro on a stack you own: Coro.init_on() runs it on any buffer, here a local array. Filling the
 buffer with a pattern first shows how deep the coroutine went, a stack high-water mark.
 There is no guard page, so size the buffer with room to spare.
 Run: c3c compile-run --libdir . --lib coro examples/custom_stack.c3
*>
module custom_stack;
import std::io, coro;

const char FILL = 0xAA;

// Recurses depth levels and yields at the bottom. The volatile accesses keep the optimizer from folding the
// frames away; how big each one is still depends on -O. No printing in here: io::printfn needs about 40 KB.
fn void dig(int depth) @noinline
{
	char[256] scratch;
	@volatile_store(scratch[0], (char)depth); // the lowest byte of the frame's local
	if (depth > 1)
	{
		dig(depth - 1);
	}
	else
	{
		coro::yield();
	}
	(void)@volatile_load(scratch[0]);
}

fn void digger(void* arg)
{
	foreach (depth : (int[]) { 4, 16, 48 }) dig(depth);
}

// The stack grows down from the end, so the untouched bytes are the ones still holding FILL at the start.
fn sz used(char[] stack)
{
	foreach (i, c : stack)
	{
		if (c != FILL) return stack.len - i;
	}
	return 0;
}

fn void main()
{
	char[32 * 1024] stack;
	stack[..] = FILL;
	Coro c;
	c.init_on(&digger, null, &stack);
	defer c.free(); // leaves stack alone: main owns it
	foreach (depth : (int[]) { 4, 16, 48 })
	{
		c.resume();
		io::printfn("depth %2d: %5d of %d bytes used", depth, used(&stack), stack.len);
	}
	c.resume(); // digger returns
	io::printfn("done: %s", c.is_done());
}
