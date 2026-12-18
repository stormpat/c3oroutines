LIB = --libdir . --lib coro
SRC = coro.c3l/src/*.c3 test/*.c3

test:
	c3c compile-test $(LIB) test/*.c3
	c3c compile-test -O2 $(LIB) test/*.c3

# x86_64 build, runs under Rosetta on Apple Silicon.
test-x64:
	c3c compile-test --target macos-x64 $(LIB) test/*.c3
	c3c compile-test --target macos-x64 -O2 $(LIB) test/*.c3

fmt:
	c3fmt -i $(SRC)

fmt-check:
	c3fmt --check $(SRC)

clean:
	rm -rf build out

.PHONY: test test-x64 fmt fmt-check clean
