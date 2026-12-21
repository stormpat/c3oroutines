// Poller for the scheduler: kqueue on macOS/BSD, epoll on Linux. In C so C3 never has to mirror
// struct kevent or epoll_event.
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <time.h>

#if defined(__linux__)

#include <signal.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <unistd.h>

static int ep = -1;
static int wake_fd = -1;

static void on_sigpipe(int sig) { (void)sig; }

// Linux can't turn off SIGPIPE per fd, so the process catches it and a write to a closed peer fails
// with EPIPE. A handler like Go's, not SIG_IGN: children started with exec get the default back, where
// an ignored SIGPIPE would be inherited. Left alone if the program set its own disposition.
// shortcut: `prog | head` sees write errors instead of dying, until a CLI needs to die quietly in a pipe
// (Go re-raises SIGPIPE for EPIPE on fds 1 and 2).
int coro_poll_init(void)
{
	struct sigaction old;
	if (!sigaction(SIGPIPE, NULL, &old) && old.sa_handler == SIG_DFL) {
		struct sigaction sa = { .sa_handler = on_sigpipe, .sa_flags = SA_RESTART | SA_ONSTACK };
		sigemptyset(&sa.sa_mask);
		sigaction(SIGPIPE, &sa, NULL);
	}
	ep = epoll_create1(EPOLL_CLOEXEC);
	wake_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
	if (ep < 0 || wake_fd < 0) return -1;
	struct epoll_event ev = { .events = EPOLLIN, .data.fd = wake_fd }; // level-triggered, drained in wait
	return epoll_ctl(ep, EPOLL_CTL_ADD, wake_fd, &ev);
}

// One edge-triggered registration for both directions. Adding reports the fd's current state, like
// kqueue. EEXIST: registered before (nonblock() again, or a dup'd fd still open), so just refresh it.
int coro_poll_register(int fd)
{
	struct epoll_event ev = { .events = EPOLLIN | EPOLLOUT | EPOLLRDHUP | EPOLLET, .data.fd = fd };
	if (!epoll_ctl(ep, EPOLL_CTL_ADD, fd, &ev)) return 0;
	if (errno != EEXIST) return -1;
	return epoll_ctl(ep, EPOLL_CTL_MOD, fd, &ev);
}

// Same contract as the kqueue version. One epoll event can be readable and writable at once, so it
// asks for at most max / 2 events. Hang-up and errors count as both, so both waiters wake and retry.
int coro_poll_wait(int *out, int max, long long timeout_ns)
{
	struct epoll_event evs[32];
	max /= 2;
	if (max > 32) max = 32;
	// Round up: a 0.5 ms timeout must not become a 0 ms busy poll. Clamp: past ~24.8 days the int wraps
	// negative, which epoll takes as "wait forever"; waking early just polls again.
	long long ms = timeout_ns < 0 ? -1 : (timeout_ns + 999999) / 1000000;
	if (ms > INT_MAX) ms = INT_MAX;
	int n = epoll_wait(ep, evs, max, (int)ms);
	if (n < 0) return errno == EINTR ? 0 : -1;
	int k = 0;
	for (int i = 0; i < n; i++)
	{
		int fd = evs[i].data.fd;
		unsigned e = evs[i].events;
		if (fd == wake_fd)
		{
			unsigned long long v;
			(void)!read(wake_fd, &v, sizeof v);
			continue;
		}
		if (e & (EPOLLIN | EPOLLRDHUP | EPOLLHUP | EPOLLERR)) out[k++] = fd * 2;
		if (e & (EPOLLOUT | EPOLLHUP | EPOLLERR)) out[k++] = fd * 2 + 1;
	}
	return k;
}

// Interrupts a coro_poll_wait running on another thread.
void coro_poll_wake(void)
{
	unsigned long long one = 1;
	(void)!write(wake_fd, &one, sizeof one);
}

// Called before close(fd). epoll watches the open file, not the fd: while a dup of fd is still open
// (or a fork child's copy), closing fd alone leaves a registration that reports the old fd number.
void coro_poll_forget(int fd)
{
	(void)epoll_ctl(ep, EPOLL_CTL_DEL, fd, NULL);
}

#else

#include <sys/event.h>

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

// kqueue drops an fd's events when that fd is closed, dup or not.
void coro_poll_forget(int fd)
{
	(void)fd;
}

#endif

int coro_nonblock(int fd)
{
	int flags = fcntl(fd, F_GETFL, 0);
	if (flags < 0) return -1;
	return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

int coro_cloexec(int fd)
{
	int flags = fcntl(fd, F_GETFD, 0);
	if (flags < 0) return -1;
	return fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
}
