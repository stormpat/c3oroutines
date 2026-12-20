# Linux test environment: `make test-linux` builds this and runs `make test` on the mounted source.
# This uses c3c's x86_64 Linux release, emulated on Apple Silicon. Linux arm64: Dockerfile.arm64.
FROM --platform=linux/amd64 debian:bookworm-slim

ARG C3C_VERSION=0.8.7

RUN apt-get update \
	&& apt-get install -y --no-install-recommends ca-certificates curl gcc libc6-dev make \
	&& rm -rf /var/lib/apt/lists/*

RUN curl -fsSL "https://github.com/c3lang/c3c/releases/download/v${C3C_VERSION}/c3-linux.tar.gz" \
	| tar -xz -C /opt \
	&& ln -s /opt/c3/c3c /usr/local/bin/c3c

WORKDIR /src
CMD ["make", "test"]
