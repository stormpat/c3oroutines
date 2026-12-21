<*
 TCP for tasks, on top of std::net. Sockets from here are non-blocking, so coro::read() and
 coro::write() on sock.sock park the task instead of the worker.
*>
module coro;
import std::io, std::net, std::net::tcp, libc;

const CONN_ABORTED @private = env::DARWIN ? 53 : 103; // ECONNABORTED: std 0.8.7 has no Linux name for it

<*
 Listens on host:port (port 0 picks a free one; see local_port()).
*>
fn TcpServerSocket? listen(String host, int port, int backlog = 128)
{
	TcpServerSocket server = tcp::listen(host, port, backlog, REUSEADDR)!;
	if (catch err = own(server.sock))
	{
		(void)server.close();
		return err~;
	}
	return server;
}

<*
 Waits for the next connection, parking the task while none is pending.
*>
fn TcpSocket? accept(TcpServerSocket* server)
{
	while (true)
	{
		if (try sock = tcp::accept(server))
		{
			if (catch err = own(sock.sock))
			{
				(void)sock.close();
				return err~;
			}
			check(); // a connection was waiting, so it didn't park: an accept loop could hold the worker
			return sock;
		}
		if (libc::errno() == CONN_ABORTED) continue; // a client gave up before we took it; Go retries too
		wait_fd(server.sock, false)!;
	}
}

// Our sockets don't outlive an exec() into a child process, as in Go.
fn void? own(Fd fd) @private
{
	if (set_cloexec(fd)) return io::UNKNOWN_ERROR~;
	nonblock(fd)!;
}

struct ConnectCall @private
{
	String host;
	int port;
	TcpSocket sock;
	fault err;
}

fn void connect_call(void* arg) @private
{
	ConnectCall* call = arg;
	TcpSocket? sock = tcp::connect(call.host, call.port);
	if (catch err = sock)
	{
		call.err = err;
		return;
	}
	call.sock = sock;
}

<*
 Connects to host:port. The DNS lookup and the connect run on a pool thread (see blocking()).
*>
fn TcpSocket? connect(String host, int port)
{
	ConnectCall call = { .host = host, .port = port };
	blocking(&connect_call, &call);
	if (call.err) return call.err~;
	if (catch err = own(call.sock.sock))
	{
		(void)call.sock.close();
		return err~;
	}
	return call.sock;
}
