#!/usr/bin/env bash
# =============================================================================
# 01-mint-install.sh
# Linux Mint 27 "Adrien" (Ubuntu 26.04 LTS base) on one NVMe, installed
# through Mint's live-installer in EXPERT MODE (the same installer as LMDE):
#   * LUKS2 (argon2id) root -> btrfs with Snapper-ready subvolumes
#   * unencrypted ext4 /boot, so the disk can be unlocked by the TPM in the
#     initramfs (GRUB never has to unlock anything)
#   * shim + GRUB (Secure Boot, Microsoft keys), Ubuntu's signed kernels
#   * Ubuntu HWE kernel metapackage (follows newer kernels), nouveau only
#   * zram swap, no hibernation
#
# Ubuntu 26.04 builds the initramfs with DRACUT; LMDE uses initramfs-tools.
# 'finish' detects which one the installed system uses and configures it,
# then records it in /etc/linuxmintinstall.conf for 02-mint-postinstall.sh
# (TPM unlock: systemd-cryptenroll on dracut, Clevis on initramfs-tools).
# Force one with:  INITRD_GEN=dracut|initramfs-tools ./01-mint-install.sh finish
#
# Run from the Mint 27 LIVE session, as root, in three phases:
#   sudo ./01-mint-install.sh prep     # 1. wipe, partition, encrypt, btrfs, mount /target
#   sudo live-installer-expert-mode    # 2. GUI installer (see README)
#   sudo ./01-mint-install.sh pause    # 3. at "Installation paused": write fstab + crypttab
#                                      #    ...click Next in the installer, say NO to restart
#   sudo ./01-mint-install.sh finish   # 4. HWE kernel, initramfs, GRUB, checks
#
# Rescue / verify later (from the live USB):
#   sudo ./01-mint-install.sh check    # unlock + mount, run the checks
#   sudo ./01-mint-install.sh mount    # unlock + mount at /target for a chroot
#
# Layout:
#   p1  1 GiB  FAT32 ESP              -> /boot/efi   (shim + GRUB)
#   p2  2 GiB  ext4 (unencrypted)     -> /boot       (kernels + initramfs)
#   p3  rest   LUKS2 -> cryptroot     -> btrfs
#        @                -> /                     (snapshotted)
#        @home            -> /home
#        @snapshots       -> /.snapshots
#        @var_log         -> /var/log
#        @var_cache       -> /var/cache
#        @var_tmp         -> /var/tmp
#        @libvirt_images  -> /var/lib/libvirt/images  (chattr +C, no CoW)
# =============================================================================
set -euo pipefail

# -----------------------------------------------------------------------------
# Settings
# -----------------------------------------------------------------------------
TARGET=/target                 # expert mode installs into whatever is mounted here
MAPPER=cryptroot
ESP_SIZE=1G
BOOT_SIZE=2G                   # room for 3-4 kernels + initramfs images
BTRFS_LABEL=mint
BTRFS_OPTS=noatime,compress=zstd:1,space_cache=v2
STATE=/run/mint-install.env    # remembers the disk between phases (RAM, live session only)
CONF=/etc/linuxmintinstall.conf   # inside the installed system
LOG=/root/01-mint-install.log
INITRD_GEN=${INITRD_GEN:-}     # empty = detect

# Subvolume -> mountpoint (order matters: @ first)
SUBVOLS=(@ @home @snapshots @var_log @var_cache @var_tmp @libvirt_images)
declare -A SUBVOL_MNT=(
  [@]=/
  [@home]=/home
  [@snapshots]=/.snapshots
  [@var_log]=/var/log
  [@var_cache]=/var/cache
  [@var_tmp]=/var/tmp
  [@libvirt_images]=/var/lib/libvirt/images
)

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
info() { printf '\n\033[1;34m==>\033[0m \033[1m%s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  ->\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m  ✗ %s\033[0m\n' "$*" >&2; exit 1; }

yesno() {
  local prompt=$1 default=${2:-n} reply hint
  [[ $default == y ]] && hint="[Y/n]" || hint="[y/N]"
  read -r -p "$prompt $hint " reply || true
  reply=${reply:-$default}
  [[ ${reply,,} == y* ]]
}

ask() {   # ask VAR "Prompt" "default"
  local __var=$1 prompt=$2 default=${3:-} reply
  read -r -p "$prompt${default:+ [$default]}: " reply || true
  printf -v "$__var" '%s' "${reply:-$default}"
}

# Partition device name: nvme0n1 -> nvme0n1p1, sda -> sda1
part() { [[ $1 =~ [0-9]$ ]] && echo "${1}p$2" || echo "${1}$2"; }

FAILS=0
check() {  # check "description" command...
  local desc=$1; shift
  if "$@" &>/dev/null; then ok "$desc"; else warn "FAIL: $desc"; FAILS=$((FAILS+1)); fi
}

need_root() { [[ $EUID -eq 0 ]] || die "Run as root: sudo $0 ${1:-}"; }

pick_disk() {
  if [[ -f $STATE ]]; then
    # shellcheck source=/dev/null
    . "$STATE"
    [[ -n ${DISK:-} && -b $DISK ]] && { ok "Using disk from the prep phase: $DISK"; return 0; }
  fi
  echo
  lsblk -d -e 7,11 -o NAME,SIZE,MODEL,TRAN
  echo
  local default
  default=$(lsblk -dn -e 7,11 -o NAME,TYPE | awk '$2=="disk" && $1 ~ /^nvme/ {print "/dev/"$1; exit}')
  ask DISK "Target disk" "${default:-/dev/nvme0n1}"
  [[ -b $DISK ]] || die "$DISK is not a block device."
}

find_disk_parts() {
  ESP=$(part "$DISK" 1)
  BOOTPART=$(part "$DISK" 2)
  LUKSPART=$(part "$DISK" 3)
  [[ -b $ESP && -b $BOOTPART && -b $LUKSPART ]] \
    || die "Expected $ESP, $BOOTPART and $LUKSPART to exist. Did 'prep' run on this disk?"
}

open_luks() {
  [[ -e /dev/mapper/$MAPPER ]] && return 0
  info "Unlocking $LUKSPART"
  cryptsetup open --allow-discards "$LUKSPART" "$MAPPER"
}

# Mount everything under $TARGET. Safe to run again: it only mounts what's
# missing (the installer unmounts /boot when it finishes).
mount_target() {
  local dev=/dev/mapper/$MAPPER sv mp opts
  for sv in "${SUBVOLS[@]}"; do
    if [[ $sv == @ ]]; then mp=$TARGET; else mp=$TARGET${SUBVOL_MNT[$sv]}; fi
    mkdir -p "$mp"
    mountpoint -q "$mp" && continue
    opts="$BTRFS_OPTS,subvol=/$sv"
    [[ $sv == @libvirt_images ]] && opts="noatime,subvol=/$sv"   # no compression on VM images
    mount -o "$opts" "$dev" "$mp"
  done
  mkdir -p "$TARGET/boot"
  mountpoint -q "$TARGET/boot" || mount "$BOOTPART" "$TARGET/boot"
  mkdir -p "$TARGET/boot/efi"
  mountpoint -q "$TARGET/boot/efi" || mount "$ESP" "$TARGET/boot/efi"
}

umount_target() {
  sync
  umount -R "$TARGET" 2>/dev/null || umount -l -R "$TARGET" 2>/dev/null || true
  cryptsetup close "$MAPPER" 2>/dev/null || true
}

save_state() { printf 'DISK=%q\n' "$DISK" > "$STATE"; }

# Which initramfs generator does the installed system use?
detect_initrd_gen() {   # detect_initrd_gen ROOT
  local r=$1
  if [[ -n $INITRD_GEN ]]; then echo "$INITRD_GEN"; return; fi
  if [[ -f $r$CONF ]] && grep -q '^INITRD_GEN=' "$r$CONF"; then
    sed -n 's/^INITRD_GEN=//p' "$r$CONF"; return
  fi
  if [[ -e $r/etc/kernel/postinst.d/dracut || -e $r/usr/lib/kernel/install.d/50-dracut.install ]] \
     && [[ ! -e $r/etc/kernel/postinst.d/initramfs-tools ]]; then
    echo dracut
  elif chroot "$r" dpkg-query -W -f='${Status}' dracut 2>/dev/null | grep -q 'ok installed' \
       && ! chroot "$r" dpkg-query -W -f='${Status}' initramfs-tools 2>/dev/null | grep -q 'ok installed'; then
    echo dracut
  else
    echo initramfs-tools
  fi
}

# Does an initramfs image (path inside the target) contain PATTERN?
# (grep without -q so the lister isn't killed by SIGPIPE under pipefail)
initrd_has() {   # initrd_has GEN IMAGE PATTERN
  local lister=lsinitramfs
  [[ $1 == dracut ]] && lister=lsinitrd
  chroot "$TARGET" "$lister" "$2" 2>/dev/null | grep -- "$3" >/dev/null
}

# -----------------------------------------------------------------------------
# Checks (end of 'finish', and the 'check' subcommand)
# -----------------------------------------------------------------------------
run_checks() {
  FAILS=0
  local img gen base
  gen=$(detect_initrd_gen "$TARGET")
  info "Checking the installed system (initramfs: $gen)"
  check "ESP has shim (Secure Boot loader)"       bash -c "compgen -G '$TARGET/boot/efi/EFI/*/shimx64.efi'"
  check "ESP has GRUB"                            bash -c "compgen -G '$TARGET/boot/efi/EFI/*/grubx64.efi'"
  check "UEFI boot entry points at shim"          bash -c "efibootmgr -v | grep -qi shimx64"
  check "GRUB root is the @ subvolume"            grep -q 'rootflags=subvol=@' "$TARGET/boot/grub/grub.cfg"
  check "fstab: / is subvol=/@"                   grep -qE 'subvol=/@([[:space:],]|$)' "$TARGET/etc/fstab"
  check "fstab: no subvolid= (rollback-safe)"     bash -c "! grep -v '^[[:space:]]*#' '$TARGET/etc/fstab' | grep -q subvolid="
  check "fstab: /boot is the ext4 partition"      grep -qE '[[:space:]]/boot[[:space:]]+ext4' "$TARGET/etc/fstab"
  check "crypttab: $MAPPER by LUKS UUID"          grep -qE "^${MAPPER}[[:space:]]+UUID=" "$TARGET/etc/crypttab"
  check "Generator recorded in $CONF"             grep -q "^INITRD_GEN=$gen" "$TARGET$CONF"
  if [[ $gen == dracut ]]; then
    check "dracut config adds crypt + btrfs"      grep -q 'crypt' "$TARGET/etc/dracut.conf.d/90-linuxmintinstall.conf"
    check "Kernel cmdline has rd.luks.uuid"       grep -q 'rd.luks.uuid=' "$TARGET/boot/grub/grub.cfg"
  else
    check "cryptsetup-initramfs installed"        chroot "$TARGET" dpkg -s cryptsetup-initramfs
  fi
  for img in "$TARGET"/boot/initrd.img-*; do
    [[ -e $img ]] || continue
    base=/boot/$(basename "$img")
    check "$(basename "$img") has crypttab"       initrd_has "$gen" "$base" crypttab
    check "$(basename "$img") has btrfs"          initrd_has "$gen" "$base" btrfs
  done
  check "HWE kernel metapackage installed"        bash -c "chroot '$TARGET' dpkg -l 'linux-generic-hwe-*' 2>/dev/null | grep -q '^ii'"
  check "No proprietary NVIDIA driver"            bash -c "! chroot '$TARGET' dpkg -l 'nvidia-driver-*' 2>/dev/null | grep -q '^ii'"
  check "zram swap configured"                    grep -q '^ALGO=zstd' "$TARGET/etc/default/zramswap"
  check "No disk swap in fstab"                   bash -c "! grep -v '^[[:space:]]*#' '$TARGET/etc/fstab' | grep -qE '[[:space:]]swap[[:space:]]'"
  check "VM image dir is No_COW (+C)"             bash -c "lsattr -d '$TARGET/var/lib/libvirt/images' | awk '{print \$1}' | grep -q C"
  check "Persistent journal dir exists"           test -d "$TARGET/var/log/journal"
  echo
  if ((FAILS)); then
    warn "$FAILS check(s) failed. Fix them (or paste this output) before rebooting."
  else
    ok "All checks passed"
  fi
  return 0
}

# =============================================================================
# Phase 1: prep (wipe, partition, encrypt, btrfs, mount /target)
# =============================================================================
cmd_prep() {
  need_root prep
  exec > >(tee -a "$LOG") 2>&1
  info "Linux Mint 27 encrypted btrfs: disk prep (log: $LOG)"

  [[ -d /sys/firmware/efi ]] || die "Not booted in UEFI mode. Turn off Legacy/CSM boot in firmware."
  getent hosts archive.ubuntu.com >/dev/null || die "No network/DNS. Connect with the network applet first."

  if command -v mokutil &>/dev/null && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    ok "Secure Boot is enabled"
  else
    warn "Secure Boot looks OFF. TPM unlock (PCR 7) needs it ON after install. You can continue."
  fi
  if [[ -e /dev/tpmrm0 ]]; then
    ok "TPM 2.0 found"
  else
    warn "No TPM 2.0 device (/dev/tpmrm0). Turn on 'Intel PTT / TPM 2.0' in firmware for auto-unlock."
  fi

  # ---------------------------------------------------------------------------
  # 0. Questions up front
  # ---------------------------------------------------------------------------
  rm -f "$STATE"
  pick_disk
  local HEADER_DIR PASS PASS2 confirm
  ask HEADER_DIR "Folder to save the LUKS header backup (ideally a 2nd USB stick)" "/root"
  mkdir -p "$HEADER_DIR"

  while true; do
    read -r -s -p "LUKS passphrase (fallback if the TPM won't unlock): " PASS; echo
    read -r -s -p "Repeat passphrase: " PASS2; echo
    [[ -n $PASS && $PASS == "$PASS2" ]] && break
    warn "Empty or not matching. Try again."
  done
  unset PASS2

  echo
  warn "This ERASES EVERYTHING on $DISK:"
  lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS "$DISK"
  read -r -p "Type the disk name ($DISK) to confirm: " confirm
  [[ $confirm == "$DISK" ]] || die "Not confirmed. Nothing was changed."

  # ---------------------------------------------------------------------------
  # 1. Live-session tools
  # ---------------------------------------------------------------------------
  info "Step 1: Installing tools in the live session"
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    gdisk btrfs-progs cryptsetup dosfstools e2fsprogs arch-install-scripts efibootmgr
  ok "Live tools ready"

  # ---------------------------------------------------------------------------
  # 2. Partition
  # ---------------------------------------------------------------------------
  info "Step 2: Partitioning $DISK"
  umount -R "$TARGET" 2>/dev/null || true
  cryptsetup close "$MAPPER" 2>/dev/null || true
  swapoff -a || true
  wipefs -af "$DISK"
  sgdisk --zap-all "$DISK"
  sgdisk -n1:0:+"$ESP_SIZE"  -t1:ef00 -c1:EFI \
         -n2:0:+"$BOOT_SIZE" -t2:8300 -c2:boot \
         -n3:0:0             -t3:8309 -c3:cryptroot "$DISK"
  partprobe "$DISK" || true
  udevadm settle
  find_disk_parts
  mkfs.fat -F32 -n EFI "$ESP"
  mkfs.ext4 -F -q -L boot "$BOOTPART"
  ok "ESP ($ESP), /boot ($BOOTPART) and LUKS partition ($LUKSPART) created"

  # ---------------------------------------------------------------------------
  # 3. Encrypt. LUKS2 + argon2id defaults are fine: GRUB never opens this
  #    container, the initramfs does (passphrase now, TPM after step 02).
  # ---------------------------------------------------------------------------
  info "Step 3: Encrypting $LUKSPART (LUKS2, argon2id)"
  printf '%s' "$PASS" | cryptsetup luksFormat --batch-mode --type luks2 \
    --label cryptroot --key-file=- "$LUKSPART"
  printf '%s' "$PASS" | cryptsetup open --allow-discards --key-file=- "$LUKSPART" "$MAPPER"
  unset PASS
  ok "LUKS container open as /dev/mapper/$MAPPER"

  local HDR
  HDR="$HEADER_DIR/luks-header-mint-$(date +%Y%m%d).img"
  rm -f "$HDR"
  cryptsetup luksHeaderBackup "$LUKSPART" --header-backup-file "$HDR"
  ok "LUKS header backed up to $HDR"

  # ---------------------------------------------------------------------------
  # 4. btrfs + subvolumes, mounted where the installer expects them
  # ---------------------------------------------------------------------------
  info "Step 4: Creating btrfs and subvolumes"
  mkfs.btrfs -f -L "$BTRFS_LABEL" "/dev/mapper/$MAPPER"
  mkdir -p "$TARGET"
  mount "/dev/mapper/$MAPPER" "$TARGET"
  local sv
  for sv in "${SUBVOLS[@]}"; do btrfs subvolume create "$TARGET/$sv"; done
  umount "$TARGET"
  mount_target
  chattr +C "$TARGET/var/lib/libvirt/images"     # must be set while the dir is empty
  ok "Subvolumes mounted under $TARGET; VM image dir set to No_COW"
  findmnt -R "$TARGET" -o TARGET,SOURCE,FSTYPE

  save_state

  echo
  warn "LUKS header backup: $HDR"
  [[ $HEADER_DIR == /root* ]] && warn "/root in a live session is RAM: copy it off before you reboot."
  cat <<EOF

Next (README step 4). These are steps to follow, not a menu:
  1. In a NEW terminal tab:   sudo live-installer-expert-mode
  2. Language, time zone, keyboard, user/hostname as usual.
  3. Installation type: "Manual Partitioning" -> Partitioning window: "Expert mode".
  4. GRUB page: leave "Install the GRUB boot menu on /dev/nvme0n1" checked.
     Summary should say "Use already mounted /target". Click Install.
  5. When it says "Installation paused", come back to THIS tab and run:
         $0 pause
EOF
}

# =============================================================================
# Phase 2: pause (installer is waiting: write fstab + crypttab)
# =============================================================================
cmd_pause() {
  need_root pause
  exec > >(tee -a "$LOG") 2>&1
  info "Installer paused: writing /etc/fstab and /etc/crypttab"
  pick_disk
  find_disk_parts
  open_luks
  mount_target
  [[ -d $TARGET/etc && -x $TARGET/usr/bin/apt-get ]] \
    || die "$TARGET/etc isn't there yet. Run this only when the installer says 'Installation paused'."

  local ROOT_UUID BOOT_UUID ESP_UUID LUKS_UUID sv mp opts
  ROOT_UUID=$(blkid -s UUID -o value "/dev/mapper/$MAPPER")
  BOOT_UUID=$(blkid -s UUID -o value "$BOOTPART")
  ESP_UUID=$(blkid -s UUID -o value "$ESP")
  LUKS_UUID=$(blkid -s UUID -o value "$LUKSPART")
  [[ -n $ROOT_UUID && -n $BOOT_UUID && -n $ESP_UUID && -n $LUKS_UUID ]] || die "Couldn't read UUIDs."

  # Keep whatever the installer put there, just in case
  [[ -s $TARGET/etc/fstab ]] && cp -a "$TARGET/etc/fstab" "$TARGET/etc/fstab.installer"
  [[ -s $TARGET/etc/crypttab ]] && cp -a "$TARGET/etc/crypttab" "$TARGET/etc/crypttab.installer"

  {
    echo "# /etc/fstab - written by 01-mint-install.sh"
    echo "# btrfs mounts use subvol= NAMES (not numeric IDs) so a rolled-back @ just works."
    echo "# <file system>                           <mount point>             <type> <options>                         <dump> <pass>"
    for sv in "${SUBVOLS[@]}"; do
      mp=${SUBVOL_MNT[$sv]}
      opts="$BTRFS_OPTS,subvol=/$sv"
      [[ $sv == @libvirt_images ]] && opts="noatime,subvol=/$sv"
      printf 'UUID=%s  %-25s btrfs  %-33s 0 0\n' "$ROOT_UUID" "$mp" "$opts"
    done
    printf 'UUID=%-36s  %-25s ext4   %-33s 0 2\n' "$BOOT_UUID" /boot "defaults,noatime"
    printf 'UUID=%-36s  %-25s vfat   %-33s 0 1\n' "$ESP_UUID" /boot/efi "umask=0077"
    echo "# No disk swap: zram (zram-tools) handles swap."
  } > "$TARGET/etc/fstab"

  {
    echo "# <name>  <device>  <key>  <options>"
    echo "# 'none' = ask for the passphrase. 02-mint-postinstall.sh step 3 adds TPM2"
    echo "# unlock (tpm2-device=auto here on dracut, or Clevis on initramfs-tools)."
    echo "$MAPPER UUID=$LUKS_UUID none luks,discard"
  } > "$TARGET/etc/crypttab"

  echo
  cat "$TARGET/etc/fstab"
  echo
  cat "$TARGET/etc/crypttab"
  ok "fstab and crypttab written"
  cat <<EOF

Next:
  1. Back in the installer, click Next to continue the install.
  2. When it finishes and asks to restart, choose NO.
  3. Then run:   $0 finish
EOF
}

# =============================================================================
# Phase 3: finish (HWE kernel, initramfs, GRUB, checks)
# =============================================================================
cmd_finish() {
  need_root finish
  exec > >(tee -a "$LOG") 2>&1
  info "Finishing the install (log: $LOG)"
  pick_disk
  find_disk_parts
  open_luks
  mount_target          # remounts /boot and /boot/efi, which the installer unmounts
  grep -q "$MAPPER" "$TARGET/etc/crypttab" 2>/dev/null \
    || die "$TARGET/etc/crypttab has no $MAPPER line. Did you run '$0 pause' during the install?"
  grep -qE 'subvol=/@([[:space:],]|$)' "$TARGET/etc/fstab" \
    || die "$TARGET/etc/fstab doesn't mount subvol=/@. Run '$0 pause' again, then this."

  local GEN LUKS_UUID
  GEN=$(detect_initrd_gen "$TARGET")
  LUKS_UUID=$(blkid -s UUID -o value "$LUKSPART")
  info "Installed system builds its initramfs with: $GEN"

  info "Configuring the installed system (chroot)"
  cat > "$TARGET/root/finish-setup.sh" <<'CHROOT'
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 LC_ALL=C.UTF-8
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  ->\033[0m %s\n' "$*"; }
APT=(apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# Install only packages that exist (names move between releases)
avail() { local p out=(); for p in "$@"; do apt-cache show "$p" &>/dev/null && out+=("$p") || warn "not in repos: $p"; done; echo "${out[@]}"; }

echo "INITRD_GEN=$GEN" > /etc/linuxmintinstall.conf
apt-get update

# Ubuntu release behind Mint (26.04) -> HWE metapackage name
UBU_REL=26.04
[[ -r /etc/upstream-release/lsb-release ]] && UBU_REL=$(. /etc/upstream-release/lsb-release; echo "$DISTRIB_RELEASE")

# btrfs tools, zram, unlock tooling for this initramfs generator
COMMON=(cryptsetup systemd-cryptsetup btrfs-progs zram-tools rsync efibootmgr linux-firmware intel-microcode)
if [[ $GEN == initramfs-tools ]]; then COMMON+=(cryptsetup-initramfs); fi
# shellcheck disable=SC2046
"${APT[@]}" install $(avail "${COMMON[@]}")
ok "cryptsetup, btrfs-progs, zram-tools, firmware"

if [[ $GEN == dracut ]]; then
  # dracut + systemd in the initrd: include crypttab so the root container is
  # unlocked by systemd-cryptsetup (and by the TPM after 02 step 3).
  install -d /etc/dracut.conf.d
  cat > /etc/dracut.conf.d/90-linuxmintinstall.conf <<'EOF'
# Written by 01-mint-install.sh: unlock the LUKS root and mount btrfs in the initrd.
add_dracutmodules+=" crypt btrfs systemd "
install_items+=" /etc/crypttab "
EOF
  # Belt and braces: tell the initrd which LUKS device holds root
  install -d /etc/default/grub.d
  cat > /etc/default/grub.d/60-linuxmintinstall.cfg <<EOF
# Written by 01-mint-install.sh: dracut unlocks this LUKS container at boot
GRUB_CMDLINE_LINUX="\$GRUB_CMDLINE_LINUX rd.luks.uuid=$LUKS_UUID"
EOF
  ok "dracut: crypt + btrfs modules, crypttab included, rd.luks.uuid=$LUKS_UUID"
fi

# HWE kernel metapackage: follows Ubuntu's newer kernels (7.3 and later)
HWE="linux-generic-hwe-$UBU_REL"
if apt-cache show "$HWE" &>/dev/null; then
  "${APT[@]}" install "$HWE"
  ok "HWE kernel: $HWE"
else
  warn "$HWE not found; staying on the stock kernel"
fi
ok "Kernels: $(ls /boot/vmlinuz-* | sed 's|/boot/vmlinuz-||' | paste -sd' ')"

# Make sure nothing blacklists nouveau (we want it, not the NVIDIA blob)
if grep -rqsE '^[[:space:]]*blacklist[[:space:]]+nouveau' /etc/modprobe.d /usr/lib/modprobe.d; then
  warn "nouveau is blacklisted in modprobe.d: remove that line so the T600 gets a driver"
fi

# zram: 25% of RAM, zstd. No disk swap, no hibernation.
sed -i 's/^#\?ALGO=.*/ALGO=zstd/; s/^#\?PERCENT=.*/PERCENT=25/' /etc/default/zramswap
grep -q '^ALGO=' /etc/default/zramswap    || echo 'ALGO=zstd'  >> /etc/default/zramswap
grep -q '^PERCENT=' /etc/default/zramswap || echo 'PERCENT=25' >> /etc/default/zramswap
systemctl enable zramswap 2>/dev/null || true
ok "zram swap (zstd, 25% of RAM)"

# Persistent journal, so a failed boot leaves logs behind
mkdir -p /var/log/journal

# GRUB: the installer normally put shim + GRUB on the ESP. Only install if not.
if compgen -G '/boot/efi/EFI/*/shimx64.efi' >/dev/null; then
  ok "shim + GRUB already on the ESP"
else
  warn "No shim on the ESP; installing signed GRUB + shim"
  "${APT[@]}" install grub-efi-amd64 grub-efi-amd64-signed shim-signed
  grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=ubuntu --recheck
fi

if [[ $GEN == dracut ]]; then
  dracut -f --regenerate-all
else
  update-initramfs -u -k all
fi
update-grub
ok "initramfs ($GEN) and GRUB updated"
CHROOT
  chmod 700 "$TARGET/root/finish-setup.sh"
  arch-chroot "$TARGET" /usr/bin/env GEN="$GEN" LUKS_UUID="$LUKS_UUID" bash /root/finish-setup.sh
  rm -f "$TARGET/root/finish-setup.sh"

  # Hand the post-install script to the user the installer created (UID 1000)
  local here USERNAME
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  USERNAME=$(chroot "$TARGET" getent passwd 1000 | cut -d: -f1 || true)
  if [[ -n $USERNAME && -f $here/02-mint-postinstall.sh ]]; then
    install -m 0755 "$here/02-mint-postinstall.sh" "$TARGET/home/$USERNAME/02-mint-postinstall.sh"
    chroot "$TARGET" chown "$USERNAME:$USERNAME" "/home/$USERNAME/02-mint-postinstall.sh"
    ok "Copied 02-mint-postinstall.sh to /home/$USERNAME"
  else
    warn "Couldn't copy 02-mint-postinstall.sh (user or file not found); clone the repo after first boot."
  fi
  cp "$LOG" "$TARGET/var/log/01-mint-install.log" 2>/dev/null || true

  run_checks

  echo
  warn "Copy the LUKS header backup OFF this machine before you reboot (vault / USB)."
  cat <<EOF

Next:
  1. Copy the LUKS header backup off this machine.
  2. Reboot, remove the USB. Type the LUKS passphrase once (no TPM yet).
  3. Log in to Cinnamon. Check:   uname -r
  4. Run:  ~/02-mint-postinstall.sh   (Snapper, TPM unlock, apps, firewall)

If something won't boot: boot this USB again, then
  sudo $0 mount     and     sudo arch-chroot $TARGET
EOF
  if yesno "Unmount, close the disk and reboot now?" n; then
    umount_target
    systemctl reboot
  fi
}

# =============================================================================
# check / mount (rescue from the live USB)
# =============================================================================
cmd_check_or_mount() {
  need_root "$1"
  pick_disk
  find_disk_parts
  open_luks
  mount_target
  if [[ $1 == check ]]; then
    run_checks
    if yesno "Unmount and close the disk now?" y; then umount_target; fi
  else
    ok "Mounted at $TARGET. Enter it with: sudo arch-chroot $TARGET"
    ok "When done: sudo umount -R $TARGET && sudo cryptsetup close $MAPPER"
  fi
}

# -----------------------------------------------------------------------------
case "${1:-}" in
  prep)         cmd_prep ;;
  pause)        cmd_pause ;;
  finish)       cmd_finish ;;
  check|mount)  cmd_check_or_mount "$1" ;;
  *) echo "Usage: sudo $0 {prep|pause|finish|check|mount}  (see the header or README)" >&2; exit 2 ;;
esac
