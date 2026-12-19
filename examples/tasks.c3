<*
 Tasks: spawn() queues them, run() drives them on worker threads until all are done.
 yield() hands the worker to the next task. With one worker the order is fixed.
 Run: c3c compile-run --libdir . --lib coro examples/tasks.c3
*>
module tasks;
import std::io, coro;

fn void count(String name)
{
	for (int i = 1; i <= 3; i++)
	{
		io::printf("%s%d ", name, i);
		coro::yield();
	}
}

// A task may spawn more tasks. spawner() runs on a 256 KB stack, which only spawn_ptr() can ask for.
fn void spawner(void* arg)
{
	coro::spawn(&count, "c")!!;
}

fn void main()
{
	coro::spawn(&count, "a")!!; // the args are copied, like Go's `go count("a")`
	coro::spawn(&count, "b")!!;
	coro::spawn_ptr(&spawner, null, 256 * 1024)!!;
	coro::run(1)!!; // 0, the default, is one worker per CPU
	io::printn();
}
