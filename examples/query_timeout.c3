<*
 A timeout on a blocking call, like a slow SQL query through a C client library. Deadlines only reach
 fds the poller watches, not a call blocking inside a pool thread, so the handler times out its wait on
 a channel instead. The query itself can't be stopped: it finishes in the background, and run()
 returns after it. Times are short to keep `make examples` quick; a real handler might wait 5 s.
 Run: c3c compile-run --libdir . --lib coro examples/query_timeout.c3
*>
module query_timeout;
import std::io, std::thread, coro, coro::chan;

// Stands in for mysql_query(): holds its thread for 2 s.
fn void slow_query(void* arg) => thread::sleep_ms(2000);

fn void run_query(Chan{int}* done)
{
	coro::blocking(&slow_query, null);
	done.send(1); // done has room for 1: this doesn't park when nobody waits any more
	io::printn("query finished in the background");
}

fn void handler(Chan{int}* done)
{
	coro::spawn(&run_query, done)!!;
	if (catch err = done.recv_timeout(1000))
	{
		io::printfn("query timed out after 1 s (%s)", err);
		return;
	}
	io::printn("query done");
}

fn void main()
{
	// Here, not in handler(): run_query() still sends on it after handler() has given up.
	Chan{int} done;
	done.init(1)!!;
	defer done.free();
	coro::spawn(&handler, &done)!!;
	coro::run()!!; // returns once the query finishes too: a pool thread can't be stopped
}
