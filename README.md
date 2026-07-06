# flashforge-easyssh

One-shot USB provisioning that enables **root SSH + SFTP** on FlashForge
 Adventurer 5M / 5M Pro / 5X (AD5X) printers. No disassembly, no serial cable,
 no firmware patch — just a FAT32 USB stick and a reboot.

> **Status:** local dev repo (no remote yet). SFTP persists across reboots on
> both printers (AD5X uses a boot hook in `app_startup.sh`). See
> [SFTP status](#sftp-status) below.

---

## Supported printers

| Printer                | SSH daemon     | SFTP subsystem                          | Folder          |
| ---------------------- | -------------- | --------------------------------------- | --------------- |
| Adventurer 5M / 5M Pro | OpenSSH (bundled in `5m-series/`) | `internal-sftp` (works after 1st boot) | `5m-series/`    |
| Adventurer 5X (AD5X)   | Dropbear (pre-installed)         | cross-built static `sftp-server`       | `ad5x-series/`  |

Creator 5 / Creator 5 Pro are **out of scope** (different method).

---

## Quick start

1. **(Optional)** Edit `ROOT_PASSWORD` at the top of `flashforge_init.sh`.
   The default is `flashforge`.

2. Copy to the **root of a FAT32 USB drive**:
   - `flashforge_init.sh`
   - **exactly one** printer folder, matching your printer:
     - `5m-series/` for Adventurer 5M / 5M Pro, **or**
     - `ad5x-series/` for Adventurer 5X

   The USB root should look like:
   ```
   /flashforge_init.sh
   /5m-series/        ← only the folder for YOUR printer
   ```
   (or `ad5x-series/` instead of `5m-series/`).

3. Power off the printer, insert the USB, power on, wait ~30–60s. An audible
   chime/beep signals completion (5M plays the factory chime; AD5X synthesizes
   a short tone).

4. Remove the USB, reboot the printer, then:
   ```sh
   ssh root@<printer-ip>      # password: flashforge (or whatever you set)
   ```

A log is written next to the script (`flashforge_init.log`) and to
`/tmp/flashforge_init.log` on the printer.

---

## SFTP status

SSH works on both printers after first boot. SFTP:

- **5M / 5M Pro:** works immediately after first boot (`Subsystem sftp internal-sftp`).
- **AD5X:** works after first boot and **persists across reboots** — the script
  stages the sftp-server on `/usr/data` and installs a boot hook into
  `/usr/prog/app_startup.sh` that re-applies the `/usr/libexec` bind-mount at
  every boot. (If a FlashForge firmware update rewrites `/usr/prog`, re-run the
  USB script to restore the one-line hook.) Verified live on an AD5X — after a
  reboot the hook re-applied the bind-mount automatically and SFTP served files
  immediately; see
  [BUILD-ad5x-sftp-server.md → Verifying it worked](docs/BUILD-ad5x-sftp-server.md#verifying-it-worked-post-reboot)
  for the post-reboot checks.

File locations for SFTP clients:

| Printer | Gcode / 3MF files        | Thumbnails                          |
| ------- | ------------------------ | ----------------------------------- |
| AD5X    | `/usr/data/gcodes/`      | `/usr/data/gcodes/thum/<name>.png`  |
| 5M/Pro  | `/data/` (flat)          | `/data/uploadThumbnail/<name>.png`  |

---

## Repo layout

```
flashforge-easyssh/
├── README.md                       (this file)
├── flashforge_init.sh              universal provisioning script (auto-detects platform)
├── 5m-series/                      Adventurer 5M / 5M Pro resources
│   ├── bin/                        sshd, ssh-keygen, scp
│   ├── files/                      sshd_config, S50sshd, etc_group, etc_passwd
│   ├── shadow                      base /etc/shadow (root line rewritten on-device)
│   └── play                        OEM "update complete" chime helper
├── ad5x-series/                    Adventurer 5X resources
│   ├── sftp-server                 cross-built static nan2008 binary (~1.3 MB)
│   └── sftp-server.readelf.txt     reference ABI dump
├── docker/ad5x-sftp-build/         reproducible build of the AD5X sftp-server
│   ├── Dockerfile
│   ├── build.sh
│   ├── Config.in.mips              (reference; not consumed by the build)
│   └── README.md
└── docs/
    └── BUILD-ad5x-sftp-server.md   full ABI / NaN2008 / static-link story
```

---

## Security note

The default root password is **`flashforge`** and the on-device salt is
`ffuiroot`. This is fine for a home/LAN printer but **change `ROOT_PASSWORD`**
before deploying if the printer is exposed to anything less trusted than your
own network. The hash is generated on the printer at boot (openssl/cryptpw/
python), so no manual hashing is required.

Enabling root SSH obviously expands the printer's attack surface. If you did not
intend to leave it on, reflash the firmware or remove the staged files after
you're done.

---

## Rebuilding the AD5X `sftp-server`

You do **not** need to do this to use the script — the binary is committed in
`ad5x-series/`. To rebuild (e.g. to update OpenSSH), see
[`docker/ad5x-sftp-build/README.md`](docker/ad5x-sftp-build/README.md) and the
full ABI/build story in
[`docs/BUILD-ad5x-sftp-server.md`](docs/BUILD-ad5x-sftp-server.md).
