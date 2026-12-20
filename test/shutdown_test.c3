module shutdown_test;
import std::time, std::net::tcp, std::atomic, libc, std::os::posix, coro;

// The whole graceful shutdown, as in examples/graceful.c3: a signal stops accept() with a past deadline,
// open connections get a grace deadline, and run() returns once the last one has closed.

const long GRACE_MS = 100;

struct Server
{
	TcpServerSocket listener;
	Lock lock; // guards open, conns and stop_at
	CInt[8] open; // not a List: its memory would be freed on another worker than the one that made it
	int conns;
	Clock stop_at;
	fault accept_err;
	int timed_out;
}

struct Client
{
	int port;
	bool echoed;
	long closed_after_ms; // from the signal until the server closed the connection
	bool late_refused;
}

fn void handle(Server* s, TcpSocket conn)
{
	CInt fd = conn.sock;
	s.lock.lock();
	s.open[s.conns++] = fd;
	if (s.stop_at) coro::set_deadline(fd, s.stop_at);
	s.lock.unlock();
	defer (void)coro::close(fd);
	char[64] buf;
	while (true)
	{
		sz? n = coro::read(fd, &buf);
		if (catch err = n)
		{
			if (err == coro::TIMEOUT) atomic::fetch_add(&s.timed_out, 1);
			return;
		}
		if (!n || @catch(coro::write(fd, buf[:n]))) return;
	}
}

fn void accept_loop(Server* s)
{
	while (true)
	{
		TcpSocket? conn = coro::accept(&s.listener);
		if (catch err = conn)
		{
			s.accept_err = err;
			(void)coro::close(s.listener.sock);
			return;
		}
		coro::spawn(&handle, s, conn)!!;
	}
}

fn void stop_on_signal(Server* s)
{
	coro::wait_signal(libc::SIGUSR1)!!;
	coro::set_read_deadline(s.listener.sock, clock::now());
	s.lock.lock();
	defer s.lock.unlock();
	s.stop_at = clock::now() + time::ms(GRACE_MS);
	foreach (fd : s.open[:s.conns]) coro::set_deadline(fd, s.stop_at);
}

// Connects, gets an echo, signals the shutdown and then idles until the server closes the connection.
fn void client(Client* c)
{
	TcpSocket sock = coro::connect("127.0.0.1", c.port)!!;
	defer (void)coro::close(sock.sock);
	char[16] buf;
	coro::write(sock.sock, "hi")!!;
	c.echoed = coro::read(sock.sock, &buf)!! == 2; // the server's task has registered this connection
	Clock signalled = clock::now();
	libc::raise(libc::SIGUSR1);
	sz n = coro::read(sock.sock, &buf) ?? -1;
	if (n == 0) c.closed_after_ms = signalled.mark().to_ms();
	TcpSocket? late = coro::connect("127.0.0.1", c.port);
	if (catch late)
	{
		c.late_refused = true;
		return;
	}
	(void)coro::close(late.sock);
}

fn void test_graceful_shutdown() @test
{
	foreach (workers : (int[]) { 1, 4 })
	{
		Server s;
		s.lock.init()!!;
		defer s.lock.destroy();
		s.listener = coro::listen("127.0.0.1", 0)!!;
		Client c = { .port = s.listener.local_port()!!, .closed_after_ms = -1 };
		coro::spawn(&stop_on_signal, &s)!!; // first: SIGUSR1 is caught from its first call on
		coro::spawn(&accept_loop, &s)!!;
		coro::spawn(&client, &c)!!;
		coro::run(workers)!!;
		assert(s.accept_err == coro::TIMEOUT, "accept ended with %s", s.accept_err);
		assert(c.echoed);
		assert(s.timed_out == 1, "%d connections timed out", s.timed_out);
		// The grace time, not at once and not never. Lower bound loose: the signal reaches the server late.
		assert(c.closed_after_ms >= GRACE_MS / 2 && c.closed_after_ms < 2000, "closed after %d ms", c.closed_after_ms);
		assert(c.late_refused, "a client connected after the shutdown");
	}
}
