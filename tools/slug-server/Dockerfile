# Build the worker from tools/slug-server/bundle.sh's allowlisted context.
FROM swift:6.4-noble@sha256:bebbd782deedca01bba833c13bc9c59fdedfe021d6ef297d257e2ea316998a64 AS builder
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    libacl1-dev libexpat1-dev libssl-dev libraw-dev libvips-dev libheif-plugin-libde265 pkg-config && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY . .
RUN --network=none swift build -j 4 -c release --product slug-server && \
    cp .build/release/slug-server /usr/local/bin/slug-server && \
    swift build -j 4 -c release --build-tests -Xswiftc -enable-testing && \
    ln -s /src/.build/release/SlugWorkerTests-test-runner /usr/local/bin/slug-tests && /usr/local/bin/slug-tests -l

FROM swift:6.4-noble@sha256:bebbd782deedca01bba833c13bc9c59fdedfe021d6ef297d257e2ea316998a64
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    libacl1 libexpat1 libssl3t64 libraw23t64 libvips42t64 libheif-plugin-libde265 && rm -rf /var/lib/apt/lists/*
COPY --from=builder /usr/local/bin/slug-server /usr/local/bin/slug-server
USER 1000:1000
ENTRYPOINT ["/usr/local/bin/slug-server"]
