<*
 Fan-in, the Go pattern: functions take and return channels. talk() starts a task that sends on its
 channel and closes it; fan_in() starts one forwarding task per input, merges them all into one channel,
 and closes that once every input is closed. The reader ranges over the merged channel until then.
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

// Task arguments outlive the call that spawned them, so they go on the shared heap.
macro Allocator heap() => &allocators::LIBC_ALLOCATOR;

struct Talker
{
	Msgs* out;
	String name;
	long ms;
}

// Like Go's `go talk(out, name)`: sends three messages, one every ms, then closes out.
fn void talk(Msgs* out, String name, long ms)
{
	coro::spawn_ptr(&run_talker, alloc::new(heap(), Talker, { out, name, ms }))!!;
}

fn void run_talker(void* arg)
{
	Talker* t = arg;
	defer alloc::free(heap(), t);
	for (int i = 1; i <= 3; i++)
	{
		coro::sleep_ms(t.ms);
		t.out.send({ t.name, i });
	}
	t.out.close();
}

struct Merge
{
	Msgs* out;
	int open; // inputs not closed yet
}

struct Pipe
{
	Msgs* from;
	Merge* m;
}

// Forwards every input to out, and closes out after the last input closes.
fn void fan_in(Msgs* out, Msgs*[] inputs)
{
	Merge* m = alloc::new(heap(), Merge, { out, (int)inputs.len });
	foreach (in : inputs) coro::spawn_ptr(&forward, alloc::new(heap(), Pipe, { in, m }))!!;
}

fn void forward(void* arg)
{
	Pipe* p = arg;
	defer alloc::free(heap(), p);
	while (try msg = p.from.recv()) p.m.out.send(msg);
	if (atomic::fetch_sub(&p.m.open, 1) > 1) return;
	p.m.out.close();
	alloc::free(heap(), p.m);
}

fn void print_all(void* arg)
{
	Msgs* merged = arg;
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

	talk(&talkers[0], "Ann", 10);
	talk(&talkers[1], "Bob", 25);
	talk(&talkers[2], "Cy", 40);
	fan_in(&merged, { &talkers[0], &talkers[1], &talkers[2] });
	coro::spawn_ptr(&print_all, &merged)!!;
	coro::run()!!;
}
