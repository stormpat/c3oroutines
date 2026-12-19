<*
 Deadlock detection: when every task left is parked, run() returns DEADLOCK instead of hanging.
 The tasks stay parked, so waking one (here: closing its channel) and calling run() again finishes them.
 Run: c3c compile-run --libdir . --lib coro examples/deadlock.c3
*>
module deadlock;
import std::io, coro, coro::chan;

Chan{int} never;

fn void waiter(void* arg)
{
	if (catch err = never.recv()) io::printfn("waiter woke up: %s", err);
}

fn void main()
{
	never.init()!!;
	defer never.free();
	coro::spawn_ptr(&waiter, null)!!;
	if (catch err = coro::run()) io::printfn("run() returned %s", err);
	never.close();
	coro::run()!!;
}
