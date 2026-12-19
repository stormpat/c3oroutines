<*
 fd I/O: nonblock() registers an fd with the poller, so coro::read() and coro::write() park the task
 while the pipe is empty or full. Close such fds with coro::close().
 Run: c3c compile-run --libdir . --lib coro examples/pipe.c3
*>
module pipe;
import std::io, std::os::posix, libc, coro;

fn void writer(Fd fd)
{
	defer coro::close(fd)!!;
	for (int i = 1; i <= 3; i++)
	{
		char[32] buf;
		coro::write(fd, io::bprintf(&buf, "line %d\n", i)!!)!!;
		coro::sleep_ms(20);
	}
}

fn void reader(Fd fd)
{
	defer coro::close(fd)!!;
	char[64] buf;
	while (true)
	{
		sz n = coro::read(fd, &buf)!!; // parks until the writer sends; 0 once it closed
		if (!n) return;
		io::printf("read: %s", (String)buf[:n]);
	}
}

fn void main()
{
	Fd[2] fds;
	if (posix::pipe(&fds)) abort("pipe failed");
	coro::nonblock(fds[0])!!;
	coro::nonblock(fds[1])!!;
	coro::spawn(&reader, fds[0])!!;
	coro::spawn(&writer, fds[1])!!;
	coro::run(1)!!; // one worker: the reader parks instead of holding it
}
