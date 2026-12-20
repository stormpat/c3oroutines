# lldb command `coro_vars`: prints the scheduler's counters in a stopped or hung test process.
# Used by test/stress.sh; by hand: lldb -p PID -o "command script import test/lldb_vars.py" -o coro_vars
import lldb

COUNTERS = ["io_waiting", "timer_count", "active", "polling", "idle", "waking", "offloaded", "stopping", "deadlocked"]


def coro_vars(debugger, command, result, internal):
    target = debugger.GetSelectedTarget()
    process = target.GetProcess()
    err = lldb.SBError()
    for name in COUNTERS + ["parked"]:
        syms = target.FindSymbols("coro." + name)
        if not syms.GetSize():
            print(name, "not found")
            continue
        sym = syms[0].symbol
        addr = sym.GetStartAddress().GetLoadAddress(target)
        size = sym.GetSize() or 8
        if name == "parked":  # one usz per Wait kind
            print(name, [process.ReadUnsignedFromMemory(addr + 8 * i, 8, err) for i in range(size // 8)])
            continue
        print(name, process.ReadUnsignedFromMemory(addr, min(size, 8), err))


def __lldb_init_module(debugger, internal):
    debugger.HandleCommand("command script add -f lldb_vars.coro_vars coro_vars")
