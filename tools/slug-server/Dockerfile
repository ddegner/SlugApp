# Build the worker from tools/slug-server/bundle.sh's allowlisted context.
FROM docker.io/library/swift:6.4-noble@sha256:bebbd782deedca01bba833c13bc9c59fdedfe021d6ef297d257e2ea316998a64 AS heif
# Keep the same decoder and strict size checks in tests and in the worker.
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    build-essential cmake curl pkg-config libde265-dev libaom-dev libavcodec-dev libavutil-dev && rm -rf /var/lib/apt/lists/*
WORKDIR /heif
RUN curl -fsSL --retry 3 https://github.com/strukturag/libheif/releases/download/v1.23.7/libheif-1.23.7.tar.gz -o source.tar.gz && \
    echo 'f7483e818503ea6224c8863e4a56ac02c7089021a98472c811c12aa19faf2475  source.tar.gz' | sha256sum -c - && \
    tar -xzf source.tar.gz --strip-components=1
RUN --network=none cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local \
    -DCMAKE_INSTALL_LIBDIR=lib -DBUILD_TESTING=OFF -DBUILD_DOCUMENTATION=OFF -DWITH_EXAMPLES=OFF \
    -DWITH_GDK_PIXBUF=OFF -DENABLE_PLUGIN_LOADING=OFF -DWITH_LIBDE265=ON -DWITH_AOM_DECODER=ON -DWITH_FFMPEG_DECODER=ON \
    -DWITH_X265=OFF -DWITH_AOM_ENCODER=OFF -DWITH_X264=OFF -DWITH_OpenH264_DECODER=OFF -DWITH_LIBSHARPYUV=OFF && \
    cmake --build build --parallel 4 && DESTDIR=/out cmake --install build && \
    install -D /out/usr/local/lib/libheif.so.1 /pinned/libheif.so.1

FROM docker.io/library/swift:6.4-noble@sha256:bebbd782deedca01bba833c13bc9c59fdedfe021d6ef297d257e2ea316998a64 AS toolchain
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    libacl1-dev libexpat1-dev libssl-dev libraw-dev libvips-dev libheif-plugin-libde265 libavcodec60 pkg-config && rm -rf /var/lib/apt/lists/*
COPY --from=heif /out/usr/local/include/libheif/ /usr/local/include/libheif/
# Noble also installs its own libheif with libvips. Its multiarch search
# order differs between arm64 and amd64. Select one ABI for the entire process.
COPY --from=heif /pinned/ /opt/slug/lib/
RUN ln -s libheif.so.1 /opt/slug/lib/libheif.so
ENV LD_LIBRARY_PATH=/opt/slug/lib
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
RUN --network=none swift build -j 4 -c release -Xcc -I/usr/local/include -Xswiftc -L/opt/slug/lib --product slug-server-worker && \
    cp .build/release/slug-server-worker /usr/local/bin/slug-server && \
    swift build -j 4 -c release -Xcc -I/usr/local/include -Xswiftc -L/opt/slug/lib --build-tests -Xswiftc -enable-testing && \
    ln -s /src/.build/release/SlugWorkerTests-test-runner /usr/local/bin/slug-tests && /usr/local/bin/slug-tests -l

FROM docker.io/library/swift:6.4-noble-slim@sha256:4ac83d10b2403cabf73a006681de0b173b9cb6f9102239649bf7c8203615518f
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    libacl1 libexpat1 libssl3t64 libraw23t64 libvips42t64 libheif-plugin-libde265 libavcodec60 && rm -rf /var/lib/apt/lists/*
COPY --from=heif /pinned/ /opt/slug/lib/
ENV LD_LIBRARY_PATH=/opt/slug/lib
COPY --from=builder /usr/local/bin/slug-server /usr/local/bin/slug-server
RUN ldd /usr/local/bin/slug-server | grep -F 'libheif.so.1 => /opt/slug/lib/libheif.so.1' && \
    ldd /opt/slug/lib/libheif.so.1 | grep -F 'libavcodec.so.60 =>' && \
    test ! -e /usr/bin/swiftc && test ! -e /usr/local/swift/usr/bin/swiftc && /usr/local/bin/slug-server --version
USER 1000:1000
ENTRYPOINT ["/usr/local/bin/slug-server"]
