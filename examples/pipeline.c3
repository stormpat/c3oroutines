<*
 Channels: numbers -> squarer -> printer. Each stage closes its output when done, and the next one
 stops when recv() fails with CHANNEL_CLOSED. One unbuffered and one buffered channel.
 Run: c3c compile-run --libdir . --lib coro examples/pipeline.c3
*>
module pipeline;
import std::io, coro, coro::chan;

fn void generate(Chan{int}* out)
{
	for (int i = 1; i <= 10; i++) out.send(i);
	out.close();
}

fn void square(Chan{int}* in, Chan{int}* out)
{
	while (try n = in.recv()) out.send(n * n);
	out.close();
}

fn void print(Chan{int}* in)
{
	int sum;
	while (try s = in.recv())
	{
		io::printf("%d ", s);
		sum += s;
	}
	io::printfn("\nsum %d", sum);
}

fn void main()
{
	// main's locals live until run() returns, so the tasks may point at them.
	Chan{int} numbers;
	numbers.init()!!; // unbuffered: send waits for a receiver
	defer numbers.free();
	Chan{int} squares;
	squares.init(4)!!; // buffered: send waits only when 4 values are queued
	defer squares.free();
	coro::spawn(&generate, &numbers)!!;
	coro::spawn(&square, &numbers, &squares)!!;
	coro::spawn(&print, &squares)!!;
	coro::run()!!;
}
