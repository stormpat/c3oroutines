<*
 Lock and WaitGroup: 100 tasks move money between accounts while holding a Lock across a sleep,
 which a std Mutex must never do. A WaitGroup lets the auditor wait for all of them.
 Run: c3c compile-run --libdir . --lib coro examples/bank.c3
*>
module bank;
import std::io, coro;

const int TELLERS = 100;

coro::Lock lock;
coro::WaitGroup tellers;
int[4] accounts = { 100, 100, 100, 100 };

fn void teller(void* arg)
{
	int id = (int)(iptr)arg;
	defer tellers.done();
	lock.lock();
	defer lock.unlock();
	int from = id % 4;
	int to = (id + 1) % 4;
	int amount = accounts[from] / 2;
	accounts[from] -= amount;
	coro::sleep_ms(1); // the task parks with the lock held; other tellers park in lock()
	accounts[to] += amount;
}

fn void auditor(void* arg)
{
	tellers.wait();
	int total;
	foreach (a : accounts) total += a;
	io::printfn("accounts %s, total %d (always 400)", accounts, total);
}

fn void main()
{
	lock.init()!!;
	defer lock.destroy();
	tellers.init()!!;
	defer tellers.destroy();
	tellers.add(TELLERS); // before spawning, so wait() can't see a count of 0 too early
	coro::spawn_ptr(&auditor, null)!!;
	for (int i = 0; i < TELLERS; i++) coro::spawn_ptr(&teller, (void*)(iptr)i)!!;
	coro::run()!!;
}
