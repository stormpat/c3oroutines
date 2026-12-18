// Go side of bench/run.sh. Each benchmark prints `key value best`, where best is min or max.
// Keep the workloads in step with bench/c3/bench.c3.
package main

import (
	"fmt"
	"io"
	"net"
	"runtime"
	"sync"
	"syscall"
	"time"
)

func fib(n int64) int64 {
	if n < 2 {
		return n
	}
	return fib(n-1) + fib(n-2)
}

func maxRSSBytes() int64 {
	var u syscall.Rusage
	syscall.Getrusage(0, &u)
	if runtime.GOOS == "darwin" {
		return int64(u.Maxrss)
	}
	return int64(u.Maxrss) * 1024
}

func memKB() float64 {
	const parked = 100_000
	gate := make(chan int)
	var wg sync.WaitGroup
	wg.Add(parked)
	before := maxRSSBytes()
	for i := 0; i < parked; i++ {
		go func() { <-gate; wg.Done() }()
	}
	time.Sleep(200 * time.Millisecond) // every waiter runs and parks meanwhile
	after := maxRSSBytes()
	close(gate)
	wg.Wait()
	return float64(after-before) / parked / 1024
}

func spawnNs() float64 {
	const spawns = 200_000
	var wg sync.WaitGroup
	wg.Add(spawns)
	start := time.Now()
	for i := 0; i < spawns; i++ {
		go wg.Done()
		if i%100 == 0 {
			runtime.Gosched()
		}
	}
	wg.Wait()
	return float64(time.Since(start).Nanoseconds()) / spawns
}

func pingNs() float64 {
	const rounds = 500_000
	ping, pong := make(chan int), make(chan int)
	done := make(chan struct{})
	start := time.Now()
	go func() {
		for v := range ping {
			pong <- v
		}
		close(done)
	}()
	for i := 0; i < rounds; i++ {
		ping <- i
		<-pong
	}
	close(ping)
	<-done
	return float64(time.Since(start).Nanoseconds()) / rounds
}

func sleepMs() int64 {
	const sleepers = 100_000
	var wg sync.WaitGroup
	wg.Add(sleepers)
	start := time.Now()
	for i := 0; i < sleepers; i++ {
		go func() { time.Sleep(10 * time.Millisecond); wg.Done() }()
	}
	wg.Wait()
	return time.Since(start).Milliseconds()
}

var fibs [32]int64

func fibNs(procs int) int64 {
	old := runtime.GOMAXPROCS(procs)
	defer runtime.GOMAXPROCS(old)
	var wg sync.WaitGroup
	wg.Add(len(fibs))
	start := time.Now()
	for i := range fibs {
		go func() { fibs[i] = fib(30); wg.Done() }()
	}
	wg.Wait()
	return time.Since(start).Nanoseconds()
}

func echoKrps() float64 {
	const clients, echoes, msg = 50, 2000, 32
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		panic(err)
	}
	defer ln.Close()
	go func() {
		for i := 0; i < clients; i++ {
			conn, err := ln.Accept()
			if err != nil {
				panic(err)
			}
			go func() {
				defer conn.Close()
				io.Copy(conn, conn)
			}()
		}
	}()
	var wg sync.WaitGroup
	wg.Add(clients)
	start := time.Now()
	for i := 0; i < clients; i++ {
		go func() {
			defer wg.Done()
			conn, err := net.Dial("tcp", ln.Addr().String())
			if err != nil {
				panic(err)
			}
			defer conn.Close()
			out, back := make([]byte, msg), make([]byte, msg)
			for r := 0; r < echoes; r++ {
				conn.Write(out)
				io.ReadFull(conn, back)
			}
		}()
	}
	wg.Wait()
	return float64(clients*echoes) / time.Since(start).Seconds() / 1000
}

func main() {
	// Memory first, while the peak RSS still reflects only this.
	fmt.Printf("mem_kb %.2f min\n", memKB())
	fmt.Printf("spawn_ns %.0f min\n", spawnNs())
	fmt.Printf("ping_ns %.0f min\n", pingNs())
	fmt.Printf("sleep_ms %d min\n", sleepMs())
	fmt.Printf("fib_x %.2f max\n", float64(fibNs(1))/float64(fibNs(runtime.NumCPU())))
	fmt.Printf("echo_krps %.0f max\n", echoKrps())
}
