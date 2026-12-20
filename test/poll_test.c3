module poll_test;
import std::time, std::thread, std::io, std::os::posix, libc, std::atomic, coro @public, coro::chan; // @public: proc()

// coro::sleep_ms and coro::read/write park the task, so one worker can serve many waiters.

fn void nap(void* arg) => coro::sleep_ms(30);

fn void test_sleepers_share_one_worker() @test
{
	Clock start = clock::now();
	for (int i = 0; i < 1000; i++) coro::spawn_ptr(&nap, null)!!;
	coro::run(1)!!;
	long ms = start.mark().to_ms();
	assert(ms >= 30);
	assert(ms < 150, "1000 sleeps took %d ms", ms); // std sleep would take 30 s
}

int[3] order;
int order_len;

fn void sleep_then_log(void* arg)
{
	int ms = (int)(iptr)arg;
	coro::sleep_ms(ms);
	order[order_len++] = ms;
}

fn void test_timers_fire_in_order() @test
{
	order_len = 0;
	foreach (ms : (int[]) { 30, 10, 20 }) coro::spawn_ptr(&sleep_then_log, (void*)(iptr)ms)!!;
	coro::run(1)!!;
	assert(order == (int[3]) { 10, 20, 30 });
}

fn void test_sleep_outside_task() @test
{
	Clock start = clock::now();
	coro::sleep_ms(5);
	assert(start.mark().to_ms() >= 5);
}

// A task that only yields keeps the run queue busy; the timer must still fire.
bool woke;

fn void spinner(void* arg)
{
	while (!@atomic_load(woke)) coro::yield();
}

fn void sleeper(void* arg)
{
	coro::sleep_ms(10);
	@atomic_store(woke, true);
}

fn void test_timer_fires_while_queue_busy() @test
{
	foreach (workers : (int[]) { 1, 4 })
	{
		woke = false;
		coro::spawn_ptr(&spinner, null)!!;
		coro::spawn_ptr(&sleeper, null)!!;
		coro::run(workers)!!;
		assert(woke);
	}
}

Chan{int} late;
int got;

fn void late_sender(void* arg)
{
	coro::sleep_ms(20);
	late.send(42);
}

fn void early_receiver(void* arg) => got = late.recv()!!;

fn void test_sleeping_sender_is_not_a_deadlock() @test
{
	foreach (workers : (int[]) { 1, 4 })
	{
		late.init()!!;
		got = 0;
		coro::spawn_ptr(&early_receiver, null)!!;
		coro::spawn_ptr(&late_sender, null)!!;
		coro::run(workers)!!;
		late.free();
		assert(got == 42);
	}
}

// --- a pipe on one worker: the reader parks on the fd instead of blocking the thread ---

const int CHUNKS = 200;
const int CHUNK_SIZE = 1024; // 200 KB is well past the pipe buffer, so the writer parks too

CInt[2] fds;
long pipe_sum;

fn void pipe_writer(void* arg)
{
	char[CHUNK_SIZE] chunk;
	for (int i = 0; i < CHUNKS; i++)
	{
		chunk[..] = (char)i;
		assert(coro::write(fds[1], &chunk)!! == CHUNK_SIZE);
		if (i % 50 == 0) coro::sleep_ms(1);
	}
	coro::close(fds[1])!!;
}

fn void pipe_reader(void* arg)
{
	char[100] buf;
	while (true)
	{
		sz n = coro::read(fds[0], &buf)!!;
		if (!n) break;
		foreach (c : buf[:n]) pipe_sum += c;
	}
	coro::close(fds[0])!!;
}

fn void test_pipe_on_one_worker() @test
{
	foreach (workers : (int[]) { 1, 4 })
	{
		assert(posix::pipe(&fds) == 0);
		coro::nonblock(fds[0])!!;
		coro::nonblock(fds[1])!!;
		pipe_sum = 0;
		coro::spawn_ptr(&pipe_reader, null)!!;
		coro::spawn_ptr(&pipe_writer, null)!!;
		coro::run(workers)!!;
		long expected;
		for (int i = 0; i < CHUNKS; i++) expected += (long)CHUNK_SIZE * (char)i;
		assert(pipe_sum == expected);
	}
}

// --- many pipes, sleeps and CPU work at once ---

const int PAIRS = 32;

CInt[2][PAIRS] pair_fds;
Chan{long} echoed;

fn long fib(long n) => n < 2 ? n : fib(n - 1) + fib(n - 2);

// Sends fib(id) through its own pipe after a short sleep.
fn void pair_writer(void* arg)
{
	int id = (int)(iptr)arg;
	coro::sleep_ms(id % 5);
	long v = fib(10 + (long)id % 10);
	coro::write(pair_fds[id][1], ((char*)&v)[:long::size])!!;
	coro::close(pair_fds[id][1])!!;
}

fn void pair_reader(void* arg)
{
	int id = (int)(iptr)arg;
	char[long::size] back;
	sz got_len;
	while (got_len < back.len) got_len += coro::read(pair_fds[id][0], back[got_len..])!!;
	coro::close(pair_fds[id][0])!!;
	echoed.send(bitcast(back, long));
}

fn void test_many_pipes_mixed() @test
{
	foreach (workers : (int[]) { 1, 4 })
	{
		echoed.init(PAIRS)!!;
		long expected;
		for (int i = 0; i < PAIRS; i++)
		{
			assert(posix::pipe(&pair_fds[i]) == 0);
			coro::nonblock(pair_fds[i][0])!!;
			coro::nonblock(pair_fds[i][1])!!;
			coro::spawn_ptr(&pair_reader, (void*)(iptr)i)!!;
			coro::spawn_ptr(&pair_writer, (void*)(iptr)i)!!;
			expected += fib(10 + (long)i % 10);
		}
		coro::run(workers)!!;
		long total;
		for (int i = 0; i < PAIRS; i++) total += echoed.recv()!!;
		echoed.free();
		assert(total == expected);
	}
}

// --- an fd made non-blocking without coro::nonblock is registered on its first wait ---

const CInt F_SETFL = 4;
const CInt O_NONBLOCK = env::DARWIN ??? 0x4 : 0x800;

CInt[2] raw_fds;
char raw_got;

fn void raw_reader(void* arg)
{
	char[1] b;
	assert(coro::read(raw_fds[0], &b)!! == 1);
	raw_got = b[0];
}

fn void raw_writer(void* arg)
{
	coro::sleep_ms(5); // the reader parks first
	coro::write(raw_fds[1], "x")!!;
}

fn void test_fd_made_nonblocking_elsewhere() @test
{
	assert(posix::pipe(&raw_fds) == 0);
	defer
	{
		coro::close(raw_fds[0])!!;
		coro::close(raw_fds[1])!!;
	}
	assert(libc::fcntl(raw_fds[0], F_SETFL, libc::fcntl(raw_fds[0], libc::F_GETFL) | O_NONBLOCK) == 0);
	raw_got = 0;
	coro::spawn_ptr(&raw_reader, null)!!;
	coro::spawn_ptr(&raw_writer, null)!!;
	coro::run(1)!!;
	assert(raw_got == 'x');
}

// A timer added on another worker while the poller waits for a later one must wake the poller.
Clock early_start;
long early_ms;

fn void late_sleeper(void* arg) => coro::sleep_ms(300);

fn void early_sleeper(void* arg)
{
	thread::sleep_ms(20); // std sleep holds this worker, so the other one starts polling until 300 ms
	coro::sleep_ms(10);
	early_ms = early_start.mark().to_ms();
}

fn void test_earlier_timer_wakes_poller() @test
{
	early_start = clock::now();
	coro::spawn_ptr(&late_sleeper, null)!!;
	coro::spawn_ptr(&early_sleeper, null)!!;
	coro::run(2)!!;
	assert(early_ms >= 30);
	assert(early_ms < 250, "the 10 ms timer fired after %d ms", early_ms); // 300 if the poller slept on
}

// --- coro::close() on an fd with a parked reader must wake the poller, or run() never returns ---

CInt[2] closed_fds;
bool closed_read_failed;

fn void closed_reader(void* arg)
{
	char[1] b;
	if (catch coro::read(closed_fds[0], &b)) closed_read_failed = true;
}

fn void closer(void* arg)
{
	for (int i = 0; i < 20_000; i++) coro::yield(); // the reader parks and the poller settles in kevent
	coro::close(closed_fds[0])!!;
}

fn void test_close_wakes_poller() @test
{
	assert(posix::pipe(&closed_fds) == 0);
	defer coro::close(closed_fds[1])!!;
	coro::nonblock(closed_fds[0])!!;
	closed_read_failed = false;
	coro::spawn_ptr(&closed_reader, null)!!;
	coro::spawn_ptr(&closer, null)!!;
	coro::run(4)!!;
	assert(closed_read_failed);
}

// --- a reader woken by coro::close() fails, even when the closer opens a new fd with the same number ---

CInt[2] reused_fds;
bool reused_read_failed;

fn void reused_reader(void* arg)
{
	char[16] b;
	if (catch coro::read(closed_fds[0], &b)) reused_read_failed = true;
}

fn void close_and_reopen(void* arg)
{
	coro::close(closed_fds[0])!!;
	assert(posix::pipe(&reused_fds) == 0);
	assert(reused_fds[0] == closed_fds[0], "fd %d not reused", closed_fds[0]);
	libc::write(reused_fds[1], "secret", 6);
}

fn void test_close_then_reuse_fails_reader() @test
{
	assert(posix::pipe(&closed_fds) == 0);
	defer coro::close(closed_fds[1])!!;
	coro::nonblock(closed_fds[0])!!;
	reused_read_failed = false;
	coro::spawn_ptr(&reused_reader, null)!!;
	coro::spawn_ptr(&close_and_reopen, null)!!;
	coro::run(1)!!; // the reader parks before the closer runs
	libc::close(reused_fds[0]);
	libc::close(reused_fds[1]);
	assert(reused_read_failed);
}

// --- a write to a pipe whose reader is gone fails instead of killing the process with SIGPIPE ---

CInt[2] broken_fds;
bool broken_write_failed;

fn void broken_writer(void* arg)
{
	if (catch coro::write(broken_fds[1], "hello")) broken_write_failed = true;
}

fn void test_write_to_closed_pipe_fails() @test
{
	assert(posix::pipe(&broken_fds) == 0);
	defer coro::close(broken_fds[1])!!;
	coro::nonblock(broken_fds[1])!!;
	libc::close(broken_fds[0]);
	broken_write_failed = false;
	coro::spawn_ptr(&broken_writer, null)!!;
	coro::run(1)!!;
	assert(broken_write_failed);
}

// --- coro::close() of a negative fd fails without touching the poller's fd table ---

fn void test_close_negative_fd() @test
{
	CInt[2] fds;
	assert(posix::pipe(&fds) == 0);
	coro::nonblock(fds[0])!!; // so the fd table exists
	assert(@catch(coro::close(-1)));
	coro::close(fds[0])!!;
	coro::close(fds[1])!!;
}

// --- a second task waiting on the same fd and direction gets io::BUSY instead of hanging run() ---

CInt[2] busy_fds;
int busy_got;
int busy_failed;

fn void busy_reader(void* arg)
{
	char[1] b;
	if (catch err = coro::read(busy_fds[0], &b))
	{
		assert(err == io::BUSY);
		busy_failed++;
		return;
	}
	busy_got++;
}

fn void busy_writer(void* arg)
{
	coro::sleep_ms(5); // both readers have tried by now
	coro::write(busy_fds[1], "x")!!;
}

fn void test_second_fd_waiter_is_busy() @test
{
	assert(posix::pipe(&busy_fds) == 0);
	defer
	{
		coro::close(busy_fds[0])!!;
		coro::close(busy_fds[1])!!;
	}
	coro::nonblock(busy_fds[0])!!;
	coro::nonblock(busy_fds[1])!!;
	busy_got = 0;
	busy_failed = 0;
	coro::spawn_ptr(&busy_reader, null)!!;
	coro::spawn_ptr(&busy_reader, null)!!;
	coro::spawn_ptr(&busy_writer, null)!!;
	coro::run(1)!!;
	assert(busy_got == 1 && busy_failed == 1);
}

// --- nonblock() again on an fd keeps the task already waiting on it ---

CInt[2] renb_fds;
char renb_got;

fn void renb_reader(void* arg)
{
	char[1] b;
	assert(coro::read(renb_fds[0], &b)!! == 1);
	renb_got = b[0];
}

fn void renb_writer(void* arg)
{
	coro::sleep_ms(5); // the reader parks first
	coro::nonblock(renb_fds[0])!!;
	coro::write(renb_fds[1], "y")!!;
}

fn void test_nonblock_again_keeps_waiter() @test
{
	assert(posix::pipe(&renb_fds) == 0);
	defer
	{
		coro::close(renb_fds[0])!!;
		coro::close(renb_fds[1])!!;
	}
	coro::nonblock(renb_fds[0])!!;
	coro::nonblock(renb_fds[1])!!;
	renb_got = 0;
	coro::spawn_ptr(&renb_reader, null)!!;
	coro::spawn_ptr(&renb_writer, null)!!;
	coro::run(1)!!;
	assert(renb_got == 'y');
}

// --- with an fd wait pending and no idle worker, the polling worker still takes CPU work ---

CInt[2] busy_poll_fds;
Proc*[4] burned_on; // the worker that ran each burn
usz burns_done;

fn void pending_reader(void* arg)
{
	char[1] b;
	(void)coro::read(busy_poll_fds[0], &b); // parked until the last burn closes the fd
}

fn void burn(void* arg)
{
	Clock start = clock::now();
	// No yield: the burn holds its worker.
	while ((long)(clock::now() - start) < 60_000_000) continue;
	usz n = atomic::fetch_add(&burns_done, (usz)1);
	burned_on[n] = coro::proc();
	if (n < 3) return;
	coro::close(busy_poll_fds[0])!!;
}

fn void burn_spawner(void* arg)
{
	for (int i = 0; i < 20_000; i++) coro::yield(); // the other worker settles in kevent
	for (int i = 0; i < 4; i++) coro::spawn_ptr(&burn, null)!!;
}

fn void test_poller_takes_cpu_work() @test
{
	assert(posix::pipe(&busy_poll_fds) == 0);
	defer coro::close(busy_poll_fds[1])!!;
	coro::nonblock(busy_poll_fds[0])!!;
	burns_done = 0;
	coro::spawn_ptr(&pending_reader, null)!!;
	coro::spawn_ptr(&burn_spawner, null)!!;
	coro::run(2)!!;
	// Not timed: CPU load from other programs stretches wall time. If the poller never helped, one
	// worker ran all 4.
	int helped;
	foreach (p : burned_on) if (p != burned_on[0]) helped++;
	assert(helped > 0, "one worker ran all 4 burns");
}

// --- programs started by ours get SIGPIPE's default back (an ignored SIGPIPE would be inherited) ---

fn void test_child_dies_of_sigpipe() @test
{
	assert(libc::system("kill -PIPE $$; exit 0") != 0, "the child shell survived SIGPIPE");
}
