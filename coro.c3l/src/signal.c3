module coro;
import std::io, std::os::posix, std::thread, std::core::mem::vm, libc;

Mutex sig_lock @private;
CInt[2] sig_fds @private = { -1, -1 }; // the handler writes to [1], wait_signal() reads [0]
ulong sig_caught @private; // bit n - 1: signal n has the handler

fn void init_signal() @init @private => sig_lock.init()!!;

// Writes the signal's number to the pipe. Only write(): a handler may call async-signal-safe functions only.
fn void on_signal(CInt sig) @private
{
	Errno saved = libc::errno();
	char b = (char)sig;
	libc::write(sig_fds[1], &b, 1); // non-blocking: a full pipe drops it, while 64 KB of signals wait unread
	libc::errno_set(saved);
}

<*
 Parks the task until a signal arrives, and returns its number. Each signal in sigs is caught from the
 first call that names it on: it no longer kills the process or runs another handler, but waits for
 the next call. Before that call it still has its default action, so call this early, for example in a
 task spawned first. A call returns any caught signal, not only those in sigs, so let one task wait
 for all of them; a second waiting task gets io::BUSY.

 @require sigs.len > 0 : "no signal to wait for"
*>
fn CInt? wait_signal(CInt ...sigs)
{
	catch_all(sigs)!;
	char[1] b;
	read(sig_fds[0], &b)!;
	return b[0];
}

fn void? catch_all(CInt[] sigs) @private
{
	// All checked first, so a bad number catches none; not an assert: those are gone at O2.
	foreach (sig : sigs) if (sig < 1 || sig > 64) return vm::INVALID_ARGS~;
	sig_lock.lock();
	defer sig_lock.unlock();
	if (sig_fds[0] < 0)
	{
		CInt[2] fds;
		if (posix::pipe(&fds)) return io::UNKNOWN_ERROR~;
		// The write end isn't registered: only the handler writes to it, and must never block.
		if (set_cloexec(fds[0]) || set_cloexec(fds[1]) || set_nonblock(fds[1]) || @catch(nonblock(fds[0])))
		{
			libc::close(fds[0]);
			libc::close(fds[1]);
			return io::UNKNOWN_ERROR~;
		}
		sig_fds = fds;
	}
	foreach (sig : sigs)
	{
		if (sig_caught & 1ul << (sig - 1)) continue;
		// On the worker's alternate stack: the kernel's signal frame may not fit in what is left of a task's.
		Sigaction sa = { .sa_handler = &on_signal, .sa_flags = (CInt)(libc::SA_RESTART | libc::SA_ONSTACK) };
		libc::sigemptyset(&sa.sa_mask);
		if (libc::sigaction(sig, &sa, null)) return io::UNKNOWN_ERROR~;
		sig_caught |= 1ul << (sig - 1);
	}
}
