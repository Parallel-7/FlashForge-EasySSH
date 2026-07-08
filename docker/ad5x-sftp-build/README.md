# ad5x-sftp-build

Dockerized reproducible cross-build of the static OpenSSH `sftp-server` for the
FlashForge AD5X (Ingenic XBurst II, mipsel, mips32r5, nan2008, hard-float).

The resulting binary is committed at `../../ad5x-series/sftp-server` — you only
need this directory if you want to **rebuild** it (update OpenSSL/OpenSSH, change
the toolchain, port to another MIPS model, etc.).

## Files

| File             | Purpose                                                       |
| ---------------- | ------------------------------------------------------------ |
| `Dockerfile`     | Buildroot base image (Ubuntu + build deps).                  |
| `build.sh`       | The actual cross-build. Pinned defconfig + manual static re-link + verification gates. |
| `Config.in.mips` | Reference snapshot of Buildroot's MIPS kconfig (the source of the NaN2008 / soft-float constraints documented in `../../docs/REPRODUCING-THE-SFTP-BINARY.md`). Read-only reference; not consumed by the build. |

## Rebuild

From the **repo root** (`flashforge-easyssh/`):

```sh
docker build -t ad5x-sftp docker/ad5x-sftp-build

# Linux/macOS:
docker run --rm -v "$PWD/ad5x-series":/out ad5x-sftp

# Windows (Git Bash / MSYS):
MSYS_NO_PATHCONV=1 docker run --rm -v "$(pwd -W)/ad5x-series":/out ad5x-sftp
```

The container runs `build.sh`, which:

1. Clones Buildroot `2024.02.x` (cached in the image after first build).
2. Writes the pinned `ad5x_sftp_defconfig`.
3. Builds the shared+static glibc toolchain + OpenSSH.
4. Manually re-links `sftp-server` with `-static -no-pie`.
5. Hard-verifies the binary is static + nan2008 (aborts otherwise).
6. Drops the binary at `/out/sftp-server` (your mounted `ad5x-series/`).

A typical cold build is ~30–60 min (toolchain compile). Re-runs are faster
because the Buildroot checkout and `dl/` cache survive in the image.

## Notes

- **First-run image is large** (~8 GB) because it caches the full Buildroot
  toolchain. This is intentional — it makes subsequent rebuilds minutes, not
  hours.
- If the verification gates ever fail, do **not** ship the binary. Read
  `../../docs/REPRODUCING-THE-SFTP-BINARY.md` — almost always a stale
  `BR2_MIPS_SOFT_FLOAT=y` or a toolchain that silently dropped nan2008.
- The committed binary was built with Buildroot `2024.02.x`, glibc, OpenSSH from
  that branch. See `ad5x-series/sftp-server.readelf.txt` for the exact ABI dump.
