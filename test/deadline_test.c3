module deadline_test;
import std::time, std::os::posix, std::net, std::atomic, libc, coro @public; // @public: timer_count

fn long since_ms(Clock start) => (long)(clock::now() - start) / 1_000_000;

fn Clock after_ms(long ms) => clock::now() + time::ms(ms);

// A non-blocking pipe: fds[0] reads, fds[1] writes.
fn void open_pipe(CInt[2]* fds)
{
	assert(posix::pipe(fds) == 0);
	coro::nonblock((*fds)[0])!!;
	coro::nonblock((*fds)[1])!!;
}

fn void close_pipe(CInt[2]* fds)
{
	coro::close((*fds)[0])!!;
	coro::close((*fds)[1])!!;
}

struct Result
{
	fault err;
	sz n;
	long ms;
}

fn void read_one(CInt fd, Result* r)
{
	Clock start = clock::now();
	char[16] buf;
	sz? n = coro::read(fd, &buf);
	r.ms = since_ms(start);
	if (catch err = n)
	{
		r.err = err;
		return;
	}
	r.n = n;
}

fn void write_later(CInt fd, long ms)
{
	coro::sleep_ms(ms);
	coro::write(fd, "hi")!!;
}

fn void test_read_times_out() @test
{
	CInt[2] fds;
	open_pipe(&fds);
	defer close_pipe(&fds);
	Result r;
	Clock start = clock::now(); // not r.ms: the task may start well after the deadline is set
	coro::set_read_deadline(fds[0], start + time::ms(20));
	coro::spawn(&read_one, fds[0], &r)!!;
	coro::run()!!;
	assert(r.err == coro::TIMEOUT, "got %s", r.err);
	long ms = since_ms(start);
	assert(ms >= 20 && ms < 1000, "took %d ms", ms);
}

fn void test_data_before_deadline() @test
{
	CInt[2] fds;
	open_pipe(&fds);
	defer close_pipe(&fds);
	Result r;
	coro::set_read_deadline(fds[0], after_ms(500));
	coro::spawn(&read_one, fds[0], &r)!!;
	coro::spawn(&write_later, fds[1], 5)!!;
	Clock start = clock::now();
	coro::run()!!;
	assert(!r.err && r.n == 2, "got %s, %d bytes", r.err, r.n);
	assert(r.ms < 400);
	// The fd's deadline timer outlives the read, but must not keep run() going until it fires.
	assert(since_ms(start) < 400, "run() took %d ms", since_ms(start));
}

fn void test_past_deadline_fails_at_once() @test
{
	CInt[2] fds;
	open_pipe(&fds);
	defer close_pipe(&fds);
	Result r;
	coro::set_deadline(fds[0], clock::now());
	coro::spawn(&read_one, fds[0], &r)!!;
	coro::run()!!;
	assert(r.err == coro::TIMEOUT);
}

// One deadline for several reads: the second read gets what is left of it.
fn void read_twice(CInt fd, Result* r)
{
	read_one(fd, r);
	if (r.err) return;
	read_one(fd, r);
}

fn void test_deadline_spans_reads() @test
{
	CInt[2] fds;
	open_pipe(&fds);
	defer close_pipe(&fds);
	Result r;
	Clock start = clock::now();
	coro::set_read_deadline(fds[0], after_ms(40));
	coro::spawn(&read_twice, fds[0], &r)!!;
	coro::spawn(&write_later, fds[1], 20)!!;
	coro::run()!!;
	assert(r.err == coro::TIMEOUT);
	long ms = since_ms(start);
	assert(ms >= 35 && ms < 1000, "took %d ms", ms);
}

fn void clear_later(CInt fd)
{
	coro::sleep_ms(5);
	coro::set_read_deadline(fd, (Clock)0);
}

fn void test_clear_deadline_of_waiting_read() @test
{
	CInt[2] fds;
	open_pipe(&fds);
	defer close_pipe(&fds);
	Result r;
	coro::set_read_deadline(fds[0], after_ms(200)); // wide: run() starts its threads inside this time
	coro::spawn(&read_one, fds[0], &r)!!;
	coro::spawn(&clear_later, fds[0])!!;
	coro::spawn(&write_later, fds[1], 300)!!;
	coro::run()!!;
	assert(!r.err && r.n == 2, "got %s after %d ms", r.err, r.ms);
}

fn void extend_later(CInt fd)
{
	coro::sleep_ms(5);
	coro::set_read_deadline(fd, after_ms(1000));
}

fn void test_extend_deadline_of_waiting_read() @test
{
	CInt[2] fds;
	open_pipe(&fds);
	defer close_pipe(&fds);
	Result r;
	coro::set_read_deadline(fds[0], after_ms(200)); // wide: run() starts its threads inside this time
	coro::spawn(&read_one, fds[0], &r)!!;
	coro::spawn(&extend_later, fds[0])!!;
	coro::spawn(&write_later, fds[1], 300)!!;
	coro::run()!!;
	assert(!r.err && r.n == 2, "got %s after %d ms", r.err, r.ms);
}

// A read that gets its data in time leaves the fd's deadline timer armed, due at 100 ms.
fn void read_before_deadline(CInt[2]* fds)
{
	coro::set_read_deadline((*fds)[0], after_ms(100));
	coro::spawn(&write_later, (*fds)[1], 5)!!;
	char[16] buf;
	coro::read((*fds)[0], &buf)!!;
}

fn void reuse_fd(Result* r)
{
	CInt[2] fds;
	open_pipe(&fds);
	read_before_deadline(&fds);
	close_pipe(&fds);
	CInt[2] again;
	open_pipe(&again);
	defer close_pipe(&again);
	assert(again[0] == fds[0], "fd %d not reused", fds[0]);
	coro::spawn(&write_later, again[1], 200)!!;
	read_one(again[0], r);
}

// The old fd's timer must not time out a read on the new fd with the same number.
fn void test_reused_fd_ignores_old_timer() @test
{
	Result r;
	coro::spawn(&reuse_fd, &r)!!;
	coro::run()!!;
	assert(!r.err && r.n == 2, "got %s after %d ms", r.err, r.ms);
}

fn void extend_after_read(Result* r)
{
	CInt[2] fds;
	open_pipe(&fds);
	defer close_pipe(&fds);
	read_before_deadline(&fds);
	coro::set_read_deadline(fds[0], after_ms(1000));
	coro::spawn(&write_later, fds[1], 200)!!;
	read_one(fds[0], r);
}

// The timer left from the first read is due before the new deadline: it must not end the second read.
fn void test_leftover_timer_keeps_later_deadline() @test
{
	Result r;
	coro::spawn(&extend_after_read, &r)!!;
	coro::run()!!;
	assert(!r.err && r.n == 2, "got %s after %d ms", r.err, r.ms);
}

// --- a deadline in the past cancels a waiting accept(): the core of a graceful shutdown ---

fn void accept_one(TcpServerSocket* server, Result* r)
{
	Clock start = clock::now();
	TcpSocket? sock = coro::accept(server);
	r.ms = since_ms(start);
	if (catch err = sock)
	{
		r.err = err;
		return;
	}
	coro::close(sock.sock)!!;
}

fn void stop_later(TcpServerSocket* server)
{
	coro::sleep_ms(10);
	coro::set_read_deadline(server.sock, clock::now());
}

fn void test_past_deadline_cancels_accept() @test
{
	foreach (workers : (int[]) { 1, 4 })
	{
		TcpServerSocket server = coro::listen("127.0.0.1", 0)!!;
		Result r;
		coro::spawn(&accept_one, &server, &r)!!;
		coro::spawn(&stop_later, &server)!!;
		coro::run(workers)!!;
		coro::close(server.sock)!!;
		assert(r.err == coro::TIMEOUT, "got %s", r.err);
		assert(r.ms < 1000);
	}
}

// --- write ---

// Not from mem: the task may move to another worker while parked, and free on that thread's mem.
char[1 << 20] big;

fn void write_big(CInt fd, Result* r)
{
	sz? n = coro::write(fd, &big);
	if (catch err = n) r.err = err;
}

fn void test_write_times_out() @test
{
	CInt[2] fds;
	open_pipe(&fds);
	defer close_pipe(&fds);
	Result r;
	coro::set_write_deadline(fds[1], after_ms(20));
	coro::set_read_deadline(fds[1], clock::now()); // the read deadline must not touch writes
	coro::spawn(&write_big, fds[1], &r)!!;
	coro::run()!!;
	assert(r.err == coro::TIMEOUT, "got %s", r.err);
}

// --- deadlines and data racing, on many pipes and workers ---

const int PAIRS = 200;
int raced_ok;
int raced_late;

fn void race_read(CInt fd)
{
	char[4] buf;
	if (try coro::read(fd, &buf))
	{
		atomic::fetch_add(&raced_ok, 1);
		return;
	}
	atomic::fetch_add(&raced_late, 1);
}

fn void race_write(CInt fd, int i)
{
	coro::sleep_ms(i % 5);
	coro::write(fd, "x")!!;
}

fn void race_deadline(CInt fd, int i)
{
	coro::sleep_ms(i % 3);
	coro::set_read_deadline(fd, i % 2 ? clock::now() : after_ms(i % 4));
}

fn void test_deadlines_race_data() @test
{
	CInt[2][PAIRS] fds;
	foreach (&p : fds) open_pipe(p);
	defer foreach (&p : fds) close_pipe(p);
	raced_ok = 0;
	raced_late = 0;
	for (int i = 0; i < PAIRS; i++)
	{
		coro::spawn(&race_read, fds[i][0])!!;
		coro::spawn(&race_write, fds[i][1], i)!!;
		coro::spawn(&race_deadline, fds[i][0], i)!!;
	}
	coro::run(4)!!;
	assert(raced_ok + raced_late == PAIRS);
	assert(@atomic_load(coro::timer_count) == 0);
}

// An fd made non-blocking without nonblock(): the first read registers it, keeping the deadline.
fn void test_deadline_before_implicit_register() @test
{
	CInt[2] fds;
	assert(posix::pipe(&fds) == 0);
	defer close_pipe(&fds);
	foreach (fd : fds) assert(coro::set_nonblock(fd) == 0); // as fcntl() would, without registering
	Result r;
	coro::set_read_deadline(fds[0], after_ms(20));
	coro::spawn(&read_one, fds[0], &r)!!;
	coro::run()!!;
	assert(r.err == coro::TIMEOUT, "got %s", r.err);
}

// A negative fd, say from a failed accept, is ignored: it used to write before the fd array at O2.
fn void test_deadline_on_negative_fd() @test
{
	CInt[2] fds;
	open_pipe(&fds); // so the fd array exists
	defer close_pipe(&fds);
	coro::set_deadline(-1, after_ms(5));
	coro::set_read_deadline(-1, (Clock)0);
	assert(@atomic_load(coro::timer_count) == 0);
}
