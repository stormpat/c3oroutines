<*
 TCP echo server: one task per connection, on one worker per CPU.
 Try it: make echo, then in other terminals `nc localhost 8080`.
*>
module echo;
import std::io, std::net::tcp, coro;

const int PORT = 8080;

fn void handle(TcpSocket conn)
{
	defer (void)coro::close(conn.sock);
	char[4096] buf;
	while (true)
	{
		sz n = coro::read(conn.sock, &buf) ?? 0;
		if (!n) return;
		if (catch coro::write(conn.sock, buf[:n])) return;
	}
}

fn void serve()
{
	TcpServerSocket server = coro::listen("0.0.0.0", PORT)!!;
	io::printfn("echo server on port %d", PORT);
	while (true)
	{
		TcpSocket? conn = coro::accept(&server);
		if (catch err = conn)
		{
			io::eprintfn("accept: %s", err);
			continue;
		}
		coro::spawn(&handle, conn)!!; // copies conn, so the next accept() may reuse it
	}
}

fn void main()
{
	coro::spawn(&serve)!!;
	coro::run()!!;
}
