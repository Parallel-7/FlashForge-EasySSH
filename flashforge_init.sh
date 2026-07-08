#!/bin/sh
#
# flashforge_init.sh - Universal root/SSH provisioning script for FlashForge
#                      Adventurer 5M, 5M Pro, and 5X (AD5X).
#
# WHAT THIS DOES
#   Sets a known root password so you can log in over SSH, and enables SFTP
#   (file management). Detects the printer platform at runtime and applies the
#   correct logic:
#
#     * Adventurer 5M / 5M Pro (ARM Cortex-A7, armv7l)
#         - No SSH daemon ships on these models. This branch is "bundle-aware":
#           it copies the SSH binaries, config, and the S50sshd init script from
#           the 5m-series/ folder shipped beside this script (the same layout the
#           community Adventurer5MPro bundle uses: bin/, files/, shadow, ...),
#           then writes the root password hash (MD5-crypt, $1$). OpenSSH's
#           internal-sftp subsystem is enabled in sshd_config, so SFTP works out
#           of the box once sshd starts.
#
#     * Adventurer 5X / AD5X (Ingenic X2600, MIPS32, mips)
#         - Dropbear SSH is pre-installed and already running on port 22. This
#           branch writes the root password hash (SHA-256-crypt, $5$) to the
#           persistent overlay (/usr/prog/etc/shadow), AND deploys a cross-built
#           static sftp-server (from ad5x-series/) so Dropbear's SFTP subsystem
#           works - Dropbear has no stock sftp-server. The binary is staged on
#           /usr/data (writable) and bind-mounted over /usr/libexec.
#
#   Creator 5 / Creator 5 Pro are intentionally OUT OF SCOPE (different method).
#
# HOW TO USE
#   1. Edit ROOT_PASSWORD below (defaults to "flashforge").
#   2. Copy to the root of a FAT32 USB drive:
#        - this file (flashforge_init.sh)
#        - exactly ONE printer folder beside it:
#            * 5m-series/   for Adventurer 5M / 5M Pro
#            * ad5x-series/ for Adventurer 5X
#      (Copy only the folder that matches your printer; the other is dead weight.)
#   3. Power off the printer, insert the USB drive, power on, wait ~30-60s.
#   4. Remove USB, reboot, then: ssh root@<printer-ip>
#
#   A log is written next to this script (flashforge_init.log) and to
#   /tmp/flashforge_init.log for post-mortem inspection.
#
# SFTP STATUS (persists across reboots on both printers)
#   - 5M / 5M Pro: internal-sftp works after first boot.
#   - AD5X: this script stages the sftp-server on /usr/data (persistent) AND
#     installs a boot hook into /usr/prog/app_startup.sh that re-applies the
#     /usr/libexec bind-mount at every boot. SFTP survives reboot. See
#     docs/REPRODUCING-THE-SFTP-BINARY.md ("Persistence").
#
# ============================================================================
#  CONFIG - edit these
# ============================================================================

# Root password to set. Change this to whatever you like; the hash is computed
# on the printer at boot, so no manual openssl/hashing commands are required.
ROOT_PASSWORD="flashforge"

# Salt used when hashing the password on-device. Any short alphanumeric string.
# (MD5-crypt uses at most the first 8 characters.)
PASSWORD_SALT="ffuiroot"

# Set to 1 to force a platform instead of auto-detecting: "5m" or "ad5x".
FORCE_PLATFORM=""

# ============================================================================
#  Internal constants - do not edit unless you know why
# ============================================================================

# The default password shipped with this script. If the printer has no on-device
# hashing tool AND ROOT_PASSWORD is still the default, we fall back to these
# pre-computed hashes so provisioning still works. If you change ROOT_PASSWORD
# these are ignored (the hash is generated live instead).
DEFAULT_PASSWORD="flashforge"
DEFAULT_MD5_HASH='$1$ffuiroot$F0vmGsLdfeRYEPeKa04ig/'
DEFAULT_SHA256_HASH='$5$ffuiroot$QrF01LuJtjASYBiu4/Zj9ynYhcdK6X0w4TCR5NYBh66'

# Resolve the script's own directory to an absolute path so resource lookups
# work regardless of the CWD the init system hands us.
WORK_DIR=$(cd "$(dirname "$0")" && pwd)
RES_5M="$WORK_DIR/5m-series"
RES_AD5X="$WORK_DIR/ad5x-series"
LOG_PRIMARY="$WORK_DIR/flashforge_init.log"
LOG_FALLBACK="/tmp/flashforge_init.log"

# ---------------------------------------------------------------------------
#  Logging
# ---------------------------------------------------------------------------

log() {
    _msg="[flashforge_init] $*"
    echo "$_msg"
    echo "$_msg" >> "$LOG_FALLBACK" 2>/dev/null
    echo "$_msg" >> "$LOG_PRIMARY" 2>/dev/null
}

fail() {
    log "ERROR: $*"
    log "Aborting."
    sync
    exit 1
}

# ---------------------------------------------------------------------------
#  Password hashing (tries several on-device tools, in order)
#
#  gen_hash <md5|sha256> <salt> <password>  ->  prints crypt hash, or nothing
# ---------------------------------------------------------------------------

gen_hash() {
    _algo="$1"; _salt="$2"; _pw="$3"
    case "$_algo" in
        md5)    _ossl=1; _bb=md5;    _pfx='$1$' ;;
        sha256) _ossl=5; _bb=sha256; _pfx='$5$' ;;
        *) return 1 ;;
    esac

    # Both platforms ship openssl at a non-PATH location; make it findable.
    # NOTE: this is openssl 1.0.2d, which predates `passwd -5`, so it can only
    # produce MD5 ($1$). SHA-256 ($5$, needed for the AD5X) comes from cryptpw
    # or python below (Klipper guarantees python is present on these printers).
    PATH="$PATH:/opt/openssl-1.0.2d/bin:/usr/prog/openssl-1.0.2d/bin"; export PATH

    # 1) openssl passwd -1 / -5
    if command -v openssl >/dev/null 2>&1; then
        _h=$(openssl passwd -$_ossl -salt "$_salt" "$_pw" 2>/dev/null)
        case "$_h" in "$_pfx"*) printf '%s' "$_h"; return 0 ;; esac
    fi

    # 2) busybox cryptpw (present on virtually all of these firmwares)
    if command -v cryptpw >/dev/null 2>&1; then
        _h=$(printf '%s' "$_pw" | cryptpw -m "$_bb" -S "$_salt" 2>/dev/null)
        case "$_h" in "$_pfx"*) printf '%s' "$_h"; return 0 ;; esac
        _h=$(printf '%s' "$_pw" | cryptpw -m "$_bb" 2>/dev/null)
        case "$_h" in "$_pfx"*) printf '%s' "$_h"; return 0 ;; esac
    fi

    # 3) mkpasswd
    if command -v mkpasswd >/dev/null 2>&1; then
        _h=$(mkpasswd -m "$_bb" "$_pw" "$_salt" 2>/dev/null)
        case "$_h" in "$_pfx"*) printf '%s' "$_h"; return 0 ;; esac
    fi

    # 4) python crypt module
    for _py in python3 python; do
        if command -v "$_py" >/dev/null 2>&1; then
            _h=$("$_py" -c 'import crypt,sys; print(crypt.crypt(sys.argv[1], sys.argv[2]+sys.argv[3]+"$"))' "$_pw" "$_pfx" "$_salt" 2>/dev/null)
            case "$_h" in "$_pfx"*) printf '%s' "$_h"; return 0 ;; esac
        fi
    done

    return 1
}

# resolve_hash <md5|sha256>  ->  prints a usable hash or fails hard
resolve_hash() {
    _algo="$1"
    _hash=$(gen_hash "$_algo" "$PASSWORD_SALT" "$ROOT_PASSWORD")
    if [ -n "$_hash" ]; then
        printf '%s' "$_hash"
        return 0
    fi

    # No on-device hashing tool worked. Fall back to a baked-in hash ONLY if the
    # password is unchanged from the shipped default.
    if [ "$ROOT_PASSWORD" = "$DEFAULT_PASSWORD" ]; then
        log "No on-device hashing tool found; using pre-computed default hash for '$_algo'."
        case "$_algo" in
            md5)    printf '%s' "$DEFAULT_MD5_HASH" ;;
            sha256) printf '%s' "$DEFAULT_SHA256_HASH" ;;
        esac
        return 0
    fi

    fail "Could not hash the custom password (no openssl/cryptpw/mkpasswd/python on device). Either revert ROOT_PASSWORD to '$DEFAULT_PASSWORD' or pre-compute the hash manually."
}

# ---------------------------------------------------------------------------
#  Shadow file editing
#
#  set_root_hash <shadow_file> <hash>
#    Rewrites (or creates) the root: line in the given shadow file.
# ---------------------------------------------------------------------------

set_root_hash() {
    _file="$1"; _hash="$2"
    _dir=$(dirname "$_file")

    [ -d "$_dir" ] || mkdir -p "$_dir" 2>/dev/null

    if [ -f "$_file" ]; then
        if awk -F: -v h="$_hash" '
                BEGIN { OFS=":" }
                $1 == "root" { $2 = h; seen = 1 }
                { print }
                END { if (!seen) print "root:" h ":0:0:99999:7:::" }
            ' "$_file" > "$_file.ffui.tmp" 2>/dev/null; then
            mv "$_file.ffui.tmp" "$_file" && chmod 600 "$_file" 2>/dev/null
            log "Updated root password hash in $_file"
            return 0
        fi
        rm -f "$_file.ffui.tmp" 2>/dev/null
        log "WARN: could not rewrite $_file (read-only?); skipping"
        return 1
    fi

    printf 'root:%s:0:0:99999:7:::\n' "$_hash" > "$_file" 2>/dev/null \
        && chmod 600 "$_file" 2>/dev/null \
        && { log "Created $_file with root password hash"; return 0; }

    log "WARN: could not create $_file; skipping"
    return 1
}

# show a splash image on the framebuffer if the bundle provides one
splash() {
    [ -f "$RES_5M/$1" ] && cat "$RES_5M/$1" > /dev/fb0 2>/dev/null
    return 0
}

# Synthesize a short 8-bit/8kHz mono square-wave WAV (~0.2s @ ~1kHz) with awk.
# Dependency-free (busybox awk), so it works on the AD5X where aplay is present.
gen_beep_wav() {
    _out="$1"
    awk 'BEGIN {
        sr = 8000; n = 1600;            # 0.2s of samples
        half = 4;                       # square-wave half-period (~1kHz)
        # --- RIFF/WAVE header (8-bit unsigned PCM, mono) ---
        printf "RIFF"; le(36 + n, 4); printf "WAVE";
        printf "fmt "; le(16, 4); le(1, 2); le(1, 2);
        le(sr, 4); le(sr, 4); le(1, 2); le(8, 2);
        printf "data"; le(n, 4);
        for (i = 0; i < n; i++) printf "%c", (int(i / half) % 2 ? 200 : 56);
    }
    function le(v, w,   j) { for (j = 0; j < w; j++) { printf "%c", v % 256; v = int(v / 256) } }
    ' > "$_out" 2>/dev/null
    [ -s "$_out" ]
}

# Best-effort audible "done" signal. Fully guarded: never fails provisioning.
beep() {
    # 1) 5M / 5M Pro: the OEM archive ships a `play` helper that fires the
    #    factory "update complete" chime via the MCU buzzer. Best signal there.
    if [ -x "$RES_5M/play" ]; then
        "$RES_5M/play" >/dev/null 2>&1 && { log "Played completion chime (bundled play)"; return 0; }
    fi

    # 2) A beep.wav dropped in 5m-series/, if the user supplies one.
    if [ -f "$RES_5M/beep.wav" ] && command -v aplay >/dev/null 2>&1; then
        aplay "$RES_5M/beep.wav" >/dev/null 2>&1 && { log "Played bundled beep.wav"; return 0; }
    fi

    # 3) AD5X (and anything with ALSA): synthesize a tone and play it. The
    #    icodec sound card module is loaded at boot before app_startup.sh runs.
    if command -v aplay >/dev/null 2>&1 && command -v awk >/dev/null 2>&1; then
        _wav=/tmp/ffui_beep.wav
        if gen_beep_wav "$_wav"; then
            if aplay "$_wav" >/dev/null 2>&1 || aplay -D default "$_wav" >/dev/null 2>&1; then
                log "Played synthesized completion beep (aplay)"
                rm -f "$_wav"; return 0
            fi
            rm -f "$_wav"
        fi
    fi

    # 4) Last resort: console bell (often silent on these, but harmless).
    printf '\a' > /dev/console 2>/dev/null
    log "No audio playback tool available; wrote console bell (may be inaudible)."
    return 0
}

# ---------------------------------------------------------------------------
#  Platform detection
# ---------------------------------------------------------------------------

detect_platform() {
    if [ -n "$FORCE_PLATFORM" ]; then
        echo "$FORCE_PLATFORM"
        return 0
    fi

    _arch=$(uname -m 2>/dev/null)
    case "$_arch" in
        armv7l|armv6l|armv7*|arm) echo "5m"; return 0 ;;
        mips*|mipsel*)            echo "ad5x"; return 0 ;;
    esac

    # Fall back to the firmware-supplied args: app_startup.sh runs the archive's
    # init script as `flashforge_init.sh <MODEL> <PIDcode>` (e.g. "AD5X 0026").
    case "$2" in
        0026)      echo "ad5x"; return 0 ;;
        0023|0024) echo "5m";   return 0 ;;
    esac
    case "$1" in
        AD5X|*5X*)              echo "ad5x"; return 0 ;;
        Adventurer5M*|*5M*|*5m*) echo "5m"; return 0 ;;
    esac

    echo "unknown"
}

# ---------------------------------------------------------------------------
#  AD5X: deploy the cross-built static sftp-server so Dropbear's SFTP subsystem
#  works, PERSISTENTLY across reboots.
#
#  Dropbear v2019.78 execs /usr/libexec/sftp-server per SFTP request, but the
#  AD5X has no stock sftp-server and /usr/libexec is read-only squashfs. We:
#    1. stage the binary on /usr/data (writable, persistent mmcblk0p7),
#    2. write an idempotent bind-mount helper at /usr/data/ffui/sftp-bind-mount.sh
#       (merges the existing /usr/libexec contents into the staged dir so the
#       bind-mount does not hide bluetooth/ or the setuid dbus helper, then
#       mount --bind, unless /usr/libexec is already a mountpoint),
#    3. install a one-line boot hook into /usr/prog/app_startup.sh (the writable
#       boot orchestrator, called from S99) that calls the helper right after
#       the /etc overlay mount - so the bind-mount is re-applied at every boot,
#    4. run the helper once now so SFTP also works on the current boot.
#
#  Boot-chain rationale: rcS runs the S??* init scripts from the read-only
#  squashfs /etc; the /usr/prog/etc -> /etc overlay is mounted only inside
#  app_startup.sh (S99), AFTER all init scripts have run, so a script dropped in
#  the overlay init.d would never execute. app_startup.sh is the only writable,
#  boot-time hook. The hook is marker-guarded (idempotent re-runs) and the
#  pristine vendor script is backed up to /usr/data/ffui/app_startup.sh.orig.
#  See docs/REPRODUCING-THE-SFTP-BINARY.md ("Persistence").
# ---------------------------------------------------------------------------
deploy_ad5x_sftp() {
    _src="$RES_AD5X/sftp-server"
    _data_dir="/usr/data/ffui"
    _stage_dir="$_data_dir/libexec"
    _helper="$_data_dir/sftp-bind-mount.sh"
    _startup="/usr/prog/app_startup.sh"
    _startup_bak="$_data_dir/app_startup.sh.orig"
    _marker="FFUI-SFTP-BOOT-HOOK"

    if [ ! -f "$_src" ]; then
        log "WARN: $_src not found; SFTP not deployed. Copy the ad5x-series/ folder next to this script."
        return 1
    fi
    if [ ! -d /usr/data ]; then
        log "WARN: /usr/data not mounted yet; SFTP not deployed this boot."
        return 1
    fi

    mkdir -p "$_stage_dir"

    # 1) Stage the binary on the persistent writable partition.
    cp "$_src" "$_stage_dir/sftp-server" 2>/dev/null
    chmod a+x "$_stage_dir/sftp-server" 2>/dev/null
    log "Staged sftp-server at $_stage_dir/sftp-server"

    # 2) Write the idempotent bind-mount helper (quoted heredoc -> literal body,
    #    no expansion). Silent at boot; merges /usr/libexec into the staged dir
    #    then bind-mounts, unless /usr/libexec is already a mountpoint.
    cat > "$_helper" <<'HELPER_EOF'
#!/bin/sh
# /usr/data/ffui/sftp-bind-mount.sh
# Idempotently bind-mount the staged sftp-server over /usr/libexec so Dropbear's
# SFTP subsystem works on the AD5X. Called at boot by /usr/prog/app_startup.sh
# (FFUI-SFTP-BOOT-HOOK) and once at provision time by flashforge_init.sh.
# Safe to re-run: exits 0 if /usr/libexec is already a mountpoint.
STAGE=/usr/data/ffui/libexec
TARGET=/usr/libexec

grep -q " $TARGET " /proc/mounts 2>/dev/null && exit 0
[ -x "$STAGE/sftp-server" ] || exit 0
[ -d "$TARGET" ] || exit 0

# Merge existing target contents (bluetooth/, setuid dbus helper) into the
# staged dir so the bind-mount preserves them. cp -a keeps the setuid bit.
cp -a "$TARGET/." "$STAGE"/ 2>/dev/null

mount --bind "$STAGE" "$TARGET" 2>/dev/null
exit 0
HELPER_EOF
    chmod a+x "$_helper" 2>/dev/null
    log "Wrote SFTP bind-mount helper at $_helper"

    # 3) Install the boot hook into /usr/prog/app_startup.sh (idempotent: skip
    #    if the marker is already present). Back up the pristine vendor script
    #    once so the change is reversible.
    if [ -f "$_startup" ] && ! grep -q "$_marker" "$_startup" 2>/dev/null; then
        [ -f "$_startup_bak" ] || cp -a "$_startup" "$_startup_bak" 2>/dev/null

        # Splice the hook in right after `mount /usr/prog/etc /etc` (the /etc
        # overlay mount) - at that point /usr/prog and /usr/data are both up.
        # head/tail/cut only (busybox); no GNU sed -i dependency.
        _ln=$(grep -n '^mount  */usr/prog/etc  */etc' "$_startup" 2>/dev/null | head -1 | cut -d: -f1)
        if [ -n "$_ln" ]; then
            {
                head -n "$_ln" "$_startup"
                echo ""
                echo "# $_marker - re-apply the SFTP bind-mount (staged sftp-server)"
                echo "# over /usr/libexec so Dropbear SFTP works. Helper lives on the"
                echo "# persistent /usr/data partition: /usr/data/ffui/sftp-bind-mount.sh"
                echo "[ -x /usr/data/ffui/sftp-bind-mount.sh ] && /usr/data/ffui/sftp-bind-mount.sh || true"
                tail -n +$((_ln + 1)) "$_startup"
            } > "$_startup.ffui.tmp" 2>/dev/null
            if [ -s "$_startup.ffui.tmp" ]; then
                chmod 755 "$_startup.ffui.tmp" 2>/dev/null
                mv "$_startup.ffui.tmp" "$_startup" 2>/dev/null \
                    && log "Installed boot hook into $_startup (after /etc overlay mount, line $_ln)" \
                    || log "WARN: could not move patched $_startup; SFTP will not persist across reboot"
            else
                rm -f "$_startup.ffui.tmp" 2>/dev/null
                log "WARN: splice of $_startup produced empty output; SFTP will not persist across reboot"
            fi
        else
            log "WARN: could not locate 'mount /usr/prog/etc /etc' in $_startup (firmware changed?); SFTP will not persist across reboot"
        fi
    elif grep -q "$_marker" "$_startup" 2>/dev/null; then
        log "Boot hook already present in $_startup (skipping patch)"
    else
        log "WARN: $_startup not found; SFTP will not persist across reboot"
    fi

    # 4) Apply the bind-mount NOW so SFTP works on this boot too (no reboot
    #    required for first use). The helper is a no-op if already mounted.
    "$_helper" 2>/dev/null && log "SFTP bind-mount active (/usr/libexec -> $_stage_dir)"

    return 0
}

# ===========================================================================
#  Platform branches
# ===========================================================================

provision_ad5x() {
    log "Platform: AD5X (Ingenic X2600 / MIPS). Dropbear SSH is pre-installed."

    _hash=$(resolve_hash sha256) || exit 1

    # Persistent overlay: /usr/prog/etc is bind-mounted over /etc on later boots.
    # This script runs BEFORE that bind-mount (app_startup.sh does the mount
    # afterwards), so the overlay copy is the one that survives reboots.
    if [ -d /usr/prog ]; then
        # First-boot correctness: app_startup.sh only seeds the overlay with
        # `cp -rf /etc /usr/prog/` when /usr/prog/etc does NOT exist. If we were
        # to create just /usr/prog/etc/shadow, that guard would skip and leave an
        # incomplete overlay (missing every other /etc file). So if the overlay
        # isn't seeded yet, seed it fully from /etc first, exactly as app_startup
        # would, then edit shadow.
        if [ ! -d /usr/prog/etc ]; then
            log "Overlay /usr/prog/etc not seeded yet; seeding from /etc first"
            cp -rf /etc /usr/prog/ 2>/dev/null
            sync
        fi
        set_root_hash /usr/prog/etc/shadow "$_hash"
    else
        log "WARN: /usr/prog not present; overlay shadow not written"
    fi

    # Also try the live /etc/shadow so SSH can accept the new password before a
    # reboot. This may be read-only (squashfs) pre-bind-mount; failure is fine.
    set_root_hash /etc/shadow "$_hash"

    # Deploy the SFTP subsystem (static sftp-server + bind-mount). Best-effort:
    # failure here does NOT abort password provisioning.
    deploy_ad5x_sftp

    sync
    log "AD5X provisioning complete. Reboot, then: ssh root@<printer-ip>"
    log "  (SFTP is persistent - the boot hook in app_startup.sh re-applies the bind-mount"
    log "   at every reboot. See docs/REPRODUCING-THE-SFTP-BINARY.md.)"
}

provision_5m() {
    log "Platform: Adventurer 5M / 5M Pro (ARM). SSH daemon is supplied by the bundle."
    splash start.img

    # These models have no SSH daemon of their own. The binaries and init script
    # must be present in the 5m-series/ folder beside this script. Copy the
    # bundle first so any bundled hashing tools land in PATH before we hash.
    if [ -d "$RES_5M/bin" ]; then
        cp -R "$RES_5M/bin/"* /bin/ 2>/dev/null && log "Copied bundle binaries into /bin"
        # FAT32 USB drives don't carry the executable bit, so restore +x on every
        # binary we just installed (sshd, ssh-keygen, scp, ...).
        for _b in "$RES_5M/bin/"*; do
            [ -e "$_b" ] && chmod a+x "/bin/$(basename "$_b")" 2>/dev/null
        done
    else
        log "WARN: no 5m-series/bin found - SSH daemon binaries are NOT being installed."
        log "      A password will still be set, but SSH may not come up on the 5M/5M Pro."
    fi

    _hash=$(resolve_hash md5) || exit 1

    # Start from the bundled shadow (preserves other accounts / formatting) then
    # force the root line to our chosen password so ROOT_PASSWORD is authoritative.
    if [ -f "$RES_5M/shadow" ]; then
        cp "$RES_5M/shadow" /etc/shadow 2>/dev/null && log "Installed bundled /etc/shadow"
    fi
    set_root_hash /etc/shadow "$_hash"

    # Copy the remaining bundle files if present (all guarded).
    [ -f "$RES_5M/inittab" ] && cp "$RES_5M/inittab" /etc/inittab 2>/dev/null && log "Installed /etc/inittab"

    mkdir -p /etc/ssh
    [ -f "$RES_5M/files/sshd_config" ] && cp "$RES_5M/files/sshd_config" /etc/ssh/sshd_config 2>/dev/null && log "Installed sshd_config"
    [ -f "$RES_5M/files/etc_group" ]   && cp "$RES_5M/files/etc_group"   /etc/group 2>/dev/null && log "Installed /etc/group"
    [ -f "$RES_5M/files/etc_passwd" ]  && cp "$RES_5M/files/etc_passwd"  /etc/passwd 2>/dev/null && log "Installed /etc/passwd"

    if [ -f "$RES_5M/files/S50sshd" ]; then
        cp "$RES_5M/files/S50sshd" /etc/init.d/ 2>/dev/null
        chmod a+x /etc/init.d/S50sshd 2>/dev/null
        log "Enabled SSH init script (S50sshd)"
    fi

    # sshd refuses to start if /var/empty has bad perms; reset it like the reference.
    rm -rf /var/empty 2>/dev/null
    mkdir -p /var/empty 2>/dev/null

    sync
    splash end.img
    log "5M/5M Pro provisioning complete. Reboot, then: ssh root@<printer-ip>"
}

# ===========================================================================
#  Main
# ===========================================================================

: > "$LOG_FALLBACK" 2>/dev/null
: > "$LOG_PRIMARY" 2>/dev/null

log "=== flashforge_init.sh starting ==="
log "date=$(date 2>/dev/null) arch=$(uname -m 2>/dev/null) args='$*'"
log "work_dir=$WORK_DIR"

PLATFORM=$(detect_platform "$1" "$2")
log "Detected platform: $PLATFORM"

case "$PLATFORM" in
    ad5x) provision_ad5x ;;
    5m)   provision_5m ;;
    *)    fail "Unsupported/unknown platform (arch=$(uname -m 2>/dev/null), args='$*'). Set FORCE_PLATFORM to '5m' or 'ad5x' and retry." ;;
esac

# Audible "work is done" cue (best-effort; never fatal).
beep

log "=== flashforge_init.sh done ==="
exit 0
