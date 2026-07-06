#!/bin/bash
# Cross-build a static OpenSSH sftp-server for the FlashForge AD5X (Ingenic XBurst II).
set -euxo pipefail

BR_BRANCH="2024.02.x"          # Buildroot LTS maintenance branch (always exists)
SRC=/home/build/buildroot
OUT=/home/build/out
mkdir -p "$OUT"

if [ ! -d "$SRC" ]; then
    git clone --depth 1 -b "$BR_BRANCH" https://github.com/buildroot/buildroot "$SRC"
fi
cd "$SRC"

# Always start from a clean output tree. The dl/ cache (sibling of output/) and
# the buildroot git checkout survive this, so no source re-download - only a
# clean toolchain + package rebuild. Required when the pinned ABI changes.
rm -rf output/

# --- Buildroot config pinned to the AD5X ABI ---------------------------------
# ABI target (read off /usr/sbin/dropbear on the AD5X):
#   mipsel, O32, mips32r2, NaN2008, hard-float, FP64 (fp_abi=6), glibc 2.33.
# The kernel REQUIRES NaN2008 - legacy-NaN binaries get ENOEXEC ("syntax error: (").
#
# Buildroot constraint chain (see arch/Config.in.mips + top-level Config.in):
#   1. NaN2008 choice only visible for mips_32r5/64r5 (NOT 32r2) -> use mips_32r5.
#   2. The "2008" NaN option has `depends on !BR2_MIPS_SOFT_FLOAT`, and
#      BR2_MIPS_SOFT_FLOAT defaults to y -> MUST be explicitly disabled.
#   3. musl does not support the nan2008 MIPS ABI -> glibc is required.
#   4. CRITICAL CONTRADICTION: BR2_STATIC_LIBS has `depends on !BR2_TOOLCHAIN_USES_GLIBC`,
#      i.e. it is FORBIDDEN with glibc. So a fully-static toolchain config is impossible.
#      glibc forces BR2_SHARED_LIBS, which enables BR2_PIC_PIE (PIE) -> dynamic binary.
#
# Resolution: build the shared+static toolchain (BR2_SHARED_STATIC_LIBS guarantees the
# .a archives exist), let openssh build normally, then MANUALLY re-link sftp-server
# with `-static -no-pie` as a post-build step so it has zero runtime glibc dependency
# (the AD5X ships glibc 2.33; buildroot's glibc is 2.38+ and its dynamic symbols
#  __isoc23_* / strlcpy / close_range would not resolve on the device).
cat > configs/ad5x_sftp_defconfig <<'EOF'
BR2_mipsel=y
BR2_mips_32r5=y
# BR2_MIPS_SOFT_FLOAT is not set
BR2_MIPS_FP32_MODE_64=y
BR2_MIPS_ENABLE_NAN_2008=y
BR2_TOOLCHAIN_BUILDROOT_GLIBC=y
BR2_SHARED_STATIC_LIBS=y
BR2_PACKAGE_OPENSSH=y
BR2_TARGET_ROOTFS_TAR=y
EOF

make ad5x_sftp_defconfig
make olddefconfig

echo "=== config sanity ==="
grep -E "BR2_GCC_TARGET_NAN|BR2_MIPS_SOFT_FLOAT|BR2_MIPS_FP32_MODE_64=|BR2_SHARED_STATIC_LIBS=|BR2_SHARED_LIBS=|BR2_PIC_PIE=|BR2_TOOLCHAIN_BUILDROOT_GLIBC=" .config || true

make -j"$(nproc)"

# --- manually re-link sftp-server STATIC --------------------------------------
SSHDIR=$(ls -d output/build/openssh-*/ | head -1)
cd "$SSHDIR"
echo "=== openssh build dir: $SSHDIR ==="
echo "=== original (dynamic PIE) sftp-server from buildroot ==="
file sftp-server || true

# OpenSSH sftp-server recipe:
#   $(LD) -o $@ $(SFTPSERVER_OBJS) $(LDFLAGS) -lssh -lopenbsd-compat -lssh $(LIBS)
# Override LDFLAGS to force static + no-PIE. LIBS (-lcrypto -lssl -lz -latomic ...)
# is preserved from configure and resolves to the .a archives in the sysroot.
rm -f sftp-server
make sftp-server LDFLAGS="-static -no-pie -L. -Lopenbsd-compat/"

echo "=== re-linked sftp-server ==="
file sftp-server

READELF=$(find ../../host/bin -name '*readelf' | head -1)

# --- hard verification: MUST be static (no interpreter) + nan2008 + hard-float -
INTERP=$("$READELF" -l sftp-server 2>/dev/null | grep "Requesting program interpreter" || true)
if [ -n "$INTERP" ]; then
    echo "FATAL: sftp-server is still DYNAMIC (has program interpreter): $INTERP" >&2
    exit 1
fi
NAN=$("$READELF" -h sftp-server | grep -E "nan2008" || true)
if [ -z "$NAN" ]; then
    echo "FATAL: sftp-server is NOT nan2008 - kernel will ENOEXEC it" >&2
    exit 1
fi
echo "=== PASS: static + nan2008 confirmed ==="

cp sftp-server "$OUT/sftp-server"
"$READELF" -h -A "$OUT/sftp-server" | tee "$OUT/readelf.txt"
file "$OUT/sftp-server" | tee "$OUT/file.txt"
echo "=== DONE: $OUT/sftp-server ==="
