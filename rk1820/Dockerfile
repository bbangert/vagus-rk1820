# Rockchip's tools need glibc >= 2.17 and libstdc++; trixie's dpkg-deb reads
# the package's zstd members without an extra decompressor.
# Pinned by index digest; the app is arm64-only.
ARG DEBIAN=debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
FROM ${DEBIAN}

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*

COPY pins.env /etc/rk1820/pins.env
COPY rootfs/ /

LABEL org.opencontainers.image.source="https://github.com/bbangert/vagus-rk1820" \
      org.opencontainers.image.description="Vagus app that brings up the RK1820 NPU card; contains no Rockchip files" \
      org.opencontainers.image.licenses="Apache-2.0"

ENTRYPOINT ["/usr/bin/rk1820-run"]
