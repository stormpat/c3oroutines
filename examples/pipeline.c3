<*
 Channels: numbers -> squarer -> printer. Each stage closes its output when done, and the next one
 stops when recv() fails with CHANNEL_CLOSED. One unbuffered and one buffered channel.
 Run: c3c compile-run --libdir . --lib coro examples/pipeline.c3
*>
module pipeline;
import std::io, coro, coro::chan;

Chan{int} numbers;
Chan{int} squares;

fn void generate(void* arg)
{
	for (int i = 1; i <= 10; i++) numbers.send(i);
	numbers.close();
}

fn void square(void* arg)
{
	while (try n = numbers.recv()) squares.send(n * n);
	squares.close();
}

fn void print(void* arg)
{
	int sum;
	while (try s = squares.recv())
	{
		io::printf("%d ", s);
		sum += s;
	}
	io::printfn("\nsum %d", sum);
}

fn void main()
{
	numbers.init()!!; // unbuffered: send waits for a receiver
	defer numbers.free();
	squares.init(4)!!; // buffered: send waits only when 4 values are queued
	defer squares.free();
	coro::spawn_ptr(&generate, null)!!;
	coro::spawn_ptr(&square, null)!!;
	coro::spawn_ptr(&print, null)!!;
	coro::run()!!;
}
