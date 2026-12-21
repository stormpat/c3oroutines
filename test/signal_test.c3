module signal_test;
import std::io, std::core::mem::vm, libc, coro;

fn void wait_two(CInt[2]* got)
{
	foreach (&sig : got) *sig = coro::wait_signal(libc::SIGUSR1, libc::SIGUSR2)!!;
}

fn void raise_two()
{
	libc::raise(libc::SIGUSR2);
	libc::raise(libc::SIGUSR1);
}

// The first wait_signal() installs the handlers. Outside a task it returns WOULD_BLOCK without waiting,
// so the raising task can't beat the waiter to it on another worker.
fn void catch_usr()
{
	assert(@catch(coro::wait_signal(libc::SIGUSR1, libc::SIGUSR2)) == io::WOULD_BLOCK);
}

fn void test_wait_signal_in_order() @test
{
	catch_usr();
	foreach (workers : (int[]) { 1, 4 })
	{
		CInt[2] got;
		coro::spawn(&wait_two, &got)!!;
		coro::spawn(&raise_two)!!;
		coro::run(workers)!!;
		assert(got == { libc::SIGUSR2, libc::SIGUSR1 }, "got %s", got);
	}
}

// A signal that comes while no task waits is kept for the next call.
fn void test_signal_kept_until_waited() @test
{
	catch_usr();
	CInt[2] first;
	coro::spawn(&wait_two, &first)!!; // gets the two raised below
	coro::spawn(&raise_two)!!;
	coro::run()!!;
	libc::raise(libc::SIGUSR1); // caught now: no default action, which would end the process
	CInt got;
	coro::spawn(&wait_one, &got)!!;
	coro::run()!!;
	assert(got == libc::SIGUSR1);
}

fn void wait_one(CInt* got) => *got = coro::wait_signal(libc::SIGUSR1)!!;

fn void busy_waiter(fault* err)
{
	for (int i = 0; i < 100; i++) coro::yield(); // let wait_one park first
	if (catch e = coro::wait_signal(libc::SIGUSR1)) *err = e;
	libc::raise(libc::SIGUSR1); // frees wait_one
}

fn void test_second_signal_waiter_is_busy() @test
{
	CInt got;
	fault err;
	coro::spawn(&wait_one, &got)!!;
	coro::spawn(&busy_waiter, &err)!!;
	coro::run(1)!!;
	assert(err == io::BUSY, "got %s", err);
	assert(got == libc::SIGUSR1);
}

// Checked as an error, not an assert: asserts are compiled out at O2.
fn void test_signal_out_of_range_fails() @test
{
	assert(@catch(coro::wait_signal(0)) == vm::INVALID_ARGS);
	assert(@catch(coro::wait_signal(65)) == vm::INVALID_ARGS);
}

// A call that fails on a bad number catches none of the others.
fn void test_signal_bad_number_catches_nothing() @test
{
	assert(@catch(coro::wait_signal(libc::SIGHUP, 65)) == vm::INVALID_ARGS);
	Sigaction old;
	assert(libc::sigaction(libc::SIGHUP, null, &old) == 0);
	assert(old.sa_handler == null, "SIGHUP is caught"); // SIG_DFL is 0
}

// Linux catches SIGPIPE; on the alternate stack a write to a closed peer near the stack end fails with
// EPIPE instead of killing the process with no message.
fn void test_sigpipe_handler_on_alt_stack() @test
{
	$if env::LINUX:
		Sigaction old;
		assert(libc::sigaction(libc::SIGPIPE, null, &old) == 0);
		assert(old.sa_handler != null, "no SIGPIPE handler"); // SIG_DFL is 0
		assert(old.sa_flags & (CInt)libc::SA_ONSTACK, "SIGPIPE handler not on the alt stack");
	$endif
}
