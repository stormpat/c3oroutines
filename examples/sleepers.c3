<*
 sleep_ms() parks the task, not the thread: 10,000 tasks each sleep 100 ms on 2 workers, and the
 whole run takes about 100 ms, not 10,000 x 100 ms.
 Run: c3c compile-run --libdir . --lib coro examples/sleepers.c3
*>
module sleepers;
import std::io, std::time, coro;

const int TASKS = 10_000;

fn void nap(void* arg) => coro::sleep_ms(100);

fn void main()
{
	Clock start = clock::now();
	for (int i = 0; i < TASKS; i++) coro::spawn_ptr(&nap, null)!!;
	coro::run(2)!!;
	io::printfn("%d tasks slept 100 ms each in %d ms", TASKS, start.mark().to_ms());
}
