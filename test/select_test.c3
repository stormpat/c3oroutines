module select_test;
import std::atomic, coro @public, coro::chan; // @public: timer_count

alias IntChan = Chan{int};

IntChan a;
IntChan b;
int got;
sz which;

fn void init(sz cap)
{
	a.init(cap)!!;
	b.init(cap)!!;
}

fn void free()
{
	a.free();
	b.free();
}

fn void test_ready_case_without_tasks() @test
{
	init(1);
	defer free();
	int x;
	int y;
	assert(@catch(coro::select_timeout(0, a.recv_case(&x), b.recv_case(&y))) == coro::TIMEOUT);
	b.send(4);
	assert(coro::select(a.recv_case(&x), b.recv_case(&y)) == 1);
	assert(y == 4);
	assert(coro::select(a.recv_case(&x), b.send_case(&y)) == 1); // a is empty, b has room
	assert(b.recv()!! == 4);
}

fn void select_two(void* arg)
{
	int x;
	int y;
	which = coro::select(a.recv_case(&x), b.recv_case(&y));
	got = which ? y : x;
	// Its case on a must be gone, or the send below would go to a dead stack slot.
	got += a.recv()!!;
}

fn void send_b_then_a(void* arg)
{
	coro::sleep_ms(5);
	b.send(10);
	a.send(1);
}

fn void test_waits_on_both() @test
{
	init(0);
	defer free();
	coro::spawn_ptr(&select_two, null)!!;
	coro::spawn_ptr(&send_b_then_a, null)!!;
	coro::run()!!;
	assert(which == 1);
	assert(got == 11);
}

fn void select_send(void* arg)
{
	int v = 7;
	which = coro::select(a.send_case(&v), b.send_case(&v));
}

fn void recv_b(void* arg)
{
	coro::sleep_ms(5);
	got = b.recv()!!;
}

fn void test_send_case_waits() @test
{
	init(0);
	defer free();
	coro::spawn_ptr(&select_send, null)!!;
	coro::spawn_ptr(&recv_b, null)!!;
	coro::run()!!;
	assert(which == 1);
	assert(got == 7);
}

fault timed;

fn void wait_both(void* arg)
{
	int x;
	timed = @catch(coro::select_timeout(20, a.recv_case(&x), b.recv_case(&x)));
}

fn void test_times_out() @test
{
	init(0);
	defer free();
	coro::spawn_ptr(&wait_both, null)!!;
	coro::run()!!;
	assert(timed == coro::TIMEOUT);
	assert(@atomic_load(coro::timer_count) == 0);
}

fn void select_closed(void* arg)
{
	int x = 5;
	bool ok = true;
	which = coro::select(a.recv_case(&x, &ok), b.recv_case(&x));
	got = ok ? -1 : x;
}

fn void close_a(void* arg)
{
	coro::sleep_ms(5);
	a.close();
}

fn void test_close_completes_recv_case() @test
{
	init(0);
	defer free();
	coro::spawn_ptr(&select_closed, null)!!;
	coro::spawn_ptr(&close_a, null)!!;
	coro::run()!!;
	assert(which == 0);
	assert(got == 0); // zero value, ok false
}

fn void test_ready_cases_take_turns() @test
{
	init(100);
	defer free();
	for (int i = 0; i < 100; i++)
	{
		a.send(i);
		b.send(i);
	}
	int x;
	int[2] picked;
	for (int i = 0; i < 100; i++) picked[coro::select(a.recv_case(&x), b.recv_case(&x))]++;
	assert(picked[0] >= 25 && picked[1] >= 25);
}

const int SENDS = 20_000;
long total;
int timeouts;
int done_senders;

fn void race_recv(void* arg)
{
	while (true)
	{
		int x;
		bool ok_a;
		bool ok_b;
		sz? i = coro::select_timeout(1, a.recv_case(&x, &ok_a), b.recv_case(&x, &ok_b));
		if (catch i)
		{
			atomic::fetch_add(&timeouts, 1);
			continue;
		}
		if (i == 0 ? !ok_a : !ok_b) return; // both get closed together
		atomic::fetch_add(&total, (long)x);
	}
}

fn void race_send(void* arg)
{
	IntChan* ch = arg;
	for (int i = 1; i <= SENDS; i++)
	{
		ch.send(i);
		if (i % 64 == 0) coro::sleep_ms(1); // let the receivers' timers fire mid-send
	}
	if (atomic::fetch_add(&done_senders, 1) != 1) return;
	a.close();
	b.close();
}

// Two channels, two senders, selects with timeouts: no value may be lost or delivered twice.
fn void test_selects_race_sends() @test
{
	init(0);
	defer free();
	total = 0;
	timeouts = 0;
	done_senders = 0;
	for (int i = 0; i < 8; i++) coro::spawn_ptr(&race_recv, null)!!;
	coro::spawn_ptr(&race_send, &a)!!;
	coro::spawn_ptr(&race_send, &b)!!;
	coro::run(4)!!;
	assert(total == (long)SENDS * (SENDS + 1));
	assert(timeouts > 0);
	assert(@atomic_load(coro::timer_count) == 0);
}

int swaps;

fn void swapper(void* arg)
{
	bool flip = arg != null;
	for (int i = 0; i < 2000; i++)
	{
		int out = 1;
		int in;
		// Half lock a then b by case order, half b then a: select's address order must prevent a deadlock.
		if (flip)
		{
			coro::select(b.send_case(&out), a.recv_case(&in));
		}
		else
		{
			coro::select(a.send_case(&out), b.recv_case(&in));
		}
		atomic::fetch_add(&swaps, 1);
	}
}

fn void test_opposite_selects_pair_up() @test
{
	init(0);
	defer free();
	swaps = 0;
	for (int i = 0; i < 4; i++) coro::spawn_ptr(&swapper, i % 2 ? (void*)1 : null)!!;
	coro::run(4)!!;
	assert(swaps == 8000);
}

fn void select_both(void* arg)
{
	int x, y;
	which = coro::select(a.recv_case(&x), b.recv_case(&y));
	got = x;
}

fn void send_a(void* arg) => a.send(7);

// A select left parked by a deadlock is woken by a task in the next run(), whose workers are new.
fn void test_select_woken_after_deadlock() @test
{
	init(0);
	defer free();
	got = 0;
	coro::spawn_ptr(&select_both, null)!!;
	assert(@catch(coro::run(8)) == coro::DEADLOCK);
	coro::spawn_ptr(&send_a, null)!!;
	coro::run(1)!!;
	assert(which == 0 && got == 7);
}
