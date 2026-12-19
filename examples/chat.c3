<*
 TCP: a server and three clients in one program. listen() on port 0 picks a free port, accept() and
 connect() park the task, and each connection gets its own task. For a standalone server see echo.c3.
 Run: c3c compile-run --libdir . --lib coro examples/chat.c3
*>
module chat;
import std::io, std::net::tcp, coro;

const int CLIENTS = 3;

TcpServerSocket server;
TcpSocket[CLIENTS] conns; // globals, not mem: a task may end on another thread than the one that started it
int port;

// Answers one line in upper case.
fn void handle(void* arg)
{
	TcpSocket* conn = arg;
	defer coro::close(conn.sock)!!;
	char[64] buf;
	sz n = coro::read(conn.sock, &buf)!!;
	foreach (&c : buf[:n]) *c = c.to_upper();
	coro::write(conn.sock, buf[:n])!!;
}

fn void serve(void* arg)
{
	defer coro::close(server.sock)!!;
	for (int i = 0; i < CLIENTS; i++)
	{
		conns[i] = coro::accept(&server)!!;
		coro::spawn_ptr(&handle, &conns[i])!!;
	}
}

fn void client(void* arg)
{
	int id = (int)(iptr)arg;
	TcpSocket sock = coro::connect("127.0.0.1", port)!!;
	defer coro::close(sock.sock)!!;
	char[64] buf;
	coro::write(sock.sock, io::bprintf(&buf, "hello from client %d", id)!!)!!;
	sz got;
	while (true)
	{
		sz n = coro::read(sock.sock, buf[got..])!!;
		if (!n) break;
		got += n;
	}
	io::printfn("client %d got: %s", id, (String)buf[:got]);
}

fn void main()
{
	server = coro::listen("127.0.0.1", 0)!!;
	port = server.local_port()!!;
	coro::spawn_ptr(&serve, null)!!;
	for (int i = 0; i < CLIENTS; i++) coro::spawn_ptr(&client, (void*)(iptr)i)!!;
	coro::run()!!;
}
