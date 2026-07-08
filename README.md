# FlashForge EasySSH

Enable **root SSH and SFTP** on your FlashForge 3D printer in under a minute —
no disassembly, no serial cable, no firmware hacking. Just a USB stick and a
reboot.

Works on the **Adventurer 5M, 5M Pro, and 5X (AD5X)**.

---

## What it does

This is a small USB-based provisioning script. When your printer boots with the
USB inserted, it automatically:

- Turns on root SSH access.
- Sets up SFTP so you can drag-and-drop files to the printer.
- *(AD5X only)* installs a tiny boot hook so SFTP keeps working after reboots.

You don't type any commands on the printer — everything runs by itself.

---

## Supported printers

| Printer                | SSH  | SFTP | Folder to copy   |
| ---------------------- | :--: | :--: | ---------------- |
| Adventurer 5M / 5M Pro |  ✅  |  ✅  | `5m-series/`     |
| Adventurer 5X (AD5X)   |  ✅  |  ✅  | `ad5x-series/`   |

---

## What you'll need

- A **USB stick** (any size), formatted as **FAT32**.
- A computer to copy a couple of files onto it.
- Your printer's IP address — found in the printer's network / Wi-Fi settings.

---

## Step-by-step

**1. (Optional) Change the password.**
Open `flashforge_init.sh` in a text editor and edit the `ROOT_PASSWORD` line
near the top. The default is `flashforge`.

**2. Copy two things to the USB stick's root folder:**

- `flashforge_init.sh`
- **one** printer folder — the one that matches your printer:
  - `5m-series/` for the Adventurer 5M or 5M Pro, **or**
  - `ad5x-series/` for the Adventurer 5X

Your USB stick should look like this:

```
flashforge_init.sh
5m-series/        ← only the folder for YOUR printer
```
*(use `ad5x-series/` instead if you have an AD5X)*

**3. Flash the printer.**

1. Power the printer **off**.
2. Plug in the USB stick.
3. Power the printer **on**.
4. Wait about **30–60 seconds**. The printer plays a **beep or chime** when
   it's finished.

**4. Remove the USB and reboot the printer.** Done — SSH and SFTP are now
enabled.

---

## Connect to your printer

From a terminal on your computer:

```sh
ssh root@<your-printer-ip>
# password: flashforge  (or whatever you set in step 1)
```

For **SFTP** (file transfer), use any SFTP client — FileZilla, Cyberduck,
WinSCP, etc. — with the same address, username, and password.

---

## Where your print files live

Once connected over SFTP, here's where to drop files:

| Printer                | G-code / 3MF files | Thumbnails                              |
| ---------------------- | ------------------ | --------------------------------------- |
| Adventurer 5X          | `/usr/data/gcodes/` | `/usr/data/gcodes/thum/<name>.png`     |
| Adventurer 5M / 5M Pro | `/data/`           | `/data/uploadThumbnail/<name>.png`      |

---

## After a firmware update (AD5X)

FlashForge firmware updates **may** reset SFTP on the AD5X (SSH keeps working).
If that happens, just run the USB stick one more time — it restores SFTP in
seconds. Your print files and settings are not affected.

---

## Security

The default root password is `flashforge`. That's fine for a printer on your
home network, but **change it** (step 1 above) if your printer is on a shared or
untrusted network.

Keep in mind that enabling root access makes the printer more open than the
factory default. If you ever want to undo it, reflash the printer's firmware.

---

<details>
<summary>For maintainers / developers</summary>

If you want to understand how the AD5X `sftp-server` binary was built or rebuild
it yourself, see:

- [`docs/REPRODUCING-THE-SFTP-BINARY.md`](docs/REPRODUCING-THE-SFTP-BINARY.md) —
  the full build story (ABI, Buildroot constraints, the boot-hook design).
- [`docker/ad5x-sftp-build/`](docker/ad5x-sftp-build/) — a Dockerized,
  reproducible cross-build of the binary.

You do **not** need these to use the tool — the binary is already included.

</details>
