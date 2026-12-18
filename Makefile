LIB = --libdir . --lib coro

test:
	c3c compile-test $(LIB) test/*.c3
	c3c compile-test -O2 $(LIB) test/*.c3

# x86_64 build, runs under Rosetta on Apple Silicon.
test-x64:
	c3c compile-test --target macos-x64 $(LIB) test/*.c3
	c3c compile-test --target macos-x64 -O2 $(LIB) test/*.c3

clean:
	rm -rf build out

.PHONY: test test-x64 clean
