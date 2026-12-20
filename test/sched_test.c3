module sched_test;
import std::thread, std::time, std::atomic, coro, coro::chan;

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
	coro::spawn_ptr(&job, &a)!!;
	coro::spawn_ptr(&job, &b)!!;
	coro::spawn_ptr(&job, &c)!!;
	coro::run(1)!!; // one worker: the trace order is deterministic
	assert(trace[:trace_len] == (int[]) { 1, 2, 3, 1, 3, 1 });
	assert(coro::current() == null);
}

Job child = { 9, 2 };

fn void parent(void* arg)
{
	trace[trace_len++] = 8;
	coro::spawn_ptr(&job, &child)!!;
	coro::yield();
	trace[trace_len++] = 8;
}

fn void test_spawn_from_task() @test
{
	trace_len = 0;
	coro::spawn_ptr(&parent, null)!!;
	coro::run(1)!!; // one worker: the trace order is deterministic
	assert(trace[:trace_len] == (int[]) { 8, 9, 8, 9 });
}

fn void test_run_with_nothing_queued() @test
{
	coro::run()!!;
}

// --- work stealing ---

int holding;
int peak_holding;

fn void hold_worker(void* arg)
{
	atomic::fetch_max(&peak_holding, atomic::fetch_add(&holding, 1) + 1);
	thread::sleep_ms(30); // std sleep: holds its worker
	atomic::fetch_sub(&holding, 1);
}

fn void spawn_holders(void* arg)
{
	for (int i = 0; i < 4; i++) coro::spawn_ptr(&hold_worker, null)!!;
}

// Spawned inside a task, all four land on one worker's queue; the others must steal them to overlap.
// Counted, not timed: on a busy machine waking the thieves can take longer than any time limit allows.
fn void test_idle_workers_steal() @test
{
	peak_holding = 0;
	coro::spawn_ptr(&spawn_holders, null)!!;
	coro::run(4)!!;
	assert(peak_holding >= 2, "holders never overlapped"); // 1 without stealing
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
	coro::spawn_ptr(&ping_until_bystander, null)!!;
	coro::spawn_ptr(&pong_back, null)!!;
	coro::spawn_ptr(&bystander, null)!!;
	coro::run(1)!!;
	ping.free();
	pong.free();
	assert(bystander_done);
}

// A stack size of 0 or less fails instead of crashing the task later.
fn void test_bad_stack_size() @test
{
	assert(@catch(coro::spawn_ptr(&noop_task, null, 0)));
	assert(@catch(coro::spawn_ptr(&noop_task, null, -1)));
	assert(@catch(coro::spawn_ptr(&noop_task, null, sz::max)) == vm::INVALID_ARGS);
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
	coro::spawn_ptr(&raw_host, null)!!;
	coro::run(1)!!;
	assert(raw_naps == 2);
}

fn void sleep_past() => coro::sleep_ms(-10_000_000_000_000);

// A huge negative sleep returns at once, as in Go, instead of wrapping into the far future.
fn void test_negative_sleep_returns() @test
{
	coro::spawn(&sleep_past)!!;
	Clock start = clock::now();
	coro::run(1)!!;
	assert(start.mark().to_ms() < 1000);
}
