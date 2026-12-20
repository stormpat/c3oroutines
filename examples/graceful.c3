<*
 Graceful shutdown: an echo server that, on Ctrl-C or SIGTERM, stops accepting and gives open
 connections 5 seconds to finish. Like Go's http.Server.Shutdown, built from wait_signal() and fd
 deadlines: a deadline in the past cancels the waiting accept(), and run() returns once every task is done.
 Try it: c3c compile-run --libdir . --lib coro examples/graceful.c3, then `nc localhost 8080` in other
 terminals, and Ctrl-C the server.
*>
module graceful;
import std::io, std::time, std::net::tcp, std::collections::list, libc, coro;

const int PORT = 8080;
const long GRACE_SEC = 5;

struct Server
{
	TcpServerSocket listener;
	Lock lock; // guards open and stop_at
	List{CInt} open; // fds of open connections
	Clock stop_at; // 0 until the shutdown starts
}

fn void handle(Server* s, TcpSocket conn)
{
	CInt fd = conn.sock;
	s.lock.lock();
	s.open.push(fd);
	if (s.stop_at) coro::set_deadline(fd, s.stop_at); // accepted just as the shutdown began
	s.lock.unlock();
	defer
	{
		s.lock.lock();
		s.open.remove_first_item(fd);
		s.lock.unlock();
		(void)coro::close(fd);
	}
	char[4096] buf;
	while (true)
	{
		sz? n = coro::read(fd, &buf);
		if (catch err = n)
		{
			io::printfn("fd %d: %s, closing", fd, err);
			return;
		}
		if (!n) return;
		if (catch coro::write(fd, buf[:n])) return;
	}
}

fn void accept_loop(Server* s)
{
	io::printfn("echo server on port %d, Ctrl-C to stop", PORT);
	while (true)
	{
		TcpSocket? conn = coro::accept(&s.listener);
		if (catch err = conn)
		{
			io::printfn("no longer accepting (%s)", err);
			(void)coro::close(s.listener.sock); // new clients are refused from here on
			return;
		}
		coro::spawn(&handle, s, conn)!!;
	}
}

fn void stop_on_signal(Server* s)
{
	CInt sig = coro::wait_signal(libc::SIGINT, libc::SIGTERM)!!;
	io::printfn("\nsignal %d: shutting down, open connections have %d s", sig, GRACE_SEC);
	coro::set_read_deadline(s.listener.sock, clock::now()); // accept() fails with TIMEOUT now
	s.lock.lock();
	defer s.lock.unlock();
	s.stop_at = clock::now() + time::sec(GRACE_SEC);
	foreach (fd : s.open) coro::set_deadline(fd, s.stop_at);
}

fn void main()
{
	Server s;
	s.lock.init()!!;
	s.open.init(mem); // not left to the first push: that would allocate from that worker's tmem
	s.listener = coro::listen("0.0.0.0", PORT)!!;
	defer
	{
		s.open.free();
		s.lock.destroy();
	}
	coro::spawn(&stop_on_signal, &s)!!; // first: the signals are caught from its first call on
	coro::spawn(&accept_loop, &s)!!;
	coro::run()!!; // returns when accept_loop has stopped and the last connection has closed
	io::printn("all connections closed, bye");
}
