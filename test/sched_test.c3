module sched_test;
import coro;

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
