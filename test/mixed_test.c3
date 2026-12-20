module mixed_test;
import std::io, std::thread, std::time, std::os::posix, std::atomic, libc, coro, coro::chan;

// std sleep and plain libc read/write hold their worker thread (coro::sleep_ms/read/write don't).
// These tests pin down that behaviour and mix it with CPU work and channels.

fn long fib(long n) => n < 2 ? n : fib(n - 1) + fib(n - 2);

// --- std sleep ---

int napping;
int most_napping;

fn void nap(void* arg)
{
	atomic::fetch_max(&most_napping, atomic::fetch_add(&napping, 1) + 1);
	thread::sleep_ms(30);
	atomic::fetch_sub(&napping, 1);
}

// The most naps that overlapped. Counted, not timed: CPU load from other programs stretches wall time.
fn int naps_at_once(int tasks, int workers)
{
	most_napping = 0;
	for (int i = 0; i < tasks; i++) coro::spawn_ptr(&nap, null)!!;
	coro::run(workers)!!;
	return most_napping;
}

fn void test_blocking_sleep_uses_workers() @test
{
	assert(naps_at_once(4, 4) > 1, "no two workers slept at once");
	assert(naps_at_once(4, 1) == 1); // each sleep blocks the only worker
}

Chan{int} late;
int got;

fn void late_sender(void* arg)
{
	thread::sleep_ms(20);
	late.send(42);
}

fn void early_receiver(void* arg) => got = late.recv()!!;

// While the sender sleeps it counts as running, so the parked receiver is not a deadlock.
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

// --- files mixed with CPU work ---

const int FILE_TASKS = 16;

struct FileJob
{
	int id;
}

FileJob[FILE_TASKS] file_jobs;
Chan{long} file_results;

fn long file_value(int id) => fib(18 + (long)id % 6);

// Computes, writes the result to its own file, yields and sleeps, then reads it back.
fn void file_task(void* arg)
{
	FileJob* job = arg;
	long v = file_value(job.id);
	char[64] name_buf;
	String name = (String)io::bprintf(&name_buf, "out/mixed_test_%d.bin", job.id)!!;
	file::save(name, ((char*)&v)[:long::size])!!;
	coro::yield();
	thread::sleep_ms(job.id % 3);
	char[long::size] back;
	file::load_buffer(name, &back)!!;
	file::delete(name);
	file_results.send(bitcast(back, long));
}

fn void test_file_io_mixed_with_cpu() @test
{
	file_results.init(FILE_TASKS)!!;
	defer file_results.free();
	for (int i = 0; i < FILE_TASKS; i++)
	{
		file_jobs[i].id = i;
		coro::spawn_ptr(&file_task, &file_jobs[i])!!;
		coro::spawn_ptr(&nap, null)!!;
	}
	coro::run()!!;
	long total;
	long expected;
	for (int i = 0; i < FILE_TASKS; i++)
	{
		total += file_results.recv()!!;
		expected += file_value(i);
	}
	assert(total == expected);
}

// --- a pipe between two tasks ---

const int CHUNKS = 50;
const int CHUNK_SIZE = 64;

CInt[2] fds;
long pipe_sum;

fn void pipe_writer(void* arg)
{
	char[CHUNK_SIZE] chunk;
	for (int i = 0; i < CHUNKS; i++)
	{
		chunk[..] = (char)i;
		assert(libc::write(fds[1], &chunk, chunk.len) == chunk.len);
		if (i % 10 == 0) thread::sleep_ms(1);
		coro::yield();
	}
	libc::close(fds[1]);
}

fn void pipe_reader(void* arg)
{
	char[100] buf; // not a multiple of the chunk size, so reads and writes don't line up
	while (true)
	{
		sz n = libc::read(fds[0], &buf, buf.len);
		if (n <= 0) break;
		foreach (c : buf[:n]) pipe_sum += c;
	}
	libc::close(fds[0]);
}

// Plain libc read() blocks the reader's worker, so this needs a second worker for the writer.
// With one worker it would hang; coro::read() parks instead (see poll_test).
fn void test_pipe_between_tasks() @test
{
	assert(posix::pipe(&fds) == 0);
	pipe_sum = 0;
	coro::spawn_ptr(&pipe_reader, null)!!;
	coro::spawn_ptr(&pipe_writer, null)!!;
	coro::run(2)!!;
	assert(pipe_sum == (long)CHUNK_SIZE * CHUNKS * (CHUNKS - 1) / 2);
}

// --- a CPU -> "I/O" -> consumer pipeline under load ---

const int PRODUCERS = 4;
const int MIDDLE = 3;
const int ITEMS = 200;

Chan{long} raw;
Chan{long} cooked;
Chan{int} producers_done;
Chan{int} middle_done;
long pipeline_sum;

fn void cpu_stage(void* arg)
{
	for (int i = 0; i < ITEMS; i++) raw.send(fib((long)i % 15));
	producers_done.send(1);
}

fn void io_stage(void* arg)
{
	int n;
	while (try v = raw.recv())
	{
		if (++n % 50 == 0) thread::sleep_ms(1);
		cooked.send(v * 2);
	}
	middle_done.send(1);
}

fn void close_after(void* arg)
{
	for (int i = 0; i < PRODUCERS; i++) producers_done.recv()!!;
	raw.close();
	for (int i = 0; i < MIDDLE; i++) middle_done.recv()!!;
	cooked.close();
}

fn void sum_stage(void* arg)
{
	while (try v = cooked.recv()) pipeline_sum += v;
}

fn void test_pipeline_cpu_io_mix() @test
{
	long per_producer;
	for (int i = 0; i < ITEMS; i++) per_producer += fib((long)i % 15);
	for (int round = 0; round < 5; round++)
	{
		raw.init()!!;
		cooked.init(8)!!;
		producers_done.init()!!;
		middle_done.init()!!;
		pipeline_sum = 0;
		coro::spawn_ptr(&sum_stage, null)!!;
		for (int i = 0; i < MIDDLE; i++) coro::spawn_ptr(&io_stage, null)!!;
		for (int i = 0; i < PRODUCERS; i++) coro::spawn_ptr(&cpu_stage, null)!!;
		coro::spawn_ptr(&close_after, null)!!;
		coro::run()!!;
		raw.free();
		cooked.free();
		producers_done.free();
		middle_done.free();
		assert(pipeline_sum == 2 * PRODUCERS * per_producer);
	}
}
