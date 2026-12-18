LIB = --libdir . --lib coro
SRC = coro.c3l/src/*.c3 test/*.c3 examples/*.c3

test:
	c3c compile-test $(LIB) test/*.c3
	c3c compile-test -O2 $(LIB) test/*.c3

# x86_64 build, runs under Rosetta on Apple Silicon.
test-x64:
	c3c compile-test --target macos-x64 $(LIB) test/*.c3
	c3c compile-test --target macos-x64 -O2 $(LIB) test/*.c3

# TCP echo server on port 8080; try `nc localhost 8080`.
echo:
	c3c compile -O2 $(LIB) examples/echo.c3 -o out/echo
	./out/echo

fmt:
	c3fmt -i $(SRC)

fmt-check:
	c3fmt --check $(SRC)

clean:
	rm -rf build out

.PHONY: test test-x64 echo fmt fmt-check clean
