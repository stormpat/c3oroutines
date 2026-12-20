module http_test;
import std::io, std::time, std::atomic, std::net::tcp, coro, httpd;

// The benchmark's HTTP server (bench/c3/httpd.c3) under what a real one meets: keep-alive, pipelining,
// bad requests, stalled clients, clients that leave without reading, and a shutdown with clients connected.

const String GET = "GET / HTTP/1.1\r\nHost: t\r\n\r\n";
const String ORDER = `{"id": 7, "customer": {"name": "Ada", "email": "a@b"}, "items": [{"sku": "A", "qty": 2, "price": 1.25}]}`;
const String SUMMARY = `{"id":7,"name":"Ada","items":1,"total":2.5}`;

struct Client
{
	CInt fd;
	char[2048] buf;
	sz have;
	char[256] body; // the last response's body
}

fn void Client.connect(&self, int port) => self.fd = coro::connect("127.0.0.1", port)!!.sock;

fn void Client.post(&self, String path, String body)
{
	char[128] head;
	coro::write(self.fd, io::bprintf(&head, "POST %s HTTP/1.1\r\nContent-Length: %d\r\n\r\n", path, body.len)!!)!!;
	coro::write(self.fd, body)!!;
}

// Reads the next response and returns its status, 0 once the server has closed the connection.
fn int Client.response(&self, String* body = null)
{
	sz head;
	while (!(head = httpd::header_end(self.buf[:self.have])))
	{
		if (!self.read_more()) return 0;
	}
	sz total = head + httpd::content_length((String)self.buf[:head])!!;
	while (self.have < total)
	{
		if (!self.read_more()) return 0;
	}
	int status = ((String)self.buf[9:3]).to_int()!!;
	sz len = total - head;
	self.body[:len] = self.buf[head:len];
	if (body) *body = (String)self.body[:len];
	self.have -= total;
	mem::move(&self.buf, &self.buf[total], self.have);
	return status;
}

fn bool Client.read_more(&self)
{
	sz n = coro::read(self.fd, self.buf[self.have..]) ?? 0;
	self.have += n;
	return n > 0;
}

// Starts a server on a free port. Its tasks change workers, and the test runner's leak tracker is per
// thread, so mem is libc's heap for the test, as it is outside tests.
macro @with_server(Duration idle; @body(httpd::Server* s))
{
	mem::@scoped(&allocators::LIBC_ALLOCATOR)
	{
		httpd::Server s;
		s.init("127.0.0.1", 0, idle)!!;
		defer s.free();
		coro::spawn(&httpd::Server.serve, &s)!!;
		@body(&s);
	};
}

struct Shared
{
	httpd::Server* s;
	int port;
	int left; // clients still running; the last one stops the server
	int ok;
}

fn void finish(Shared* sh)
{
	if (atomic::fetch_sub(&sh.left, 1) == 1) sh.s.stop();
}

fn void keep_alive_client(Shared* sh, int id)
{
	defer finish(sh);
	Client c;
	c.connect(sh.port);
	defer (void)coro::close(c.fd);
	String body;
	for (int i = 0; i < 10; i++)
	{
		if (i % 2)
		{
			c.post("/json", ORDER);
			if (c.response(&body) != 200 || body != SUMMARY) return;
			continue;
		}
		coro::write(c.fd, GET)!!;
		if (c.response(&body) != 200 || body != "Hello, World!") return;
	}
	// Pipelined: two requests in one write, answered in order.
	char[512] two;
	coro::write(
		c.fd,
		io::bprintf(&two, "%sPOST /json HTTP/1.1\r\nContent-Length: %d\r\n\r\n%s", GET, ORDER.len, ORDER)!!
	)!!;
	if (c.response(&body) != 200 || body != "Hello, World!") return;
	if (c.response(&body) != 200 || body != SUMMARY) return;
	atomic::fetch_add(&sh.ok, 1);
}

fn void test_keep_alive() @test
{
	foreach (workers : (int[]) { 1, 4 })
	{
		@with_server(time::sec(10) ; httpd::Server* s)
		{
			Shared sh = { .s = s, .port = s.listener.local_port()!!, .left = 16 };
			for (int i = 0; i < 16; i++) coro::spawn(&keep_alive_client, &sh, i)!!;
			coro::run(workers)!!;
			assert(sh.ok == 16, "%d of 16 clients ok on %d workers", sh.ok, workers);
		};
	}
}

struct Bad
{
	httpd::Server* s;
	int port;
	int[5] status;
	bool[5] closed; // the server closed the connection after answering
}

fn void bad_requests(Bad* b)
{
	defer b.s.stop();
	char[9000] big; // a header longer than the server's 8 KB buffer
	big[..] = 'x';
	String[5] reqs = {
		"POST /json HTTP/1.1\r\nContent-Length: 5\r\n\r\n{\"id\"",
		"POST /json HTTP/1.1\r\nContent-Length: -1\r\n\r\n",
		"POST /json HTTP/1.1\r\nContent-Length: 99999\r\n\r\n",
		(String)big[..],
		"GET /nope HTTP/1.1\r\n\r\n",
	};
	foreach (i, req : reqs)
	{
		Client c;
		c.connect(b.port);
		defer (void)coro::close(c.fd);
		(void)coro::write(c.fd, req); // the server may answer the long one and close before it has all of it
		b.status[i] = c.response();
		b.closed[i] = c.response() == 0;
	}
}

fn void test_bad_requests() @test
{
	@with_server(time::ms(200) ; httpd::Server* s)
	{
		Bad b = { .s = s, .port = s.listener.local_port()!! };
		coro::spawn(&bad_requests, &b)!!;
		coro::run(2)!!;
		assert(b.status == { 400, 400, 413, 431, 404 }, "statuses %s", b.status);
		// All but the 404 close; that one is closed by the idle deadline instead.
		assert(b.closed == { true, true, true, true, true });
	};
}

struct Deep
{
	httpd::Server* s;
	int port;
	String[2] bodies;
	int[2] status;
}

fn void deep_client(Deep* d)
{
	defer d.s.stop();
	foreach (i, body : d.bodies)
	{
		Client c;
		c.connect(d.port);
		defer (void)coro::close(c.fd);
		c.post("/json", body);
		d.status[i] = c.response();
	}
}

// Nesting is what the parser keeps on the task stack, not size. Deeper than Order goes, it either skips
// the value (an unknown key) or refuses it (a known one); neither recurses.
fn void test_deeply_nested_json() @test
{
	@with_server(time::sec(10) ; httpd::Server* s)
	{
		const DEPTH = 3900; // as deep as fits the server's 8 KB buffer
		char[] nest = mem::new_array(char, 2 * DEPTH);
		defer free(nest);
		nest[:DEPTH] = '[';
		nest[DEPTH..] = ']';
		Deep d = { .s = s, .port = s.listener.local_port()!! };
		d.bodies[0] = string::format(mem, `{"id":1,"extra":%s}`, (String)nest);
		d.bodies[1] = string::format(mem, `{"id":1,"items":%s}`, (String)nest);
		defer foreach (b : d.bodies) b.free(mem);
		coro::spawn(&deep_client, &d)!!;
		coro::run(2)!!;
		assert(d.status == { 200, 400 }, "statuses %s", d.status);
	};
}

struct Stall
{
	httpd::Server* s;
	int port;
	bool half_closed; // a client that sent half a request
	bool idle_closed; // a client that sent nothing after its first request
	int good; // status for a client after both
}

fn void stalled(Stall* st)
{
	defer st.s.stop();
	Client half, idle;
	half.connect(st.port);
	idle.connect(st.port);
	defer
	{
		(void)coro::close(half.fd);
		(void)coro::close(idle.fd);
	}
	coro::write(half.fd, "GET / HTTP/1.1\r\nHo")!!;
	coro::write(idle.fd, GET)!!;
	assert(idle.response() == 200);
	st.half_closed = half.response() == 0;
	st.idle_closed = idle.response() == 0;
	Client good;
	good.connect(st.port);
	defer (void)coro::close(good.fd);
	coro::write(good.fd, GET)!!;
	st.good = good.response();
}

fn void test_stalled_clients_are_closed() @test
{
	@with_server(time::ms(100) ; httpd::Server* s)
	{
		Stall st = { .s = s, .port = s.listener.local_port()!! };
		coro::spawn(&stalled, &st)!!;
		coro::run(2)!!;
		assert(st.half_closed && st.idle_closed);
		assert(st.good == 200);
	};
}

// Sends a burst of pipelined requests and closes without reading: the server's writes then fail.
fn void rude_client(Shared* sh)
{
	defer finish(sh);
	Client c;
	c.connect(sh.port);
	char[50 * GET.len] burst;
	for (int i = 0; i < 50; i++) burst[i * GET.len:GET.len] = GET[..];
	coro::write(c.fd, &burst)!!;
	(void)coro::close(c.fd);
}

fn void polite_client(Shared* sh)
{
	defer finish(sh);
	while (@atomic_load(sh.left) > 1) coro::sleep_ms(1); // after every rude client has left
	Client c;
	c.connect(sh.port);
	defer (void)coro::close(c.fd);
	coro::write(c.fd, GET)!!;
	if (c.response() == 200) sh.ok = 1;
}

fn void test_clients_leaving_without_reading() @test
{
	@with_server(time::sec(10) ; httpd::Server* s)
	{
		Shared sh = { .s = s, .port = s.listener.local_port()!!, .left = 9 };
		for (int i = 0; i < 8; i++) coro::spawn(&rude_client, &sh)!!;
		coro::spawn(&polite_client, &sh)!!;
		coro::run(4)!!; // returns only once every connection's task has ended
		assert(sh.ok == 1, "the server stopped answering");
	};
}

fn void waiting_client(Shared* sh)
{
	Client c;
	c.connect(sh.port);
	defer (void)coro::close(c.fd);
	coro::write(c.fd, GET)!!;
	if (c.response() != 200) return;
	atomic::fetch_add(&sh.left, 1);
	if (c.response() == 0) atomic::fetch_add(&sh.ok, 1); // closed by the shutdown
}

fn void stopper(Shared* sh)
{
	while (@atomic_load(sh.left) < 4) coro::sleep_ms(1); // every client has its answer and waits
	sh.s.stop();
}

fn void test_shutdown_closes_idle_connections() @test
{
	@with_server(time::sec(10) ; httpd::Server* s)
	{
		Shared sh = { .s = s, .port = s.listener.local_port()!! };
		for (int i = 0; i < 4; i++) coro::spawn(&waiting_client, &sh)!!;
		coro::spawn(&stopper, &sh)!!;
		Clock start = clock::now();
		coro::run(4)!!;
		NanoDuration took = start.mark();
		assert(sh.ok == 4, "%d of 4 clients saw the shutdown", sh.ok);
		// Without the shutdown waking them, they'd wait out the 10 s idle deadline.
		assert(took.to_sec() < 5, "took %s", took);
	};
}
