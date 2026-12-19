<*
 Lock and WaitGroup: 100 tasks move money between accounts while holding a Lock across a sleep,
 which a std Mutex must never do. A WaitGroup lets the auditor wait for all of them.
 Run: c3c compile-run --libdir . --lib coro examples/bank.c3
*>
module bank;
import std::io, coro;

const int TELLERS = 100;

struct Bank
{
	coro::Lock lock;
	coro::WaitGroup tellers;
	int[4] accounts;
}

fn void teller(Bank* bank, int id)
{
	defer bank.tellers.done();
	bank.lock.lock();
	defer bank.lock.unlock();
	int from = id % 4;
	int to = (id + 1) % 4;
	int amount = bank.accounts[from] / 2;
	bank.accounts[from] -= amount;
	coro::sleep_ms(1); // the task parks with the lock held; other tellers park in lock()
	bank.accounts[to] += amount;
}

fn void auditor(Bank* bank)
{
	bank.tellers.wait();
	int total;
	foreach (a : bank.accounts) total += a;
	io::printfn("accounts %s, total %d (always 400)", bank.accounts, total);
}

fn void main()
{
	Bank bank = { .accounts = { 100, 100, 100, 100 } };
	bank.lock.init()!!;
	defer bank.lock.destroy();
	bank.tellers.init()!!;
	defer bank.tellers.destroy();
	bank.tellers.add(TELLERS); // before spawning, so wait() can't see a count of 0 too early
	coro::spawn(&auditor, &bank)!!;
	for (int i = 0; i < TELLERS; i++) coro::spawn(&teller, &bank, i)!!;
	coro::run()!!;
}
