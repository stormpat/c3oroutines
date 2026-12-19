module sched_test;
import std::thread, std::time, coro, coro::chan;

int[16] trace;
usz trace_len;

struct Job
{
	int id;
	int steps;
}

// Logs id once per step; a task's last step is its last log entry.
fn void job(void* arg)
{
	Job* j = arg;
	for (int i = 0; i < j.steps; i++)
	{
		trace[trace_len++] = j.id;
		coro::yield();
	}
}

fn void test_round_robin() @test
{
	trace_len = 0;
	Job a = { 1, 3 };
	Job b = { 2, 1 };
	Job c = { 3, 2 };
	coro::spawn(&job, &a)!!;
	coro::spawn(&job, &b)!!;
	coro::spawn(&job, &c)!!;
	coro::run(1)!!; // one worker: the trace order is deterministic
	assert(trace[:trace_len] == (int[]) { 1, 2, 3, 1, 3, 1 });
	assert(coro::current() == null);
}

Job child = { 9, 2 };

fn void parent(void* arg)
{
	trace[trace_len++] = 8;
	coro::spawn(&job, &child)!!;
	coro::yield();
	trace[trace_len++] = 8;
}

fn void test_spawn_from_task() @test
{
	trace_len = 0;
	coro::spawn(&parent, null)!!;
	coro::run(1)!!; // one worker: the trace order is deterministic
	assert(trace[:trace_len] == (int[]) { 8, 9, 8, 9 });
}

fn void test_run_with_nothing_queued() @test
{
	coro::run()!!;
}

// --- work stealing ---

fn void hold_worker(void* arg) => thread::sleep_ms(30); // std sleep: holds its worker

fn void spawn_holders(void* arg)
{
	for (int i = 0; i < 4; i++) coro::spawn(&hold_worker, null)!!;
}

// Spawned inside a task, all four land on one worker's queue; the others must steal them to overlap.
fn void test_idle_workers_steal() @test
{
	Clock start = clock::now();
	coro::spawn(&spawn_holders, null)!!;
	coro::run(4)!!;
	long ms = start.mark().to_ms();
	assert(ms < 55, "4 holders took %d ms", ms); // 60 ms on 2 workers, 120 ms on one
}

// Two tasks readying each other go through the worker's next slot; a third task must still get turns.
Chan{int} ping;
Chan{int} pong;
bool bystander_done;

fn void ping_until_bystander(void* arg)
{
	while (!bystander_done)
	{
		ping.send(1);
		pong.recv()!!;
	}
	ping.close();
}

fn void pong_back(void* arg)
{
	while (try v = ping.recv()) pong.send(v);
}

fn void bystander(void* arg)
{
	for (int i = 0; i < 3; i++) coro::yield();
	bystander_done = true;
}

fn void test_next_slot_does_not_starve_queue() @test
{
	ping.init()!!;
	pong.init()!!;
	bystander_done = false;
	coro::spawn(&ping_until_bystander, null)!!;
	coro::spawn(&pong_back, null)!!;
	coro::spawn(&bystander, null)!!;
	coro::run(1)!!;
	ping.free();
	pong.free();
	assert(bystander_done);
}

// A stack size of 0 or less fails instead of crashing the task later.
fn void test_bad_stack_size() @test
{
	assert(@catch(coro::spawn(&noop_task, null, 0)));
	assert(@catch(coro::spawn(&noop_task, null, -1)));
}

fn void noop_task(void* arg)
{
}

// A raw Coro inside a task isn't a task: sleep_ms() there sleeps the thread instead of parking.
int raw_naps;

fn void raw_nap(void* arg)
{
	coro::sleep_ms(5);
	raw_naps++;
}

fn void raw_host(void* arg)
{
	Coro inner;
	inner.init(&raw_nap, null)!!;
	defer inner.free();
	inner.resume();
	assert(inner.is_done());
	coro::sleep_ms(5);
	raw_naps++;
}

fn void test_raw_coro_inside_task_sleeps() @test
{
	raw_naps = 0;
	coro::spawn(&raw_host, null)!!;
	coro::run(1)!!;
	assert(raw_naps == 2);
}
