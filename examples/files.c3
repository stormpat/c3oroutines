<*
 blocking(): file I/O can't be polled, so it runs on a pool thread while the task is parked.
 A ticker task keeps running on the single worker meanwhile.
 Run: c3c compile-run --libdir . --lib coro examples/files.c3
*>
module files;
import std::io, std::io::file, std::thread, coro;

const String PATH = "files_example.txt";

bool done;

struct Load
{
	usz size;
}

// Runs on a pool thread: a plain thread, so no channels or yield in here.
fn void load(void* arg)
{
	Load* l = arg;
	file::save(PATH, "hello from a pool thread\n")!!;
	thread::sleep_ms(50); // stands in for a slow disk
	char[] data = file::load(mem, PATH)!!;
	defer free(data);
	l.size = data.len;
}

fn void loader(void* arg)
{
	Load l;
	coro::blocking(&load, &l);
	done = true;
	io::printfn("\nloaded %d bytes", l.size);
}

fn void ticker(void* arg)
{
	while (!done)
	{
		io::print("tick ");
		coro::sleep_ms(10);
	}
}

fn void main()
{
	coro::spawn_ptr(&loader, null)!!;
	coro::spawn_ptr(&ticker, null)!!;
	coro::run(1)!!;
	(void)file::delete(PATH);
}
