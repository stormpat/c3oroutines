<*
 Tasks: spawn() queues them, run() drives them on worker threads until all are done.
 yield() hands the worker to the next task. With one worker the order is fixed.
 Run: c3c compile-run --libdir . --lib coro examples/tasks.c3
*>
module tasks;
import std::io, coro;

// Globals: a task's arg must outlive the code that spawned it, and spawner() returns first.
String[3] names = { "a", "b", "c" };

fn void count(void* arg)
{
	String name = *(String*)arg;
	for (int i = 1; i <= 3; i++)
	{
		io::printf("%s%d ", name, i);
		coro::yield();
	}
}

// A task may spawn more tasks; this one asks for a bigger stack than the 64 KB default.
fn void spawner(void* arg)
{
	coro::spawn_ptr(&count, &names[2], 256 * 1024)!!;
}

fn void main()
{
	coro::spawn_ptr(&count, &names[0])!!;
	coro::spawn_ptr(&count, &names[1])!!;
	coro::spawn_ptr(&spawner, null)!!;
	coro::run(1)!!; // 0, the default, is one worker per CPU
	io::printn();
}
