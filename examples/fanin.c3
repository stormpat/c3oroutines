<*
 Fan-in, the Go pattern: functions take and return channels. Each talker task sends on its own channel
 and closes it; fan_in() starts one forwarding task per input, merges them all into one channel, and
 closes that once every input is closed. The reader ranges over the merged channel until then.
 Run: c3c compile-run --libdir . --lib coro examples/fanin.c3
*>
module fanin;
import std::io, std::atomic, coro, coro::chan;

alias Msgs = Chan{Msg};

struct Msg
{
	String from;
	int n;
}

// Sends three messages, one every ms, then closes out.
fn void talker(Msgs* out, String name, long ms)
{
	for (int i = 1; i <= 3; i++)
	{
		coro::sleep_ms(ms);
		out.send({ name, i });
	}
	out.close();
}

// Shared by fan_in()'s forwarders. Outlives fan_in(), so it goes on the libc heap: a task may free it on
// another thread than the one that made it.
struct Merge
{
	Msgs* out;
	int open; // inputs not closed yet
}

macro Allocator heap() => &allocators::LIBC_ALLOCATOR;

// Forwards every input to out, and closes out after the last input closes.
fn void fan_in(Msgs* out, Msgs*[] inputs)
{
	Merge* m = alloc::new(heap(), Merge, { out, (int)inputs.len });
	foreach (in : inputs) coro::spawn(&forward, in, m)!!;
}

fn void forward(Msgs* from, Merge* m)
{
	while (try msg = from.recv()) m.out.send(msg);
	if (atomic::fetch_sub(&m.open, 1) > 1) return;
	m.out.close();
	alloc::free(heap(), m);
}

fn void print_all(Msgs* merged)
{
	while (try msg = merged.recv()) io::printfn("%s %d", msg.from, msg.n);
	io::printn("all inputs closed");
}

fn void main()
{
	// main's locals live until run() returns, so tasks may use them.
	Msgs[3] talkers;
	Msgs merged;
	foreach (&ch : talkers) ch.init()!!;
	merged.init()!!;
	defer
	{
		foreach (&ch : talkers) ch.free();
		merged.free();
	}

	coro::spawn(&talker, &talkers[0], "Ann", 10)!!;
	coro::spawn(&talker, &talkers[1], "Bob", 25)!!;
	coro::spawn(&talker, &talkers[2], "Cy", 40)!!;
	fan_in(&merged, { &talkers[0], &talkers[1], &talkers[2] });
	coro::spawn(&print_all, &merged)!!;
	coro::run()!!;
}
