// kqueue wrapper for the scheduler's poller. In C so C3 never has to mirror struct kevent.
// shortcut: macOS/BSD only; Linux needs an epoll version of these five functions.
#include <errno.h>
#include <fcntl.h>
#include <sys/event.h>
#include <time.h>

static int kq = -1;

int coro_poll_init(void)
{
	kq = kqueue();
	if (kq < 0) return -1;
	struct kevent ev;
	EV_SET(&ev, 0, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, 0);
	return kevent(kq, &ev, 1, 0, 0, 0);
}

// Watches fd for reading and writing, edge-triggered (EV_CLEAR): an event fires each time the fd
// becomes ready, until the fd is closed. Fails only if neither direction can be watched.
// Also turns off SIGPIPE for fd, so a write to a closed peer fails with EPIPE instead of killing the process.
int coro_poll_register(int fd)
{
	fcntl(fd, F_SETNOSIGPIPE, 1);
	struct kevent ev;
	EV_SET(&ev, fd, EVFILT_READ, EV_ADD | EV_CLEAR, 0, 0, 0);
	int r = kevent(kq, &ev, 1, 0, 0, 0);
	EV_SET(&ev, fd, EVFILT_WRITE, EV_ADD | EV_CLEAR, 0, 0, 0);
	int w = kevent(kq, &ev, 1, 0, 0, 0);
	return r < 0 && w < 0 ? -1 : 0;
}

// Waits up to timeout_ns (-1 = forever) and stores each ready fd in out as fd * 2 + (1 if writable).
// Returns how many.
int coro_poll_wait(int *out, int max, long long timeout_ns)
{
	struct kevent evs[64];
	if (max > 64) max = 64;
	struct timespec ts = { timeout_ns / 1000000000, timeout_ns % 1000000000 };
	int n = kevent(kq, 0, 0, evs, max, timeout_ns < 0 ? 0 : &ts);
	if (n < 0) return errno == EINTR ? 0 : -1;
	int k = 0;
	for (int i = 0; i < n; i++)
	{
		if (evs[i].filter == EVFILT_USER) continue;
		out[k++] = (int)evs[i].ident * 2 + (evs[i].filter == EVFILT_WRITE);
	}
	return k;
}

// Interrupts a coro_poll_wait running on another thread.
void coro_poll_wake(void)
{
	struct kevent ev;
	EV_SET(&ev, 0, EVFILT_USER, 0, NOTE_TRIGGER, 0, 0);
	kevent(kq, &ev, 1, 0, 0, 0);
}

int coro_nonblock(int fd)
{
	int flags = fcntl(fd, F_GETFL, 0);
	if (flags < 0) return -1;
	return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}
