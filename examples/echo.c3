<*
 TCP echo server: one task per connection, on one worker per CPU.
 Try it: make echo, then in other terminals `nc localhost 8080`.
*>
module echo;
import std::io, std::net::tcp, coro;

const int PORT = 8080;

// The libc heap, not mem: a connection's task may end on another worker thread than the one that accepted it.
macro Allocator heap() => &allocators::LIBC_ALLOCATOR;

fn void handle(void* arg)
{
	TcpSocket* conn = arg;
	defer
	{
		(void)coro::close(conn.sock);
		alloc::free(heap(), conn);
	}
	char[4096] buf;
	while (true)
	{
		sz n = coro::read(conn.sock, &buf) ?? 0;
		if (!n) return;
		if (catch coro::write(conn.sock, buf[:n])) return;
	}
}

fn void serve(void* arg)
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
		TcpSocket* c = alloc::new(heap(), TcpSocket);
		*c = conn;
		coro::spawn_ptr(&handle, c)!!;
	}
}

fn void main()
{
	coro::spawn_ptr(&serve, null)!!;
	coro::run()!!;
}
