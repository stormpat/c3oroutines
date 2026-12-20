module spawn_test;
import coro, coro::chan, std::atomic;

int calls;
int total;

fn void none() => calls++;
// Atomic: these tasks may run on different workers at once.
fn void add(int x) => atomic::fetch_add(&total, x);
fn void sub(int x) => atomic::fetch_sub(&total, x);
fn void add3(int x, int y, int z) => atomic::fetch_add(&total, x * 100 + y * 10 + z);

fn void send_range(Chan{int}* ch, int from, int to, String tag)
{
	for (int i = from; i < to; i++) ch.send(i);
	if (tag == "last") ch.close();
}

fn void spawn_and_return()
{
	int x = 5;
	coro::spawn(&add, x)!!;
	x = 1000; // spawn() copied x already
}

fn void test_args_are_copied() @test
{
	total = 0;
	spawn_and_return();
	coro::run()!!;
	assert(total == 5);
}

// Each spawn() call gets its own trampoline, even with the same arg types.
fn void test_same_signature_different_funcs() @test
{
	total = 0;
	calls = 0;
	coro::spawn(&add, 7)!!;
	coro::spawn(&sub, 2)!!;
	coro::spawn(&none)!!;
	coro::spawn(&add3, 1, 2, 3)!!;
	coro::run()!!;
	assert(total == 5 + 123);
	assert(calls == 1);
}

fn void sum_all(Chan{int}* ch)
{
	while (try v = ch.recv()) total += v;
}

fn void test_four_args_and_a_local_channel() @test
{
	Chan{int} ch;
	ch.init()!!;
	defer ch.free();
	total = 0;
	coro::spawn(&send_range, &ch, 0, 10, "last")!!;
	coro::spawn(&sum_all, &ch)!!;
	coro::run()!!;
	assert(total == 45);
}
