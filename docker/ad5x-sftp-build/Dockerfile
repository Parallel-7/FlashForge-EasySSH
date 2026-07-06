# Builds a static OpenSSH sftp-server for the FlashForge AD5X (Ingenic XBurst II).
# Target ABI (read off the AD5X's own binaries): mipsel, O32, mips32r2, NaN2008,
# musl + fully static so it does not depend on the on-device glibc 2.33.
FROM debian:12

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential wget cpio unzip rsync bc bzip2 xz-utils gzip tar \
        python3 file git ca-certificates sed patch perl libncurses-dev \
    && rm -rf /var/lib/apt/lists/*

# Buildroot refuses to run as root.
RUN useradd -m build
USER build
WORKDIR /home/build

COPY --chown=build:build build.sh /home/build/build.sh
RUN chmod +x /home/build/build.sh

CMD ["bash", "/home/build/build.sh"]
