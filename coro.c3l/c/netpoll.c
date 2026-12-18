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

// One-shot: the event is removed once delivered, so each wait registers again.
int coro_poll_add(int fd, int write, void *task)
{
	struct kevent ev;
	EV_SET(&ev, fd, write ? EVFILT_WRITE : EVFILT_READ, EV_ADD | EV_ONESHOT, 0, 0, task);
	return kevent(kq, &ev, 1, 0, 0, 0);
}

// Waits up to timeout_ns (-1 = forever) and stores the ready tasks in out. Returns how many.
int coro_poll_wait(void **out, int max, long long timeout_ns)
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
		out[k++] = evs[i].udata;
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
