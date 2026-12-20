module sync_test;
import coro @public; // @public: the parked counts

// Holders yield while locked: a std Mutex here would block the waiting tasks' workers.
coro::Lock mu;
int counter;

fn void add_slowly(void* arg)
{
	for (int i = 0; i < 100; i++)
	{
		mu.lock();
		int v = counter;
		coro::yield();
		counter = v + 1;
		mu.unlock();
	}
}

fn void test_lock_across_yield() @test
{
	mu.init()!!;
	defer mu.destroy();
	counter = 0;
	for (int i = 0; i < 20; i++) coro::spawn_ptr(&add_slowly, null)!!;
	coro::run(4)!!;
	assert(counter == 2000, "counter %d", counter);
}

fn void test_lock_outside_task() @test
{
	mu.init()!!;
	defer mu.destroy();
	mu.lock();
	mu.unlock();
	mu.lock();
	mu.unlock();
}

fn void lock_twice(void* arg)
{
	mu.lock();
	mu.lock();
}

fn void test_lock_relock_is_deadlock() @test
{
	mu.init()!!;
	defer mu.destroy();
	coro::spawn_ptr(&lock_twice, null)!!;
	assert(@catch(coro::run(2)) == coro::DEADLOCK);
	assert(coro::parked[coro::Wait.LOCK.ordinal] == 1);
	// Leave the parked task runnable, so it finishes and later tests start clean.
	mu.unlock();
	mu.unlock();
	coro::run(1)!!;
}

coro::WaitGroup wg;
int finished;
int seen;

fn void nap_then_done(void* arg)
{
	coro::sleep_ms(5);
	mu.lock();
	finished++;
	mu.unlock();
	wg.done();
}

fn void wait_all(void* arg)
{
	wg.wait();
	@atomic_store(seen, finished); // both waiters write it
}

fn void test_wait_group() @test
{
	mu.init()!!;
	defer mu.destroy();
	wg.init()!!;
	defer wg.destroy();
	finished = 0;
	seen = -1;
	coro::spawn_ptr(&wait_all, null)!!;
	coro::spawn_ptr(&wait_all, null)!!;
	wg.add(10);
	for (int i = 0; i < 10; i++) coro::spawn_ptr(&nap_then_done, null)!!;
	coro::run(4)!!;
	assert(seen == 10, "waiter saw %d", seen);
}

fn void test_wait_group_zero_returns() @test
{
	wg.init()!!;
	defer wg.destroy();
	wg.wait();
	wg.add(2);
	wg.done();
	wg.done();
	wg.wait();
}
