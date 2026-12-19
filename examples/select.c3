<*
 coro::select: one task waits on two channels at once, and on a timeout. A fast and a slow worker report
 results; the collector takes whichever comes first, and gives up when both have gone quiet.
 Run: c3c compile-run --libdir . --lib coro examples/select.c3
*>
module select;
import std::io, coro, coro::chan;

Chan{int} fast;
Chan{String} slow;

fn void fast_worker(void* arg)
{
	for (int i = 1; i <= 4; i++)
	{
		coro::sleep_ms(10);
		fast.send(i);
	}
}

fn void slow_worker(void* arg)
{
	foreach (word : (String[]) { "tick", "tock" })
	{
		coro::sleep_ms(25);
		slow.send(word);
	}
}

fn void collector(void* arg)
{
	while (true)
	{
		int n;
		String word;
		sz? i = coro::select_timeout(100, fast.recv_case(&n), slow.recv_case(&word));
		if (catch err = i)
		{
			io::printfn("quiet for 100 ms (%s), done", err);
			return;
		}
		if (i == 0) io::printfn("fast %d", n);
		if (i == 1) io::printfn("slow %s", word);
	}
}

fn void main()
{
	fast.init()!!;
	defer fast.free();
	slow.init()!!;
	defer slow.free();
	coro::spawn_ptr(&fast_worker, null)!!;
	coro::spawn_ptr(&slow_worker, null)!!;
	coro::spawn_ptr(&collector, null)!!;
	coro::run()!!;
}
