module blocking_test;
import std::io, std::thread, std::time, std::os::posix, std::atomic, libc, coro, coro::chan;

// coro::blocking() moves a call that would hold the worker onto a pool thread.

int sleeping;
int most_sleeping;

fn void std_sleep(void* arg)
{
	atomic::fetch_max(&most_sleeping, atomic::fetch_add(&sleeping, 1) + 1);
	thread::sleep_ms(30);
	atomic::fetch_sub(&sleeping, 1);
}

fn void offloaded_nap(void* arg) => coro::blocking(&std_sleep, null);

fn void test_blocking_sleeps_overlap_on_one_worker() @test
{
	most_sleeping = 0;
	for (int i = 0; i < 8; i++) coro::spawn_ptr(&offloaded_nap, null)!!;
	coro::run(1)!!;
	// Counted, not timed: CPU load from other programs stretches wall time. 1 if they held the worker.
	assert(most_sleeping > 1, "no two offloaded sleeps overlapped");
}

int calls;

fn void count_call(void* arg) => calls++;

fn void test_blocking_outside_task_runs_inline() @test
{
	calls = 0;
	coro::blocking(&count_call, null);
	assert(calls == 1);
}

// The only task is offloaded: the worker must wait for it, not report a deadlock or finish early.
fn void test_offloaded_task_is_not_a_deadlock() @test
{
	foreach (workers : (int[]) { 1, 4 })
	{
		Clock start = clock::now();
		coro::spawn_ptr(&offloaded_nap, null)!!;
		coro::run(workers)!!;
		assert(start.mark().to_ms() >= 30);
	}
}

// --- a task keeps running CPU work while another waits on a blocking call ---

bool sleep_done;
int spins;

fn void sleep_then_flag(void* arg)
{
	coro::blocking(&std_sleep, null);
	sleep_done = true;
}

fn void spin_until_flag(void* arg)
{
	while (!sleep_done)
	{
		spins++;
		coro::yield();
	}
}

fn void test_worker_stays_free_during_blocking_call() @test
{
	sleep_done = false;
	spins = 0;
	coro::spawn_ptr(&sleep_then_flag, null)!!;
	coro::spawn_ptr(&spin_until_flag, null)!!;
	coro::run(1)!!;
	assert(spins > 100, "spinner only ran %d times", spins);
}

// --- plain blocking libc read on a pipe, on one worker (hangs without blocking()) ---

const int CHUNKS = 50;
const int CHUNK_SIZE = 64;

CInt[2] fds;
long pipe_sum;

struct ReadCall
{
	char[100] buf;
	sz n;
}

fn void read_call(void* arg)
{
	ReadCall* r = arg;
	r.n = libc::read(fds[0], &r.buf, r.buf.len);
}

fn void pipe_reader(void* arg)
{
	ReadCall r;
	while (true)
	{
		coro::blocking(&read_call, &r);
		if (r.n <= 0) break;
		foreach (c : r.buf[:r.n]) pipe_sum += c;
	}
	libc::close(fds[0]);
}

fn void pipe_writer(void* arg)
{
	char[CHUNK_SIZE] chunk;
	for (int i = 0; i < CHUNKS; i++)
	{
		chunk[..] = (char)i;
		assert(libc::write(fds[1], &chunk, chunk.len) == chunk.len);
		coro::yield();
	}
	libc::close(fds[1]);
}

fn void test_blocking_pipe_read_on_one_worker() @test
{
	assert(posix::pipe(&fds) == 0);
	pipe_sum = 0;
	coro::spawn_ptr(&pipe_reader, null)!!;
	coro::spawn_ptr(&pipe_writer, null)!!;
	coro::run(1)!!;
	assert(pipe_sum == (long)CHUNK_SIZE * CHUNKS * (CHUNKS - 1) / 2);
}

// --- file I/O offloaded, results through a channel, mixed with timers ---

const int FILES = 24;

struct FileJob
{
	int id;
	long value;
	long back;
}

FileJob[FILES] file_jobs;
Chan{long} results;

fn void save_and_load(void* arg)
{
	FileJob* job = arg;
	char[64] name_buf;
	String name = (String)io::bprintf(&name_buf, "out/blocking_test_%d.bin", job.id)!!;
	file::save(name, ((char*)&job.value)[:long::size])!!;
	char[long::size] back;
	file::load_buffer(name, &back)!!;
	file::delete(name)!!;
	job.back = bitcast(back, long);
}

fn void file_task(void* arg)
{
	FileJob* job = arg;
	coro::sleep_ms(job.id % 4);
	coro::blocking(&save_and_load, job);
	results.send(job.back);
}

fn void test_file_io_offloaded() @test
{
	foreach (workers : (int[]) { 1, 4 })
	{
		results.init(FILES)!!;
		long expected;
		for (int i = 0; i < FILES; i++)
		{
			file_jobs[i] = { .id = i, .value = (long)i * 1_000_003 };
			expected += file_jobs[i].value;
			coro::spawn_ptr(&file_task, &file_jobs[i])!!;
		}
		coro::run(workers)!!;
		long total;
		for (int i = 0; i < FILES; i++) total += results.recv()!!;
		results.free();
		assert(total == expected);
	}
}
