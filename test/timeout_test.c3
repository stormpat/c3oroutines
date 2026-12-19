module timeout_test;
import std::time, std::atomic, coro @public, coro::chan; // @public: timer_count

alias IntChan = Chan{int};

IntChan ch;
fault got;
int value;
long waited_ms;

fn long since_ms(Clock start) => (long)(clock::now() - start) / 1_000_000;

fn void recv_one(void* arg)
{
	Clock start = clock::now();
	int? v = ch.recv_timeout((long)(iptr)arg);
	waited_ms = since_ms(start);
	if (catch err = v)
	{
		got = err;
		return;
	}
	value = v;
}

fn void send_later(void* arg)
{
	coro::sleep_ms(5);
	ch.send(7);
}

fn void close_later(void* arg)
{
	coro::sleep_ms(5);
	ch.close();
}

fn void test_recv_times_out() @test
{
	ch.init()!!;
	defer ch.free();
	got = { };
	coro::spawn_ptr(&recv_one, (void*)(iptr)20)!!;
	coro::run()!!;
	assert(got == coro::TIMEOUT);
	assert(waited_ms >= 20);
}

fn void test_value_beats_timeout() @test
{
	ch.init()!!;
	defer ch.free();
	got = { };
	Clock start = clock::now();
	coro::spawn_ptr(&recv_one, (void*)(iptr)10_000)!!;
	coro::spawn_ptr(&send_later, null)!!;
	coro::run()!!;
	// The cancelled 10 s timer must not keep run() polling.
	assert(since_ms(start) < 2000);
	assert(!got);
	assert(value == 7);
	assert(@atomic_load(coro::timer_count) == 0);
}

fn void test_close_beats_timeout() @test
{
	ch.init()!!;
	defer ch.free();
	got = { };
	Clock start = clock::now();
	coro::spawn_ptr(&recv_one, (void*)(iptr)10_000)!!;
	coro::spawn_ptr(&close_later, null)!!;
	coro::run()!!;
	assert(got == coro::CHANNEL_CLOSED);
	assert(since_ms(start) < 2000);
}

fn void late_receiver(void* arg)
{
	assert(@catch(ch.recv_timeout(5)) == coro::TIMEOUT);
	value = ch.recv()!!;
}

fn void late_sender(void* arg)
{
	coro::sleep_ms(30);
	ch.send(7);
}

// The timed-out wait must leave the queue, so the later send reaches the plain recv().
fn void test_send_after_timeout() @test
{
	ch.init()!!;
	defer ch.free();
	value = 0;
	coro::spawn_ptr(&late_receiver, null)!!;
	coro::spawn_ptr(&late_sender, null)!!;
	coro::run()!!;
	assert(value == 7);
}

fn void test_zero_ms_outside_task() @test
{
	IntChan c;
	c.init(1)!!;
	defer c.free();
	assert(@catch(c.recv_timeout(0)) == coro::TIMEOUT);
	c.send(3);
	assert(c.recv_timeout(0)!! == 3);
}

const int SENDS = 20_000;
long total;
int timeouts;

fn void race_recv(void* arg)
{
	while (true)
	{
		int? v = ch.recv_timeout(1);
		if (catch err = v)
		{
			if (err == coro::CHANNEL_CLOSED) return;
			atomic::fetch_add(&timeouts, 1);
			continue;
		}
		atomic::fetch_add(&total, (long)v);
	}
}

fn void race_send(void* arg)
{
	for (int i = 1; i <= SENDS; i++)
	{
		ch.send(i);
		if (i % 64 == 0) coro::sleep_ms(1); // let the receivers' timers fire mid-send
	}
	ch.close();
}

// Sends and timer firings race for the same receivers: no value may be lost or delivered twice.
fn void test_timeouts_race_sends() @test
{
	ch.init()!!;
	defer ch.free();
	total = 0;
	timeouts = 0;
	for (int i = 0; i < 8; i++) coro::spawn_ptr(&race_recv, null)!!;
	coro::spawn_ptr(&race_send, null)!!;
	coro::run(4)!!;
	assert(total == (long)SENDS * (SENDS + 1) / 2);
	assert(timeouts > 0);
	assert(@atomic_load(coro::timer_count) == 0);
}
