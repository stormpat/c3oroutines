module parallel_test;
import coro, coro::chan;

// Many producers and consumers on all workers: shakes out races in park/ready and the channel lock.

const int PRODUCERS = 4;
const int CONSUMERS = 4;
const int PER_PRODUCER = 2000;

Chan{int} work;
Chan{int} finished;
long[CONSUMERS] sums;

fn void produce(void* arg)
{
	for (int i = 1; i <= PER_PRODUCER; i++) work.send(i);
	finished.send(1);
}

fn void consume(void* arg)
{
	long* sum = arg;
	while (try v = work.recv()) *sum += v;
}

// Closes work once every producer is done, like a sync.WaitGroup.
fn void close_when_done(void* arg)
{
	for (int i = 0; i < PRODUCERS; i++) finished.recv()!!;
	work.close();
}

fn void round(sz capacity)
{
	work.init(capacity)!!;
	defer work.free();
	finished.init()!!;
	defer finished.free();
	sums = { };
	for (int i = 0; i < CONSUMERS; i++) coro::spawn_ptr(&consume, &sums[i])!!;
	for (int i = 0; i < PRODUCERS; i++) coro::spawn_ptr(&produce, null)!!;
	coro::spawn_ptr(&close_when_done, null)!!;
	coro::run()!!;
	long total;
	foreach (s : sums) total += s;
	assert(total == (long)PRODUCERS * PER_PRODUCER * (PER_PRODUCER + 1) / 2);
}

fn void test_many_unbuffered() @test
{
	for (int i = 0; i < 20; i++) round(0);
}

fn void test_many_buffered() @test
{
	for (int i = 0; i < 20; i++) round(16);
}
