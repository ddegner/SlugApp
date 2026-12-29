# Build the worker from tools/slug-server/bundle.sh's allowlisted context.
FROM docker.io/library/swift:6.4-noble@sha256:bebbd782deedca01bba833c13bc9c59fdedfe021d6ef297d257e2ea316998a64 AS toolchain
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    libacl1-dev libexpat1-dev libssl-dev libraw-dev libvips-dev libheif-plugin-libde265 pkg-config && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY Package.swift .
COPY Config Config
COPY Sources Sources
COPY ThirdParty ThirdParty
COPY Tests Tests

FROM toolchain AS host-builder
# FoundationXML otherwise binds the host command to Noble's libxml2 ABI.
# Keep the host independent of the distribution's XML and ICU versions.
RUN --network=none set -eu; lib="$(dirname "$(find /usr/lib -name libxml2.a -print -quit)")"; \
    mkdir /tmp/slug-static; \
    printf 'GROUP ( %s )\n' "$lib/libxml2.a $lib/libicuuc.a $lib/libicudata.a $lib/libz.a $lib/liblzma.a" \
        > /tmp/slug-static/libxml2.so; \
    swift build -j 4 -c release --static-swift-stdlib -Xswiftc -L/tmp/slug-static --product slug-server; \
    ! ldd .build/release/slug-server | grep -E 'libxml2|libicu|libswift|not found'

FROM scratch AS host-cli
COPY --from=host-builder /src/.build/release/slug-server /slug-server

FROM toolchain AS builder
RUN --network=none swift build -j 4 -c release --product slug-server-worker && \
    cp .build/release/slug-server-worker /usr/local/bin/slug-server && \
    swift build -j 4 -c release --build-tests -Xswiftc -enable-testing && \
    ln -s /src/.build/release/SlugWorkerTests-test-runner /usr/local/bin/slug-tests && /usr/local/bin/slug-tests -l

FROM docker.io/library/swift:6.4-noble-slim@sha256:4ac83d10b2403cabf73a006681de0b173b9cb6f9102239649bf7c8203615518f
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    libacl1 libexpat1 libssl3t64 libraw23t64 libvips42t64 libheif-plugin-libde265 && rm -rf /var/lib/apt/lists/*
COPY --from=builder /usr/local/bin/slug-server /usr/local/bin/slug-server
RUN test ! -e /usr/bin/swiftc && test ! -e /usr/local/swift/usr/bin/swiftc && /usr/local/bin/slug-server --version
USER 1000:1000
ENTRYPOINT ["/usr/local/bin/slug-server"]
