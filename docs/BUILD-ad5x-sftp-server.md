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

## Persistence (boot hook — survives reboot)

The bind-mount in step 3 is **ephemeral** by nature (kernel mounts do not survive
reboot). To make SFTP persistent, `deploy_ad5x_sftp()` also installs a boot hook
that re-applies the mount at every boot.

### Boot-chain analysis (why the hook lives where it does)

The AD5X boot order is: kernel `init=/linuxrc` → BusyBox `init` → `/etc/inittab`
→ `rcS` runs `/etc/init.d/S??*` in order — `S08mdev`, `S09mount_mmc_prog`
(mounts `/usr/prog` ↔ mmcblk0p6), `S21mount_mmc_ext4` (mounts `/usr/data` ↔
mmcblk0p7), `S30dbus`, `S40network`, `S50dropbear` (starts Dropbear), …, then
`S99factory_test_shell`, which calls **`/usr/prog/app_startup.sh`** — the real
orchestrator (USB update loop, the `/usr/prog/etc → /etc` overlay mount, then
`firmwareExe`).

Critical detail: the `/etc` overlay is mounted *inside* `app_startup.sh` (S99),
**after** `rcS` has already executed all the `S??*` scripts from the read-only
squashfs `/etc`. So:

- a script dropped in `/usr/prog/etc/init.d/` (the overlay-backed `init.d`) is a
  **dormant copy that never executes** at boot — not a usable hook;
- `/etc/inittab` is read-only squashfs (and the overlay copy is not re-read);
- `/etc/fstab` + `mount -a` run in `sysinit`, before `/usr/prog`/`/usr/data` are
  mounted;
- there is no `crond` / `rc.local` honored.

The **only** writable, boot-time hook is `/usr/prog/app_startup.sh` itself
(mmcblk0p6, ext4, writable). Dropbear's SFTP path is hardcoded
(`/usr/libexec/sftp-server`, confirmed via `strings` on v2019.78) with no runtime
override, so the bind-mount is unavoidable.

### What the deploy installs

1. **Helper** at `/usr/data/ffui/sftp-bind-mount.sh` — idempotent: if
   `/usr/libexec` is already a mountpoint it exits 0; otherwise it merges the
   existing `/usr/libexec/*` into the staged dir (preserving `bluetooth/` + the
   setuid `dbus-daemon-launch-helper`) and `mount --bind`s the staged dir over
   `/usr/libexec`. Keeping the logic in a separate file on `/usr/data` means
   logic updates never re-touch the vendor script.
2. **One-line boot hook** spliced into `/usr/prog/app_startup.sh` right after
   the `mount /usr/prog/etc /etc` line:
   ```sh
   # FFUI-SFTP-BOOT-HOOK - re-apply the SFTP bind-mount (staged sftp-server)
   [ -x /usr/data/ffui/sftp-bind-mount.sh ] && /usr/data/ffui/sftp-bind-mount.sh || true
   ```
   Marker-guarded (`FFUI-SFTP-BOOT-HOOK`) so re-running provisioning does not
   double-insert. The pristine vendor script is backed up once to
   `/usr/data/ffui/app_startup.sh.orig` for clean revert. The splice uses only
   `grep`/`head`/`tail`/`cut` (BusyBox) — no `sed -i` dependency.
3. The helper is also invoked once at provision time, so SFTP works on the
   current boot too (no reboot required for first use).

By the time `app_startup.sh` reaches the hook, `/usr/prog` and `/usr/data` are
both mounted, so the merge + bind-mount succeed. Dropbear is already running
(started at S50), but SFTP is per-request — the mount only needs to be up before
a client connects, which it is.

### Caveat: firmware updates

A FlashForge firmware update *may* rewrite `/usr/prog` and overwrite the patched
`app_startup.sh` (dropping the marker). The staged binary on `/usr/data`
(mmcblk0p7 — a different partition) survives regardless. If SFTP stops working
after a firmware update, re-running the USB script restores the one-line hook.

### Verifying it worked (post-reboot)

After rebooting the printer, confirm the boot hook re-applied the bind-mount:

```sh
# 1. /usr/libexec should be a mountpoint sourced from /usr/data (mmcblk0p7),
#    NOT the read-only squashfs:
grep ' /usr/libexec ' /proc/mounts
#   -> /dev/mmcblk0p7 /usr/libexec ext4 rw,sync,relatime 0 0

# 2. The sftp-server binary must be visible at Dropbear's hardcoded path:
ls -l /usr/libexec/sftp-server

# 3. The vendor contents must have survived the merge (setuid bit included):
ls /usr/libexec/bluetooth/
ls -l /usr/libexec/dbus-daemon-launch-helper   # expect -rwsr-xr-x (setuid)

# 4. The hook marker must still be present in app_startup.sh:
grep -c FFUI-SFTP-BOOT-HOOK /usr/prog/app_startup.sh   # -> 1
```

Then run a functional SFTP test (e.g. `sftp root@<printer-ip>`, then `ls /usr/data/gcodes/`)
— it should list the gcode directory. This sequence was verified live on an AD5X: after a
remote reboot the printer returned in ~45s with the mount auto-re-applied and SFTP serving
the full gcode directory.

---

## Verifying a built binary by hand

```sh
# Must show "statically linked" and NO "interpreter" / shared lib:
file ad5x-series/sftp-server
readelf -l ad5x-series/sftp-server | grep -i interpreter   # should be empty
readelf -h ad5x-series/sftp-server | grep -E "nan2008|mips32r5"  # both present
```

A reference dump is committed at `ad5x-series/sftp-server.readelf.txt`.
