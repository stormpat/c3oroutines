<*
 TCP: a server and three clients in one program. listen() on port 0 picks a free port, accept() and
 connect() park the task, and each connection gets its own task. For a standalone server see echo.c3.
 Run: c3c compile-run --libdir . --lib coro examples/chat.c3
*>
module chat;
import std::io, std::net::tcp, coro;

const int CLIENTS = 3;

// Answers one line in upper case. spawn() copied conn, so the accepting loop can move on.
fn void handle(TcpSocket conn)
{
	defer coro::close(conn.sock)!!;
	char[64] buf;
	sz n = coro::read(conn.sock, &buf)!!;
	foreach (&c : buf[:n]) *c = c.to_upper();
	coro::write(conn.sock, buf[:n])!!;
}

fn void serve(TcpServerSocket server)
{
	defer coro::close(server.sock)!!;
	for (int i = 0; i < CLIENTS; i++) coro::spawn(&handle, coro::accept(&server)!!)!!;
}

fn void client(ushort port, int id)
{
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
	TcpServerSocket server = coro::listen("127.0.0.1", 0)!!;
	ushort port = server.local_port()!!;
	coro::spawn(&serve, server)!!;
	for (int i = 0; i < CLIENTS; i++) coro::spawn(&client, port, i)!!;
	coro::run()!!;
}
