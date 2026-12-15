# syntax=docker/dockerfile:1
# Both components come from WAL-G v3.0.10. Build on a native runner per platform.
FROM golang:1.27.5-trixie@sha256:0927a69e8e51ee2a7c8a9eebd81faf0dc9b363f3192a7e84f8c9b41635565f3c AS build
WORKDIR /src
RUN set -eu; \
    curl -fsSL --retry 3 https://codeload.github.com/wal-g/wal-g/tar.gz/c4f30d45e0ff829df1ca68033992e48c16051fcc -o /tmp/source.tar.gz; \
    echo '6a9fa9445676ec3a167b256b29e175deb3a72865143980be539c2fa309b282f3  /tmp/source.tar.gz' | sha256sum -c -; \
    tar -xzf /tmp/source.tar.gz --strip-components=1; \
    mkdir -p /out/licenses; \
    find . -maxdepth 1 -iname 'licen*' -type f -exec cp {} /out/licenses/ \;
WORKDIR /src/cmd/pg/exporter
ENV GOTOOLCHAIN=local CGO_ENABLED=0 GOFLAGS=-trimpath
RUN go mod download && go mod verify && go test -mod=readonly ./... && \
    go build -mod=readonly -ldflags="-s -w" -o /out/walg-exporter .

ARG TARGETARCH
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) arch=amd64; hash=03ead332e08282be8e57dc10762fd2c418ba6a38262f6e3d096252ef45339fd5 ;; \
      arm64) arch=aarch64; hash=b472c96cf4b34377bf45a7c2cc3bc7a60e8eef369c7e956786143bebd378ed0c ;; \
      *) echo "Unsupported architecture $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    name="wal-g-pg-24.04-$arch"; \
    curl -fsSL --retry 3 "https://github.com/wal-g/wal-g/releases/download/v3.0.10/$name.tar.gz" -o /tmp/pg.tar.gz; \
    echo "$hash  /tmp/pg.tar.gz" | sha256sum -c -; \
    tar -xOzf /tmp/pg.tar.gz "$name" > /out/wal-g; \
    chmod 0755 /out/wal-g

FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
LABEL org.opencontainers.image.source="https://github.com/swaptacular/swpt-wal-g-exporter" \
      org.opencontainers.image.description="Official WAL-G PostgreSQL exporter packaged for Spilo"
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates coreutils daemontools && \
    rm -rf /var/lib/apt/lists/*
COPY --from=build /out/licenses/ /usr/share/doc/wal-g/
COPY LICENSE /usr/share/doc/swpt-wal-g-exporter/LICENSE
COPY --from=build /out/wal-g /out/walg-exporter /usr/local/bin/
COPY --chmod=0755 entrypoint wal-g-timeout /usr/local/bin/
# WAL-G looks up the current user even for storage-only commands.
RUN echo 'exporter:x:65532:' >> /etc/group && \
    echo 'exporter:x:65532:65532:WAL-G exporter:/tmp:/usr/sbin/nologin' >> /etc/passwd
USER 65532:65532
ENV HOME=/tmp
EXPOSE 9351
ENTRYPOINT ["/usr/local/bin/entrypoint"]
