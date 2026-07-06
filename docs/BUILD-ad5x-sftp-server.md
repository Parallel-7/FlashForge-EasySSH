# Building the AD5X `sftp-server` binary

This document explains **why** a custom `sftp-server` is needed for the
FlashForge Adventurer 5X (AD5X) and **how** the committed binary in
`ad5x-series/sftp-server` was produced. The build is fully reproducible via
Docker (see `docker/ad5x-sftp-build/`).

You do **not** need to rebuild it to use the provisioning script — the binary is
committed. This is for anyone who needs to update OpenSSH, change the toolchain,
or port to a new FlashForge MIPS model.

---

## TL;DR

```
docker build -t ad5x-sftp docker/ad5x-sftp-build
docker run --rm -v "$PWD/ad5x-series":/out ad5x-sftp
# -> ad5x-series/sftp-server  (static, nan2008, ~1.3 MB)
```

The build verifies itself and aborts if the binary is dynamic or non-nan2008.

---

## Why a custom sftp-server?

The AD5X ships **Dropbear** SSH on port 22. Dropbear does **not** include an
SFTP server; instead it `exec`s `/usr/libexec/sftp-server` (or
`/usr/lib/openssh/sftp-server`) on each SFTP request. FlashForge's firmware
image has **no** `sftp-server` binary anywhere, so every SFTP client gets
"Connection closed" immediately.

We cross-build OpenSSH's `sftp-server` as a standalone static binary and drop it
where Dropbear looks for it.

---

## Target ABI

Read off `/usr/sbin/dropbear` on a live AD5X (`readelf -h -A`):

| Field            | Value                                      |
| ---------------- | ------------------------------------------ |
| Machine          | MIPS, mipsel (little-endian)               |
| Class            | ELF32, O32 ABI                             |
| ISA              | mips32r5                                   |
| NaN encoding     | **nan2008** (the kernel REQUIRES this)     |
| FP ABI           | Hard float, FP64 (`Tag_GNU_MIPS_ABI_FP=6`) |
| libc             | glibc 2.33                                 |
| Interpreter      | `/lib/ld-linux-mipsn8.so.1`                |

**Critical:** a legacy-NaN binary is rejected by the kernel with `ENOEXEC`
(surfaces as `syntax error: (` in shell). The kernel will not run it. We must
emit nan2008.

A static binary is required because the device's glibc is 2.33 while Buildroot's
is newer (2.38+); a dynamically-linked binary would pull in
`__isoc23_*` / `strlcpy` / `close_range` symbols that the device libc cannot
resolve.

---

## The three Buildroot constraints (and how we defeat them)

The defconfig in `build.sh` is the result of working through a chain of
Buildroot kconfig constraints. None of them are obvious.

### 1. NaN2008 is only selectable for `mips_32r5` (not `32r2`)

`arch/Config.in.mips` only shows the NaN2008 choice for `mips_32r5` / `mips_64r5`.
The AD5X CPU is mips32r5, so:

```
BR2_mipsel=y
BR2_mips_32r5=y
```

### 2. `BR2_MIPS_SOFT_FLOAT` defaults to **y** and hides the NaN2008 option

The NaN2008 entry has `depends on !BR2_MIPS_SOFT_FLOAT`. Buildroot defaults soft
float ON, so the NaN2008 line silently disappears and you get `NaN=legacy`
without any warning. You MUST write it out negated:

```
# BR2_MIPS_SOFT_FLOAT is not set
BR2_MIPS_FP32_MODE_64=y                 # FP64 matches the device
BR2_MIPS_ENABLE_NAN_2008=y
```

### 3. musl cannot do nan2008 → glibc is required

```
BR2_TOOLCHAIN_BUILDROOT_GLIBC=y
```

### 4. THE BIG ONE: glibc **forbids** `BR2_STATIC_LIBS`

`BR2_STATIC_LIBS` carries `depends on !BR2_TOOLCHAIN_USES_GLIBC`. With glibc
selected, Buildroot silently flips to `BR2_SHARED_LIBS`, which enables
`BR2_PIC_PIE` (position-independent executables), producing a **dynamic** binary
no matter what you ask for. There is no kconfig combination that yields
glibc + fully-static.

**Resolution:** build the **shared+static** toolchain
(`BR2_SHARED_STATIC_LIBS=y`). This guarantees the `.a` archives (libc.a,
libcrypto.a, …) exist in the sysroot even though the default link is shared+PIE.
Then, as a **post-build step**, manually re-link just `sftp-server` with
`-static -no-pie`:

```sh
make sftp-server LDFLAGS="-static -no-pie -L. -Lopenbsd-compat/"
```

The OpenSSH sftp-server Makefile recipe is:

```
$(LD) -o $@ $(SFTPSERVER_OBJS) $(LDFLAGS) -lssh -lopenbsd-compat -lssh $(LIBS)
```

Overriding `LDFLAGS` is enough; `LIBS` (`-lcrypto -lssl -lz -latomic …`) is
preserved from `configure` and resolves to the `.a` archives. The result is a
true static EXEC with no program interpreter.

`build.sh` has **hard verification gates** after the re-link: it aborts if
`readelf -l` shows a program interpreter (still dynamic) or if `readelf -h` lacks
`nan2008`.

---

## Full defconfig (committed in `build.sh`)

```
BR2_mipsel=y
BR2_mips_32r5=y
# BR2_MIPS_SOFT_FLOAT is not set
BR2_MIPS_FP32_MODE_64=y
BR2_MIPS_ENABLE_NAN_2008=y
BR2_TOOLCHAIN_BUILDROOT_GLIBC=y
BR2_SHARED_STATIC_LIBS=y
BR2_PACKAGE_OPENSSH=y
BR2_TARGET_ROOTFS_TAR=y
```

---

## Deployment recipe (what `flashforge_init.sh` does on the AD5X)

`/usr/libexec` is **read-only squashfs** and already holds `bluetooth/` plus the
setuid `dbus-daemon-launch-helper`. We must NOT blind-bind over it or we hide
those (and break the printer). The safe sequence:

1. **Stage** the binary on writable storage:
   ```
   /usr/data/ffui/libexec/sftp-server    # /usr/data = mmcblk0p7, ext4
   ```
2. **Merge** the existing `/usr/libexec` contents into the staged dir so the
   bind-mount does not hide them. `cp -a` preserves the setuid bit:
   ```
   cp -a /usr/libexec/. /usr/data/ffui/libexec/
   ```
3. **Bind-mount** the staged dir over `/usr/libexec`:
   ```
   mount --bind /usr/data/ffui/libexec /usr/libexec
   ```
   Dropbear finds `sftp-server` on its next SFTP request — no restart needed.

These three steps live in `deploy_ad5x_sftp()` in `flashforge_init.sh`.

---

## Persistence (TODO — not yet wired in)

The bind-mount in step 3 is **ephemeral**: it is cleared on every reboot. After
a reboot, SFTP stops working until the script is re-run.

Wiring the mount into the AD5X boot sequence (so it survives reboot) is tracked
as a separate follow-up. The staged binary at `/usr/data/ffui/libexec/sftp-server`
DOES persist (it's on the writable ext4 partition) — only the mount needs to be
re-applied at boot.

Until persistence is wired in, the practical workflow on AD5X is:

1. Provision once with the USB script (sets root password + stages sftp-server).
2. After every reboot, re-run the script from the USB to re-apply the bind-mount.
   (The password does not need re-setting; only the mount is re-applied.)

---

## Verifying a built binary by hand

```sh
# Must show "statically linked" and NO "interpreter" / shared lib:
file ad5x-series/sftp-server
readelf -l ad5x-series/sftp-server | grep -i interpreter   # should be empty
readelf -h ad5x-series/sftp-server | grep -E "nan2008|mips32r5"  # both present
```

A reference dump is committed at `ad5x-series/sftp-server.readelf.txt`.
