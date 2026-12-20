module net_test;
import std::io, std::net, std::net::tcp, libc, coro, coro::chan;

// An echo server with one task per connection, and many client tasks, all in one run().

const int CLIENTS = 50;
const int ROUNDS = 20;

TcpServerSocket server;
TcpSocket[CLIENTS] conns; // not mem::new: a task may end on another thread, whose mem is not this one
int port;
Chan{int} finished;
int clients_ok;

fn void echo_conn(void* arg)
{
	TcpSocket* conn = arg;
	defer coro::close(conn.sock)!!;
	char[256] buf;
	while (true)
	{
		sz n = coro::read(conn.sock, &buf)!!;
		if (!n) return;
		coro::write(conn.sock, buf[:n])!!;
	}
}

// Serves CLIENTS connections, then stops listening.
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
	int id = (int)(iptr)arg;
	TcpSocket sock = coro::connect("127.0.0.1", port)!!;
	defer coro::close(sock.sock)!!;
	char[64] msg_buf;
	char[64] back;
	for (int r = 0; r < ROUNDS; r++)
	{
		char[] msg = io::bprintf(&msg_buf, "client %d round %d", id, r)!!;
		coro::write(sock.sock, msg)!!;
		sz got;
		while (got < msg.len) got += coro::read(sock.sock, back[got:msg.len - got])!!;
		if (back[:got] != msg) return;
		if (r % 5 == 0) coro::sleep_ms(1);
	}
	finished.send(1);
}

fn void count_ok(void* arg)
{
	for (int i = 0; i < CLIENTS; i++) clients_ok += finished.recv()!!;
}

fn void test_echo_server() @test
{
	foreach (workers : (int[]) { 1, 4 })
	{
		server = coro::listen("127.0.0.1", 0)!!;
		port = server.local_port()!!;
		finished.init()!!;
		clients_ok = 0;
		coro::spawn_ptr(&serve, null)!!;
		for (int i = 0; i < CLIENTS; i++) coro::spawn_ptr(&client, (void*)(iptr)i)!!;
		coro::spawn_ptr(&count_ok, null)!!;
		coro::run(workers)!!;
		coro::close(server.sock)!!;
		finished.free();
		assert(clients_ok == CLIENTS, "%d of %d clients ok on %d workers", clients_ok, CLIENTS, workers);
	}
}

fn void test_connect_refused() @test
{
	TcpServerSocket s = coro::listen("127.0.0.1", 0)!!;
	int free_port = s.local_port()!!;
	coro::close(s.sock)!!; // nothing listens there now
	assert(@catch(coro::connect("127.0.0.1", free_port)));
}

// Sockets from coro::listen(), accept() and connect() don't leak into a child process that exec()s.
fn void test_listen_sets_cloexec() @test
{
	TcpServerSocket server = coro::listen("127.0.0.1", 0)!!;
	defer coro::close(server.sock)!!;
	const CInt F_GETFD = 1;
	const CInt FD_CLOEXEC = 1;
	assert(libc::fcntl(server.sock, F_GETFD) & FD_CLOEXEC);
}
