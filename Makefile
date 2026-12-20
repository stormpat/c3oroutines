LIB = --libdir . --lib coro
SRC = coro.c3l/src/*.c3 test/*.c3 examples/*.c3 bench/c3/*.c3

test:
	c3c compile-test $(LIB) test/*.c3 bench/c3/httpd.c3
	c3c compile-test -O2 $(LIB) test/*.c3 bench/c3/httpd.c3

# Tests under ThreadSanitizer: slow, so not part of test. Run it after changing the scheduler or a lock.
# Races can be rare, so every report is kept in out/tsan/<time>/.
test-tsan:
	@d=out/tsan/$$(date +%Y%m%d-%H%M%S); mkdir -p $$d; \
	TSAN_OPTIONS=log_path=$$d/race c3c compile-test --sanitize=thread --max-stack-object-size 128 \
		$(LIB) test/*.c3 bench/c3/httpd.c3 && rmdir $$d || { cat $$d/race.* 2>/dev/null; echo "kept in $$d"; exit 1; }

# Tests under AddressSanitizer: use-after-free, heap and stack overflows. c3c has no use-after-return check.
test-asan:
	c3c compile-test --sanitize=address --max-stack-object-size 128 $(LIB) test/*.c3 bench/c3/httpd.c3

# x86_64 build, runs under Rosetta on Apple Silicon.
test-x64:
	c3c compile-test --target macos-x64 $(LIB) test/*.c3 bench/c3/httpd.c3
	c3c compile-test --target macos-x64 -O2 $(LIB) test/*.c3 bench/c3/httpd.c3

# Tests on Linux x86_64 in Docker. The image has no source: the repo is mounted, so edits need no rebuild.
test-linux:
	docker build --platform linux/amd64 -t c3oroutines-linux - < Dockerfile
	docker run --rm --platform linux/amd64 -v "$(CURDIR)":/src c3oroutines-linux

# Runs the tests RUNS times, keeping a log of every bad run in out/stress/. LOAD=load adds CPU load.
RUNS ?= 100
OPT ?= -O0
stress:
	test/stress.sh $(RUNS) $(OPT) $(LOAD)

stress-linux:
	docker run --rm --platform linux/amd64 -e COMMIT=$(shell git describe --always --dirty) \
		-v "$(CURDIR)":/src c3oroutines-linux test/stress.sh $(RUNS) $(OPT) $(LOAD)

# Native on Apple Silicon. The first build compiles c3c from source, so it takes a while.
test-linux-arm64:
	docker build --platform linux/arm64 -t c3oroutines-linux-arm64 - < Dockerfile.arm64
	docker run --rm --platform linux/arm64 -v "$(CURDIR)":/src c3oroutines-linux-arm64

stress-linux-arm64:
	docker run --rm --platform linux/arm64 -e COMMIT=$(shell git describe --always --dirty) \
		-v "$(CURDIR)":/src c3oroutines-linux-arm64 test/stress.sh $(RUNS) $(OPT) $(LOAD)

# TCP echo server on port 8080; try `nc localhost 8080`.
echo:
	c3c compile -O2 $(LIB) examples/echo.c3 -o out/echo
	./out/echo

# Builds and runs every example but the servers, which run until stopped.
examples:
	for f in $(filter-out examples/echo.c3 examples/graceful.c3,$(wildcard examples/*.c3)); do \
		echo "== $$f"; c3c compile -O2 $(LIB) $$f -o out/example && ./out/example || exit 1; \
	done

# c3oroutines vs Go; writes bench/RESULTS.md.
bench:
	./bench/run.sh

# Only the HTTP rows, printed; needs wrk.
bench-http:
	./bench/http.sh

fmt:
	c3fmt -i $(SRC)

fmt-check:
	c3fmt --check $(SRC)

clean:
	rm -rf build out

.PHONY: test test-tsan test-asan test-x64 test-linux test-linux-arm64 stress stress-linux stress-linux-arm64 echo examples bench bench-http fmt fmt-check clean
