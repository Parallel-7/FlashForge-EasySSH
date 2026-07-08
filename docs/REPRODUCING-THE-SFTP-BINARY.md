# Reproducing the AD5X SFTP binary

> **Maintainer documentation.** You do **not** need any of this to use
> FlashForge EasySSH — the `sftp-server` binary is already included in
> `ad5x-series/`. This document exists so the build is fully reproducible and
> the committed binary is not a black box.

This explains **why** a custom `sftp-server` is needed for the FlashForge
Adventurer 5X (AD5X) and **how** the committed binary in
`ad5x-series/sftp-server` was produced. The build is reproducible via Docker
(see `docker/ad5x-sftp-build/`).

---

## TL;DR

```sh
docker build -t ad5x-sftp docker/ad5x-sftp-build
docker run --rm -v "$PWD/ad5x-series":/out ad5x-sftp
# -> ad5x-series/sftp-server  (static, nan2008, ~1.3 MB)
```

The build verifies itself and aborts if the binary is dynamic or non-nan2008.

---

## Why a custom sftp-server?

The AD5X ships **Dropbear** SSH on port 22. Dropbear does not include an SFTP
server — it expects to `exec` `/usr/libexec/sftp-server` (or
`/usr/lib/openssh/sftp-server`) on each SFTP request. FlashForge's firmware has
**no** `sftp-server` binary anywhere, so every SFTP client is rejected
immediately.

We cross-build OpenSSH's `sftp-server` as a standalone static binary and place
it where Dropbear looks.

---

## Target ABI

Read from `/usr/sbin/dropbear` on a live AD5X (`readelf -h -A`):

| Field        | Value                                      |
| ------------ | ------------------------------------------ |
| Machine      | MIPS, mipsel (little-endian)               |
| Class        | ELF32, O32 ABI                             |
| ISA          | mips32r5                                   |
| NaN encoding | **nan2008** (the kernel requires this)     |
| FP ABI       | Hard float, FP64 (`Tag_GNU_MIPS_ABI_FP=6`) |
| libc         | glibc 2.33                                 |
| Interpreter  | `/lib/ld-linux-mipsn8.so.1`                |

Two hard requirements:

- **NaN2008 is mandatory.** A legacy-NaN binary is rejected by the kernel with
  `ENOEXEC` (surfaces as `syntax error: (` in shell).
- **Static linking is mandatory.** The device's glibc is 2.33; Buildroot's is
  newer (2.38+). A dynamic binary would pull in `__isoc23_*` / `strlcpy` /
  `close_range` symbols the device libc cannot resolve.

---

## The Buildroot constraints

The defconfig in `build.sh` is the result of working through a chain of
Buildroot kconfig gotchas:

1. **NaN2008 is only selectable for `mips_32r5`.** The AD5X CPU is mips32r5, so
   `BR2_mips_32r5=y`.

2. **Soft-float hides NaN2008.** Buildroot defaults
   `BR2_MIPS_SOFT_FLOAT=y`, which silently drops the NaN2008 option and gives you
   legacy NaN with no warning. You must write `# BR2_MIPS_SOFT_FLOAT is not set`
   plus `BR2_MIPS_ENABLE_NAN_2008=y`.

3. **musl can't do nan2008 → glibc is required**
   (`BR2_TOOLCHAIN_BUILDROOT_GLIBC=y`).

4. **glibc forbids fully-static builds.** `BR2_STATIC_LIBS` depends on
   `!BR2_TOOLCHAIN_USES_GLIBC`, so glibc silently flips to shared libs + PIE,
   producing a dynamic binary no matter what you ask.

   **Workaround:** build the shared+static toolchain
   (`BR2_SHARED_STATIC_LIBS=y`) so the `.a` archives (libc.a, libcrypto.a, …)
   exist in the sysroot even though the default link is shared+PIE. Then, as a
   post-build step, manually re-link just `sftp-server` with `-static -no-pie`:

   ```sh
   make sftp-server LDFLAGS="-static -no-pie -L. -Lopenbsd-compat/"
   ```

   `LIBS` (`-lcrypto -lssl -lz -latomic …`) is preserved from `configure` and
   resolves to the `.a` archives, yielding a true static EXEC with no program
   interpreter.

`build.sh` runs **hard verification gates** after the re-link — it aborts if
`readelf -l` shows a program interpreter (still dynamic) or if `readelf -h`
lacks nan2008.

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

## Deployment on the device

`/usr/libexec` is **read-only squashfs** and already holds `bluetooth/` plus the
setuid `dbus-daemon-launch-helper`. We must not blind-bind over it or we'd hide
those (and break the printer). The safe sequence lives in
`deploy_ad5x_sftp()` in `flashforge_init.sh`:

1. **Stage** the binary on writable storage:
   `/usr/data/ffui/libexec/sftp-server` (`/usr/data` = ext4).
2. **Merge** the existing `/usr/libexec` contents into the staged dir so nothing
   is hidden (`cp -a` preserves the setuid bit).
3. **Bind-mount** the staged dir over `/usr/libexec`. Dropbear finds
   `sftp-server` on its next request — no restart needed.

---

## Persistence across reboots

The bind-mount is **ephemeral** (kernel mounts don't survive reboot). To make
SFTP persistent, `deploy_ad5x_sftp()` installs a boot hook:

- A **helper** at `/usr/data/ffui/sftp-bind-mount.sh` — idempotent: re-applies
  the merge + bind-mount if `/usr/libexec` isn't already a mountpoint. Keeps the
  logic on `/usr/data` so updates never re-touch the vendor script.
- A **one-line hook** spliced into `/usr/prog/app_startup.sh` right after the
  `/etc` overlay mount. It's marker-guarded (`FFUI-SFTP-BOOT-HOOK`) so
  re-running provisioning doesn't double-insert; the pristine vendor script is
  backed up once to `/usr/data/ffui/app_startup.sh.orig`.

**Why `app_startup.sh`?** The AD5X boot chain runs the `S??*` init scripts from
read-only squashfs *before* the `/etc` overlay is mounted, so scripts dropped in
the overlay-backed `init.d/` never execute. `/usr/prog/app_startup.sh` is the
orchestrator that runs last (S99) and is the only writable, reliably-invoked
boot hook. By the time it reaches the hook, both `/usr/prog` and `/usr/data` are
mounted and Dropbear is already running — and SFTP is per-request, so the mount
only needs to be up before a client connects.

The helper is also invoked once at provision time, so SFTP works on the current
boot too (no reboot required for first use).

### Firmware updates

A FlashForge firmware update **may** rewrite `/usr/prog` and overwrite the
patched `app_startup.sh` (dropping the marker). The staged binary on `/usr/data`
(a different partition) survives regardless. If SFTP stops working after a
firmware update, re-run the USB script to restore the one-line hook.

### Verifying persistence after a reboot

```sh
# /usr/libexec should be a mountpoint from /usr/data (mmcblk0p7), not squashfs:
grep ' /usr/libexec ' /proc/mounts

# The binary must be at Dropbear's hardcoded path:
ls -l /usr/libexec/sftp-server

# Vendor contents must survive the merge (setuid bit included):
ls -l /usr/libexec/dbus-daemon-launch-helper   # expect -rwsr-xr-x

# The hook marker must still be present:
grep -c FFUI-SFTP-BOOT-HOOK /usr/prog/app_startup.sh   # -> 1
```

This sequence was verified live on an AD5X: after a remote reboot the printer
returned in ~45s with the mount auto-re-applied and SFTP serving the full gcode
directory.

---

## Verifying a built binary by hand

```sh
# Must show "statically linked" and NO interpreter:
file ad5x-series/sftp-server
readelf -l ad5x-series/sftp-server | grep -i interpreter   # should be empty
readelf -h ad5x-series/sftp-server | grep -E "nan2008|mips32r5"  # both present
```

A reference dump is committed at `ad5x-series/sftp-server.readelf.txt`.
