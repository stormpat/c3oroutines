<*
 Chan.recv_timeout: a watcher reads a worker's heartbeats and gives up once they stop. The worker never
 closes the channel, so a plain recv() would wait forever and run() would report a deadlock.
 Run: c3c compile-run --libdir . --lib coro examples/timeout.c3
*>
module timeout;
import std::io, coro, coro::chan;

fn void worker(Chan{int}* beats)
{
	for (int i = 1; i <= 5; i++)
	{
		coro::sleep_ms(10);
		beats.send(i);
	}
	// Hangs up without a close, like a peer that crashed.
}

fn void watcher(Chan{int}* beats)
{
	while (true)
	{
		int? beat = beats.recv_timeout(100);
		if (catch err = beat)
		{
			io::printfn("no beat for 100 ms (%s), giving up", err);
			return;
		}
		io::printfn("beat %d", beat);
	}
}

fn void main()
{
	Chan{int} beats;
	beats.init()!!;
	defer beats.free();
	coro::spawn(&worker, &beats)!!;
	coro::spawn(&watcher, &beats)!!;
	coro::run()!!;
}
