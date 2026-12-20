<*
 A minimal HTTP/1.1 keep-alive server for the wrk benchmark, kept in step with bench/go/http.
 GET / answers a fixed text, POST /json parses an order and answers a summary of it. On stop() it
 stops accepting, closes idle connections and lets a request being answered finish, like Go's Shutdown.
 shortcut: no chunked bodies, no Connection: close, no write deadline; a real server needs all three.
*>
module httpd;
import std::io, std::time, std::net::tcp, std::encoding::json, std::collections::list, coro;

struct Item
{
	String sku;
	int qty;
	double price;
}
struct Customer
{
	String name;
	String email;
}
struct Order
{
	long id;
	Customer customer;
	Item[] items;
	String note;
}
struct Reply
{
	long id;
	String name;
	int items;
	double total;
}

struct Server
{
	TcpServerSocket listener;
	Lock lock; // guards open
	List{CInt} open; // fds of open connections
	Duration idle; // a keep-alive connection idle this long is closed
	bool stopping;
}

// On the heap: a task stack is 64 KB, and formatting needs 40 KB of it.
struct Conn
{
	char[8192] in;
	char[512] body;
	char[1024] out;
}

fn void? Server.init(&self, String host, int port, Duration idle = time::sec(10))
{
	self.listener = coro::listen(host, port)!;
	self.idle = idle;
	self.open.init(mem); // not left to the first push: that would allocate from that worker's tmem
	self.lock.init()!!;
}

fn void Server.free(&self)
{
	self.open.free();
	self.lock.destroy();
}

// Accepts until stop(); spawn it, then run().
fn void Server.serve(&self)
{
	while (true)
	{
		TcpSocket? conn = coro::accept(&self.listener);
		if (catch conn)
		{
			(void)coro::close(self.listener.sock);
			return;
		}
		coro::spawn(&handle, self, conn)!!;
	}
}

// Call from a task. stopping is set before the deadlines: handle() sets its own deadline before it checks
// stopping, so either it sees stopping or its deadline is the one replaced here.
fn void Server.stop(&self)
{
	@atomic_store(self.stopping, true);
	coro::set_read_deadline(self.listener.sock, clock::now());
	self.lock.lock();
	defer self.lock.unlock();
	foreach (fd : self.open) coro::set_read_deadline(fd, clock::now());
}

fn void handle(Server* s, TcpSocket sock)
{
	CInt fd = sock.sock;
	Conn* c = mem::new(Conn);
	s.lock.lock();
	s.open.push(fd);
	s.lock.unlock();
	defer
	{
		s.lock.lock();
		s.open.remove_first_item(fd);
		s.lock.unlock();
		(void)coro::close(fd);
		free(c);
	}
	sz have;
	while (true)
	{
		// One deadline for the whole request, like Go's ReadTimeout: a stalled client can't hold the task.
		coro::set_read_deadline(fd, clock::now() + s.idle);
		if (@atomic_load(s.stopping)) return;
		sz head;
		while (!(head = header_end(c.in[:have])))
		{
			if (have == c.in.len) return fail(fd, c, "431 Request Header Fields Too Large");
			if (!read_more(fd, c, &have)) return;
		}
		String req = (String)c.in[:head];
		sz? body_len = content_length(req);
		if (catch body_len) return fail(fd, c, "400 Bad Request");
		sz total = head + body_len;
		if (total > c.in.len) return fail(fd, c, "413 Content Too Large");
		while (have < total)
		{
			if (!read_more(fd, c, &have)) return;
		}
		if (catch route(fd, c, req, (String)c.in[head:body_len])) return;
		// Keep what the client already sent of the next request.
		have -= total;
		mem::move(&c.in, &c.in[total], have);
	}
}

// Where the body starts, 0 while the headers aren't all in.
fn sz header_end(char[] buf) => (((String)buf).index_of("\r\n\r\n") + 4) ?? 0;

fn bool read_more(CInt fd, Conn* c, sz* have)
{
	sz n = coro::read(fd, c.in[*have..]) ?? 0;
	*have += n;
	return n > 0;
}

fn void fail(CInt fd, Conn* c, String status) => (void)respond(fd, c, status, "text/plain", "");

fn void? route(CInt fd, Conn* c, String req, String body)
{
	if (req.starts_with("GET / ")) return respond(fd, c, "200 OK", "text/plain", "Hello, World!");
	if (!req.starts_with("POST /json ")) return respond(fd, c, "404 Not Found", "text/plain", "");
	sz? n = summarize(body, &c.body);
	if (catch n)
	{
		fail(fd, c, "400 Bad Request");
		return io::GENERAL_ERROR~; // closes the connection
	}
	return respond(fd, c, "200 OK", "application/json", (String)c.body[:n]);
}

// Parses an order and writes a JSON summary of it to out. In a @pool: nothing here parks.
fn sz? summarize(String body, char[] out) => @pool()
{
	Order o = json::unmarshal(tmem, body, Order)!;
	Reply r = { .id = o.id, .name = o.customer.name, .items = (int)o.items.len };
	foreach (it : o.items) r.total += it.qty * it.price;
	String s = json::marshal_try(tmem, r)!;
	if (s.len > out.len) return io::OUT_OF_SPACE~; // a long name in the request
	out[:s.len] = s[..];
	return s.len;
}

// The value of the Content-Length header, 0 if there is none.
fn sz? content_length(String req)
{
	while (try i = req.index_of("\r\n"))
	{
		String line = req[:i];
		req = req[i + 2..];
		if (line.len < 15 || line[:15].compare_to_ignore_case("content-length:")) continue;
		long n = line[15..].trim().to_long()!;
		if (n < 0) return io::GENERAL_ERROR~;
		return (sz)n;
	}
	return 0;
}

// One write: a separate header and body would wait on the client's delayed ACK.
fn void? respond(CInt fd, Conn* c, String status, String type, String body)
{
	char[] msg = io::bprintf(
		&c.out,
		"HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\n\r\n%s",
		status,
		type,
		body.len,
		body
	)!;
	coro::write(fd, msg)!;
}
