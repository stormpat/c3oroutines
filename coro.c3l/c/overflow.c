// Stack overflow message. A task that runs off its stack hits the guard below it and gets SIGBUS
// (macOS) or SIGSEGV (Linux). The handler runs on an alternate stack (each worker's, and the main
// thread's), since the task's own stack is full. It says so when the fault address is in the running
// coroutine's guard, then puts the old handler back and returns: the fault repeats and ends the
// process as it did without us.

#include <signal.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define ALT_SIZE (64 * 1024)

bool coro_in_guard(void* addr); // coro.c3

static struct sigaction old_segv, old_bus;
static _Thread_local stack_t old_alt;
static _Thread_local void* alt;

static void on_fault(int sig, siginfo_t* info, void* ctx) {
	(void)ctx;
	if (coro_in_guard(info->si_addr)) {
		static const char msg[] = "coro: task stack overflow; give spawn() a bigger stack_size\n";
		(void)!write(2, msg, sizeof msg - 1);
	}
	sigaction(sig, sig == SIGBUS ? &old_bus : &old_segv, NULL);
}

int coro_fault_init(void) {
	struct sigaction sa;
	memset(&sa, 0, sizeof sa);
	sa.sa_sigaction = on_fault;
	sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
	sigemptyset(&sa.sa_mask);
	return sigaction(SIGSEGV, &sa, &old_segv) | sigaction(SIGBUS, &sa, &old_bus);
}

// Gives this thread an alternate stack unless it has one (the main thread's from init, or the
// program's own); returns 1 when it did. Without one the handler can't run, and the process dies
// silently as before.
int coro_alt_stack_on(void) {
	stack_t cur;
	if (sigaltstack(NULL, &cur) || !(cur.ss_flags & SS_DISABLE)) return 0;
	alt = malloc(ALT_SIZE);
	if (!alt) return 0;
	stack_t ss = { .ss_sp = alt, .ss_size = ALT_SIZE };
	if (!sigaltstack(&ss, &old_alt)) return 1;
	free(alt);
	alt = NULL;
	return 0;
}

void coro_alt_stack_off(void) {
	if (!alt) return;
	sigaltstack(&old_alt, NULL);
	free(alt);
	alt = NULL;
}
