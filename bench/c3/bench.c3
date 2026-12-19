<*
 c3oroutines side of bench/run.sh. Each benchmark prints `key value best`, where best is min or max.
 Keep the workloads in step with bench/go/main.go.
*>
module bench;
import std::io, std::time, std::os, std::net::tcp, libc, coro, coro::chan;

fn long fib(long n) => n < 2 ? n : fib(n - 1) + fib(n - 2);

// shortcut: only ru_maxrss is read; the struct just has to be at least as big as the OS's.
struct RUsage
{
	long[4] times; // ru_utime, ru_stime
	long maxrss;
	long[13] rest;
}

extern fn CInt getrusage(CInt who, RUsage* usage);

fn long max_rss_bytes()
{
	RUsage u;
	getrusage(0, &u);
	$if env::DARWIN:
		return u.maxrss;
	$else
		return u.maxrss * 1024;
	$endif
}

// --- memory per parked task ---

const int PARKED = 100_000;
Chan{int} gate;
long parked_rss;

fn void waiter(void* arg) => (void)gate.recv();

fn void park_all(void* arg)
{
	for (int i = 0; i < PARKED; i++) coro::spawn_ptr(&waiter, null)!!;
	coro::sleep_ms(200); // every waiter runs and parks meanwhile
	parked_rss = max_rss_bytes();
	gate.close();
}

fn double mem_kb()
{
	gate.init()!!;
	long before = max_rss_bytes();
	coro::spawn_ptr(&park_all, null)!!;
	coro::run()!!;
	gate.free();
	return (double)(parked_rss - before) / PARKED / 1024;
}

// --- spawn: tasks finish while new ones start ---

const int SPAWNS = 200_000;

fn void noop(void* arg)
{
}

fn void spawner(void* arg)
{
	for (int i = 0; i < SPAWNS; i++)
	{
		coro::spawn_ptr(&noop, null)!!;
		if (i % 100 == 0) coro::yield();
	}
}

fn double spawn_ns()
{
	Clock start = clock::now();
	coro::spawn_ptr(&spawner, null)!!;
	coro::run()!!;
	return (double)(long)start.mark() / SPAWNS;
}

// --- unbuffered channel round trip ---

const int ROUNDS = 500_000;
Chan{int} ping;
Chan{int} pong;

fn void pinger(void* arg)
{
	for (int i = 0; i < ROUNDS; i++)
	{
		ping.send(i);
		(void)pong.recv();
	}
	ping.close();
}

fn void ponger(void* arg)
{
	while (try v = ping.recv()) pong.send(v);
}

fn double ping_ns()
{
	ping.init()!!;
	pong.init()!!;
	Clock start = clock::now();
	coro::spawn_ptr(&ponger, null)!!;
	coro::spawn_ptr(&pinger, null)!!;
	coro::run()!!;
	double ns = (double)(long)start.mark() / ROUNDS;
	ping.free();
	pong.free();
	return ns;
}

// --- many timers ---

const int SLEEPERS = 100_000;

fn void sleeper(void* arg) => coro::sleep_ms(10);

fn long sleep_ms()
{
	Clock start = clock::now();
	for (int i = 0; i < SLEEPERS; i++) coro::spawn_ptr(&sleeper, null)!!;
	coro::run()!!;
	return start.mark().to_ms();
}

// --- CPU work spread over the cores ---

const int FIBS = 32;
long[FIBS] fibs;

fn void fib_task(void* arg)
{
	long* r = arg;
	*r = fib(30);
}

fn long fib_ns(int workers)
{
	Clock start = clock::now();
	for (int i = 0; i < FIBS; i++) coro::spawn_ptr(&fib_task, &fibs[i])!!;
	coro::run(workers)!!;
	return (long)start.mark();
}

// --- TCP echo over localhost ---

const int CLIENTS = 50;
const int ECHOES = 2000;
const int MSG = 32;

TcpServerSocket server;
int port;
TcpSocket[CLIENTS] conns;

fn void echo_conn(void* arg)
{
	TcpSocket* conn = arg;
	defer coro::close(conn.sock)!!;
	char[MSG] buf;
	while (true)
	{
		sz n = coro::read(conn.sock, &buf)!!;
		if (!n) return;
		coro::write(conn.sock, buf[:n])!!;
	}
}

fn void serve(void* arg)
{
	for (int i = 0; i < CLIENTS; i++)
	{
		conns[i] = coro::accept(&server)!!;
		coro::spawn_ptr(&echo_conn, &conns[i])!!;
	}
}

fn void client(void* arg)
{
	TcpSocket sock = coro::connect("127.0.0.1", port)!!;
	defer coro::close(sock.sock)!!;
	char[MSG] msg;
	char[MSG] back;
	for (int r = 0; r < ECHOES; r++)
	{
		coro::write(sock.sock, &msg)!!;
		sz got;
		while (got < MSG) got += coro::read(sock.sock, back[got..])!!;
	}
}

fn double echo_krps()
{
	server = coro::listen("127.0.0.1", 0)!!;
	port = server.local_port()!!;
	Clock start = clock::now();
	coro::spawn_ptr(&serve, null)!!;
	for (int i = 0; i < CLIENTS; i++) coro::spawn_ptr(&client, null)!!;
	coro::run()!!;
	double secs = (double)(long)start.mark() / 1e9;
	coro::close(server.sock)!!;
	return (double)CLIENTS * ECHOES / secs / 1000;
}

fn void main()
{
	// Memory first, while the peak RSS still reflects only this.
	io::printfn("mem_kb %.2f min", mem_kb());
	io::printfn("spawn_ns %.0f min", spawn_ns());
	io::printfn("ping_ns %.0f min", ping_ns());
	io::printfn("sleep_ms %d min", sleep_ms());
	io::printfn("fib_x %.2f max", (double)fib_ns(1) / fib_ns(0));
	io::printfn("echo_krps %.0f max", echo_krps());
}
