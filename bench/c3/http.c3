<*
 The HTTP server for bench/http.sh, on port 8080 until Ctrl-C or SIGTERM. Try it:
 curl localhost:8080/ and curl -d @bench/order.json localhost:8080/json
*>
module http_bench;
import std::io, libc, coro, httpd;

fn void stop_on_signal(httpd::Server* s)
{
	coro::wait_signal(libc::SIGINT, libc::SIGTERM)!!;
	s.stop();
}

fn void main()
{
	httpd::Server s;
	s.init("127.0.0.1", 8080)!!;
	defer s.free();
	coro::spawn(&stop_on_signal, &s)!!; // first: the signals are caught from its first call on
	coro::spawn(&httpd::Server.serve, &s)!!;
	coro::run()!!;
}
