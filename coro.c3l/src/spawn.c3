module coro;
import coro::spawn1, coro::spawn2, coro::spawn3, coro::spawn4;

<*
 Starts func(args) as a new task, like Go's `go f(a, b)`. Spawned before run(), it starts when run() does.
 The args are copied now, onto the shared heap, so locals and temporaries are fine; a pointer arg still
 has to stay valid while the task uses it. For a stack bigger than 64 KB, use spawn_ptr().

 shortcut: up to four args; pass a struct for more.
 @require $vaarg.len <= 4 : "spawn() takes up to four args; pass a struct for more"
*>
macro void? spawn($func, ...)
{
	$switch $vaarg.len:
		$case 0:
			return spawn_ptr(fn void (void* arg) => $func(), null);
		$case 1:
			var $Args = Args1{$Typeof($vaarg[0])};
			$Args* args = alloc::new(task_heap(), $Args, { $vaarg[0] });
			CoroFn run = fn void (void* arg)
			{
				$Args* a = arg;
				defer alloc::free(task_heap(), a);
				$func(a.a);
			};
			return @start(run, args);
		$case 2:
			var $Args = Args2{$Typeof($vaarg[0]), $Typeof($vaarg[1])};
			$Args* args = alloc::new(task_heap(), $Args, { $vaarg[0], $vaarg[1] });
			CoroFn run = fn void (void* arg)
			{
				$Args* a = arg;
				defer alloc::free(task_heap(), a);
				$func(a.a, a.b);
			};
			return @start(run, args);
		$case 3:
			var $Args = Args3{$Typeof($vaarg[0]), $Typeof($vaarg[1]), $Typeof($vaarg[2])};
			$Args* args = alloc::new(task_heap(), $Args, { $vaarg[0], $vaarg[1], $vaarg[2] });
			CoroFn run = fn void (void* arg)
			{
				$Args* a = arg;
				defer alloc::free(task_heap(), a);
				$func(a.a, a.b, a.c);
			};
			return @start(run, args);
		$default:
			var $Args = Args4{$Typeof($vaarg[0]), $Typeof($vaarg[1]), $Typeof($vaarg[2]), $Typeof($vaarg[3])};
			$Args* args = alloc::new(task_heap(), $Args, { $vaarg[0], $vaarg[1], $vaarg[2], $vaarg[3] });
			CoroFn run = fn void (void* arg)
			{
				$Args* a = arg;
				defer alloc::free(task_heap(), a);
				$func(a.a, a.b, a.c, a.d);
			};
			return @start(run, args);
	$endswitch
}

// Starts run(args), freeing args when that fails.
macro void? @start(CoroFn run, args) @private
{
	if (catch err = spawn_ptr(run, args))
	{
		alloc::free(task_heap(), args);
		return err~;
	}
}

module coro::spawn1 <Ta>;
struct Args1
{
	Ta a;
}

module coro::spawn2 <Ta, Tb>;
struct Args2
{
	Ta a;
	Tb b;
}

module coro::spawn3 <Ta, Tb, Tc>;
struct Args3
{
	Ta a;
	Tb b;
	Tc c;
}

module coro::spawn4 <Ta, Tb, Tc, Td>;
struct Args4
{
	Ta a;
	Tb b;
	Tc c;
	Td d;
}
