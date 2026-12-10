# Builder for the Eight Pod Debian RAM image (arm64 native).
FROM debian:trixie
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      mmdebstrap squashfs-tools cpio xz-utils zstd gzip busybox-static device-tree-compiler \
      ca-certificates curl file kmod python3 openssh-client \
      gcc libc6-dev \
      qemu-system-arm \
    && rm -rf /var/lib/apt/lists/*
