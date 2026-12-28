# Linux release ABI floor. Build on amd64, cross-compile the arm64 leg.
FROM ubuntu:22.04@sha256:f8094bc50f643efc04935a4bc01e4050c7e117cfaefc6653c8215aa876f7762f
RUN set -eu; export DEBIAN_FRONTEND=noninteractive; \
    apt-get -o Acquire::Retries=3 -o APT::Update::Error-Mode=any update; \
    apt-get -o Acquire::Retries=3 install -y --no-install-recommends ca-certificates; \
    sed -i 's|^deb http://|deb [arch=amd64] https://|' /etc/apt/sources.list; \
    for suite in jammy jammy-updates jammy-security; do \
      echo "deb [arch=arm64] https://ports.ubuntu.com/ubuntu-ports $suite main universe" >> /etc/apt/sources.list; \
    done; \
    dpkg --add-architecture arm64; \
    apt-get -o Acquire::Retries=3 -o APT::Update::Error-Mode=any update; \
    apt-get -o Acquire::Retries=3 install -y --no-install-recommends \
      curl git zstd build-essential perl pkg-config file binutils python3 cmake \
      libssl-dev libssl-dev:arm64 gcc-aarch64-linux-gnu g++-aarch64-linux-gnu \
      libc6-dev-arm64-cross binutils-aarch64-linux-gnu qemu-user; \
    rm -rf /var/lib/apt/lists/*; touch /opt/edgecode-jammy-v1
