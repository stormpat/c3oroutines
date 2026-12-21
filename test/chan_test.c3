module chan_test;
import std::core::mem::vm, coro @public, coro::chan; // @public: the parked counts

alias IntChan = Chan{int};

IntChan ch;
int sum;

fn void producer(void* arg)
{
	for (int i = 1; i <= 5; i++) ch.send(i);
	ch.close();
}

fn void consumer(void* arg)
{
	while (try v = ch.recv()) sum += v;
}

fn void run_pair(sz capacity, bool consumer_first)
{
	ch.init(capacity)!!;
	defer ch.free();
	sum = 0;
	if (consumer_first) coro::spawn_ptr(&consumer, null)!!;
	coro::spawn_ptr(&producer, null)!!;
	if (!consumer_first) coro::spawn_ptr(&consumer, null)!!;
	coro::run()!!;
	assert(sum == 15);
}

// Each case forces a different path: receiver parked first, sender parked first, buffer full.
fn void test_unbuffered_receiver_waits() @test => run_pair(0, true);
fn void test_unbuffered_sender_waits() @test => run_pair(0, false);
fn void test_buffered_sender_waits_when_full() @test => run_pair(1, false);
fn void test_buffered_roomy() @test => run_pair(8, true);

fn void test_buffered_send_without_tasks() @test
{
	IntChan c;
	c.init(2)!!;
	defer c.free();
	c.send(1);
	c.send(2);
	assert(c.recv()!! == 1);
	assert(c.recv()!! == 2);
	c.close();
	assert(@catch(c.recv()) == coro::CHANNEL_CLOSED);
}

fn void waiter(void* arg)
{
	if (catch err = ch.recv()) sum = err == coro::CHANNEL_CLOSED ? -1 : -2;
}

fn void closer(void* arg) => ch.close();

fn void test_close_wakes_receiver() @test
{
	ch.init()!!;
	defer ch.free();
	sum = 0;
	coro::spawn_ptr(&waiter, null)!!;
	coro::spawn_ptr(&closer, null)!!;
	coro::run()!!;
	assert(sum == -1);
}

fn void test_deadlock_detected() @test
{
	ch.init()!!;
	defer ch.free();
	coro::spawn_ptr(&consumer, null)!!;
	assert(@catch(coro::run()) == coro::DEADLOCK);
	assert(coro::parked[coro::Wait.CHAN_RECV.ordinal] == 1);
	ch.close(); // wakes the parked consumer, which then finishes
	coro::run()!!;
}

// A capacity whose buffer size wraps around fails instead of allocating a few bytes.
fn void test_huge_capacity_fails() @test
{
	Chan{long} big;
	assert(@catch(big.init(((sz)1 << 61) + 1)) == mem::OUT_OF_MEMORY);
}

// A capacity too big to allocate fails instead of aborting inside calloc.
fn void test_init_fails_on_bad_capacity() @test
{
	IntChan ch;
	assert(@catch(ch.init(-1)) == vm::INVALID_ARGS);
	$if !env::ADDRESS_SANITIZER: // ASan aborts on a huge calloc by default
		assert(@catch(ch.init(sz::max / 8)) == mem::OUT_OF_MEMORY);
	$endif
}
