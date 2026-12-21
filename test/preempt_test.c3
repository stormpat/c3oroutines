module preempt_test;
import std::time, coro, coro::chan;

// On one worker, a task that never parks keeps the other from running unless it is asked to yield.
bool stop;
long spun_ms;

fn void stopper() => @atomic_store(stop, true);

fn void spin_with_check()
{
	Clock start = clock::now();
	while (!@atomic_load(stop)) coro::check();
	spun_ms = (long)(clock::now() - start) / 1_000_000;
}

fn void test_check_yields_to_other_task() @test
{
	stop = false;
	coro::spawn(&spin_with_check)!!;
	coro::spawn(&stopper)!!;
	coro::run(1)!!;
	assert(spun_ms >= 5 && spun_ms < 500, "spun %d ms", spun_ms);
}

// A channel with room never parks its sender, nor a receiver with values waiting: the library checks there.
fn void spin_on_chan()
{
	Chan{int} ch;
	ch.init(1)!!;
	defer ch.free();
	while (!@atomic_load(stop))
	{
		ch.send(1);
		(void)ch.recv();
	}
}

fn void test_chan_loop_yields_to_other_task() @test
{
	stop = false;
	coro::spawn(&spin_on_chan)!!;
	coro::spawn(&stopper)!!;
	coro::run(1)!!;
}

// A free Lock doesn't park either.
Lock lock;

fn void spin_on_lock()
{
	while (!@atomic_load(stop))
	{
		lock.lock();
		lock.unlock();
	}
}

fn void test_lock_loop_yields_to_other_task() @test
{
	stop = false;
	lock.init()!!;
	defer lock.destroy();
	coro::spawn(&spin_on_lock)!!;
	coro::spawn(&stopper)!!;
	coro::run(1)!!;
}

// After a quiet spell the watchdog sleeps longer, but still catches a task that starts spinning.
fn void spin_after_sleep()
{
	coro::sleep_ms(300);
	spin_with_check();
}

fn void stop_after_sleep()
{
	coro::sleep_ms(300);
	stopper();
}

fn void test_spin_after_idle_yields() @test
{
	stop = false;
	coro::spawn(&spin_after_sleep)!!;
	coro::spawn(&stop_after_sleep)!!;
	coro::run(1)!!;
	assert(spun_ms < 500, "spun %d ms", spun_ms);
}

// A worker busy with a check() loop still fires timers: they used to wait 61 slices, about 1.3 s.
long worst_ms;

fn void sleep_then_stop()
{
	for (int i = 0; i < 5; i++)
	{
		Clock start = clock::now();
		coro::sleep_ms(10);
		worst_ms = max(worst_ms, (long)(clock::now() - start) / 1_000_000);
	}
	stopper();
}

fn void test_timer_fires_next_to_check_loop() @test
{
	stop = false;
	worst_ms = 0;
	coro::spawn(&spin_with_check)!!;
	coro::spawn(&sleep_then_stop)!!;
	coro::run(1)!!;
	assert(worst_ms < 200, "sleep_ms(10) took %d ms", worst_ms);
}

// Outside a task check() does nothing.
fn void test_check_outside_task() @test => coro::check();
