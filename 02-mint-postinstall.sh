#!/usr/bin/env bash
# =============================================================================
# 02-mint-postinstall.sh
# Post-install for the Linux Mint 27 encrypted-btrfs system built by
# 01-mint-install.sh. Same steps as LMDEInstall's 02-lmde-postinstall.sh,
# adapted to Mint 27's Ubuntu 26.04 base: HWE kernel, Ubuntu package names,
# and TPM unlock that matches the initramfs generator 01 recorded in
# /etc/linuxmintinstall.conf:
#   dracut          -> systemd-cryptenroll (TPM2, PCR 7) + tpm2-device=auto
#   initramfs-tools -> Clevis (TPM2, PCR 7) + clevis-initramfs
#
# Run as your NORMAL USER after first boot (terminal in Cinnamon is fine).
# It asks yes/no before each step and, once Snapper is set up, takes a
# snapshot before every step that changes the system.
#
#    1. System update + sanity checks (HWE kernel, Secure Boot, nouveau)
#    2. Snapper + grub-btrfs (snapshots in the GRUB menu) + Btrfs Assistant
#       + /boot copy inside every snapshot
#    3. TPM2 auto-unlock bound to PCR 7 (Secure Boot state)
#    4. Core utilities + printing
#    5. Network tools
#    6. Sync & VPN: Syncthing, Tailscale, Mullvad
#    7. Virtualization: QEMU/KVM/libvirt, OVMF, swtpm, SMB
#    8. Flatpak apps
#    9. Brave Origin + RealVNC Viewer
#   10. Backup tools
#   11. UFW firewall (deny in / allow out + Warpinator, KDE Connect, Syncthing, Tailscale, libvirt)
#
# Logs: ~/mint-postinstall.log
# =============================================================================
set -euo pipefail

LOG="$HOME/mint-postinstall.log"
SNAPPER_CFG=root
MAPPER=cryptroot
CONF=/etc/linuxmintinstall.conf
# Ubuntu codename behind Mint 27 (resolute), for third-party Ubuntu repos
UBU_CODENAME=$(. /etc/os-release; echo "${UBUNTU_CODENAME:-resolute}")
TPM_PCRS='{"pcr_bank":"sha256","pcr_ids":"7"}'

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
info() { printf '\n\033[1;34m==>\033[0m \033[1m%s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  ->\033[0m %s\n' "$*"; }
have() { command -v "$1" &>/dev/null; }

yesno() {
  local prompt=$1 default=${2:-n} reply hint
  [[ $default == y ]] && hint="[Y/n]" || hint="[y/N]"
  read -r -p "$prompt $hint " reply || true
  reply=${reply:-$default}
  [[ ${reply,,} == y* ]]
}

# apt-get (not Mint's 'apt' wrapper) without dialogs
APT=(sudo env DEBIAN_FRONTEND=noninteractive apt-get -y
     -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

wait_net() {
  for _ in {1..30}; do
    getent hosts archive.ubuntu.com >/dev/null && return 0
    sleep 2
  done
  warn "No network. Fix it (network applet or nmtui), then press Enter."
  read -r _ || true
  getent hosts archive.ubuntu.com >/dev/null
}

retry() {
  local n=1
  until "$@"; do
    ((n >= 3)) && return 1
    warn "Command failed (try $n/3): $*"
    wait_net || true
    n=$((n+1))
  done
}

# Install only packages that exist in the repos, so one renamed package
# doesn't abort the whole transaction.
install_pkgs() {   # install_pkgs [--no-install-recommends] pkg...
  local opts=() avail=() missing=() p
  [[ ${1:-} == --no-install-recommends ]] && { opts+=("$1"); shift; }
  for p in "$@"; do
    if apt-cache show "$p" &>/dev/null; then avail+=("$p"); else missing+=("$p"); fi
  done
  ((${#missing[@]})) && warn "Not in the repos, skipping: ${missing[*]}"
  ((${#avail[@]})) || return 0
  wait_net
  retry "${APT[@]}" install "${opts[@]}" "${avail[@]}"
}
apt_install()       { install_pkgs "$@"; }
apt_install_norec() { install_pkgs --no-install-recommends "$@"; }

# Snapshot before a step (no-op until Snapper is set up in step 2)
snap() {
  if have snapper && sudo snapper -c "$SNAPPER_CFG" get-config &>/dev/null; then
    sudo snapper -c "$SNAPPER_CFG" create -c number --userdata important=yes -d "$1" && ok "Snapshot: $1"
  fi
}

# The LUKS partition behind /dev/mapper/cryptroot
luks_dev() { sudo cryptsetup status "$MAPPER" 2>/dev/null | awk '/device:/ {print $2}'; }

# Which initramfs generator builds /boot/initrd.img-*? (recorded by 01)
INITRD_GEN=$(sed -n 's/^INITRD_GEN=//p' "$CONF" 2>/dev/null || true)
if [[ -z $INITRD_GEN ]]; then
  if dpkg -s dracut &>/dev/null && ! dpkg -s initramfs-tools &>/dev/null; then INITRD_GEN=dracut
  else INITRD_GEN=initramfs-tools; fi
fi

# List the files in an initramfs image
initrd_ls() { if [[ $INITRD_GEN == dracut ]]; then sudo lsinitrd "$1"; else sudo lsinitramfs "$1"; fi; }
# Does it contain PATTERN? (no grep -q: keep the lister from dying of SIGPIPE)
initrd_has() { initrd_ls "$1" 2>/dev/null | grep -- "$2" >/dev/null; }

tpm_bound() {   # true if the LUKS device has a TPM2 unlock enrolled
  local dev; dev=$(luks_dev)
  [[ -n $dev ]] || return 1
  if [[ $INITRD_GEN == dracut ]]; then
    sudo systemd-cryptenroll "$dev" 2>/dev/null | grep -q tpm2
  else
    have clevis && sudo clevis luks list -d "$dev" 2>/dev/null | grep -q tpm2
  fi
}

# Any initramfs rebuild must keep the unlock pieces in it
rebuild_initramfs() {
  if [[ $INITRD_GEN == dracut ]]; then
    sudo dracut -f --regenerate-all
  else
    sudo update-initramfs -u -k all
  fi
  local img bad=0
  for img in /boot/initrd.img-*; do
    if ! initrd_has "$img" crypttab; then
      warn "crypttab MISSING from $(basename "$img")"; bad=1
    fi
    if tpm_bound; then
      if [[ $INITRD_GEN == dracut ]] && initrd_has "$img" libtss2; then
        ok "TPM2 libraries (tpm2-tss) present in $(basename "$img")"
      elif [[ $INITRD_GEN != dracut ]] && initrd_has "$img" bin/clevis; then
        ok "Clevis (TPM unlock) present in $(basename "$img")"
      else
        warn "TPM unlock pieces MISSING from $(basename "$img")"; bad=1
      fi
    fi
  done
  ((bad == 0)) || warn "Check /etc/crypttab and the $INITRD_GEN config before rebooting!"
}

if [[ $EUID -eq 0 ]]; then
  echo "Run this as your normal user, not root. It uses sudo when needed." >&2
  exit 1
fi

exec > >(tee -a "$LOG") 2>&1
info "Linux Mint 27 post-install (log: $LOG, initramfs: $INITRD_GEN)"
sudo -v
while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done 2>/dev/null &

wait_net

# =============================================================================
# 1. System update + sanity checks
# =============================================================================
info "Step 1: Updating the system"
retry sudo apt-get update
retry "${APT[@]}" full-upgrade
apt_install curl ca-certificates gnupg git make gawk inotify-tools rsync \
            pciutils usbutils lsb-release mokutil
ok "System up to date"

KVER=$(uname -r)
ok "Running kernel $KVER"
if dpkg -l 'linux-generic-hwe-*' 2>/dev/null | grep -q '^ii'; then
  ok "HWE kernel metapackage installed (newer kernels arrive with updates)"
else
  warn "No HWE kernel metapackage. Install it:  sudo apt-get install linux-generic-hwe-26.04"
fi

SB_ON=0
if mokutil --sb-state 2>/dev/null | grep -qi enabled; then
  SB_ON=1; ok "Secure Boot is enabled"
else
  warn "Secure Boot is OFF. Turn it on (standard mode, factory keys) BEFORE step 3 (TPM unlock)."
fi

NV_DRV=$(lspci -k -d 10de: 2>/dev/null | awk -F': ' '/Kernel driver in use/ {print $2; exit}')
if [[ -z $(lspci -d 10de: 2>/dev/null) ]]; then
  ok "No NVIDIA GPU found (nothing to check)"
elif [[ $NV_DRV == nouveau ]]; then
  ok "NVIDIA T600 is on nouveau"
  if sudo dmesg | grep -iE 'nouveau.*(gsp|firmware).*(fail|error|-2)' >/dev/null; then
    warn "nouveau reported firmware errors: sudo dmesg | grep -iE 'nouveau|gsp'"
    warn "Update firmware: sudo apt-get install --only-upgrade linux-firmware  (then reboot)"
  fi
else
  warn "NVIDIA GPU driver in use: '${NV_DRV:-none}' (expected nouveau)"
fi

# =============================================================================
# 2. Snapper + grub-btrfs + /boot copy in snapshots
# =============================================================================
if yesno "Step 2: set up Snapper and grub-btrfs (snapshots in the GRUB menu)?" y; then
  info "Installing Snapper and Btrfs Assistant"
  apt_install snapper btrfs-progs btrfs-assistant   # btrfs-assistant: Qt GUI for Snapper/subvolumes

  if ! sudo snapper -c "$SNAPPER_CFG" get-config &>/dev/null; then
    # snapper create-config insists on creating its own nested .snapshots
    # subvolume; swap our @snapshots subvolume back in afterwards.
    sudo umount /.snapshots 2>/dev/null || true
    sudo rmdir /.snapshots 2>/dev/null || true
    sudo snapper -c "$SNAPPER_CFG" create-config /
    sudo btrfs subvolume delete /.snapshots
    sudo mkdir /.snapshots
    sudo mount -a
    sudo chmod 750 /.snapshots
    findmnt -no SOURCE /.snapshots | grep -q '@snapshots' \
      && ok "/.snapshots is the @snapshots subvolume" \
      || warn "/.snapshots is not mounted from @snapshots; check /etc/fstab"
  else
    ok "Snapper config '$SNAPPER_CFG' already exists"
  fi

  sudo snapper -c "$SNAPPER_CFG" set-config ALLOW_GROUPS=sudo SYNC_ACL=yes \
    TIMELINE_CREATE=yes TIMELINE_LIMIT_HOURLY=5 TIMELINE_LIMIT_DAILY=7 \
    TIMELINE_LIMIT_WEEKLY=2 TIMELINE_LIMIT_MONTHLY=0 TIMELINE_LIMIT_YEARLY=0 \
    NUMBER_LIMIT=20 NUMBER_LIMIT_IMPORTANT=10
  sudo systemctl enable --now snapper-timeline.timer snapper-cleanup.timer
  if compgen -G '/etc/apt/apt.conf.d/*snapper*' >/dev/null; then
    ok "Snapper apt hook present (pre/post snapshots on every apt run)"
  else
    warn "No Snapper apt hook found in /etc/apt/apt.conf.d/"
  fi

  # /boot is a separate unencrypted partition (so the TPM can unlock root),
  # which means snapshots of @ don't contain the kernels. This hook copies
  # /boot into /.bootbackup on @ before and after every apt run. It sorts
  # before Snapper's hook (80snapper), so each pre-snapshot carries the
  # kernels that matched it. Restoring: see README "Rolling back".
  info "Adding the /boot -> /.bootbackup apt hook"
  sudo tee /etc/apt/apt.conf.d/50bootbackup >/dev/null <<'EOF'
// Copy /boot (minus the ESP) into the root subvolume so Snapper snapshots
// carry matching kernels. Written by 02-mint-postinstall.sh.
DPkg::Pre-Invoke  { "if mountpoint -q /boot; then rsync -a --delete --exclude=/efi/ /boot/ /.bootbackup/ || true; fi"; };
DPkg::Post-Invoke { "if mountpoint -q /boot; then rsync -a --delete --exclude=/efi/ /boot/ /.bootbackup/ || true; fi"; };
EOF
  sudo rsync -a --delete --exclude=/efi/ /boot/ /.bootbackup/
  ok "/boot copied to /.bootbackup (refreshed on every apt run)"

  info "Installing grub-btrfs"
  if dpkg -s grub-btrfs &>/dev/null || [[ -x /etc/grub.d/41_snapshots-btrfs ]]; then
    ok "grub-btrfs already installed"
  elif apt-cache show grub-btrfs &>/dev/null; then
    apt_install grub-btrfs
  else
    warn "grub-btrfs isn't in the repos; installing from upstream"
    if [[ ! -d /opt/grub-btrfs ]]; then
      retry sudo git clone --depth 1 https://github.com/Antynea/grub-btrfs.git /opt/grub-btrfs
    else
      sudo git -C /opt/grub-btrfs pull --ff-only || true
    fi
    sudo make -C /opt/grub-btrfs install
  fi
  sudo systemctl daemon-reload
  sudo systemctl enable --now grub-btrfsd.service \
    && ok "grub-btrfsd watching /.snapshots" \
    || warn "Couldn't start grub-btrfsd; check: systemctl status grub-btrfsd"

  # Timeshift ships with Mint. Leave it installed but unconfigured: running
  # it and Snapper against the same subvolumes causes conflicts.
  if dpkg -s timeshift &>/dev/null; then
    warn "Timeshift is installed: don't set it up. Snapper owns snapshots on this system."
  fi

  sudo snapper -c "$SNAPPER_CFG" create -c number --userdata important=yes -d "baseline (post-install start)"
  sudo update-grub
  ok "Snapper + grub-btrfs ready"
fi

# =============================================================================
# 3. TPM2 auto-unlock (PCR 7)
#    dracut          -> systemd-cryptenroll + crypttab tpm2-device=auto
#    initramfs-tools -> Clevis + clevis-initramfs
# =============================================================================
if yesno "Step 3: unlock the disk automatically with the TPM (PCR 7, via $INITRD_GEN)?" y; then
  LUKSDEV=$(luks_dev)
  if [[ -z $LUKSDEV ]]; then
    warn "Couldn't find the device behind /dev/mapper/$MAPPER; skipping."
  elif [[ ! -e /dev/tpmrm0 ]]; then
    warn "No TPM 2.0 (/dev/tpmrm0). Turn on Intel PTT / TPM in firmware; skipping."
  elif ((SB_ON == 0)) && ! yesno "  Secure Boot is OFF, so PCR 7 protects little. Bind anyway?" n; then
    warn "Skipped. Turn Secure Boot on, then run this script again (answer n to the other steps)."
  else
    snap "pre-tpm-unlock"

    if [[ $INITRD_GEN == dracut ]]; then
      info "TPM2 via systemd-cryptenroll"
      apt_install tpm2-tools
      # dracut's tpm2-tss module needs the device TCTI library (name carries an ABI suffix)
      TCTI=$(apt-cache search --names-only '^libtss2-tcti-device' | awk '{print $1}' | head -n1)
      [[ -n $TCTI ]] && apt_install "$TCTI"
      if tpm_bound; then
        ok "Already enrolled:"
        sudo systemd-cryptenroll "$LUKSDEV"
        if yesno "  Re-enroll for the current Secure Boot state (after a firmware/SB change)?" n; then
          sudo systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs=7 "$LUKSDEV"
          ok "Re-enrolled"
        fi
      else
        info "Enrolling $LUKSDEV with the TPM (PCR 7). Enter your LUKS passphrase when asked."
        sudo systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=7 "$LUKSDEV"
        sudo systemd-cryptenroll "$LUKSDEV"
        ok "Enrolled: the TPM releases the key only while Secure Boot state is unchanged"
      fi
      # crypttab: let systemd-cryptsetup in the initrd try the TPM first
      if ! grep -qE "^${MAPPER}[[:space:]].*tpm2-device=" /etc/crypttab; then
        sudo sed -i -E "/^${MAPPER}[[:space:]]/ s/^(\S+\s+\S+\s+\S+\s+)(\S+)/\1\2,tpm2-device=auto/" /etc/crypttab
      fi
      grep -E "^${MAPPER}[[:space:]]" /etc/crypttab
      # dracut: pull the TPM2 libraries into the initrd
      echo 'add_dracutmodules+=" tpm2-tss "' | sudo tee /etc/dracut.conf.d/91-linuxmintinstall-tpm.conf >/dev/null
    else
      info "TPM2 via Clevis"
      apt_install clevis clevis-tpm2 clevis-luks clevis-initramfs tpm2-tools
      if tpm_bound; then
        ok "Already bound to the TPM:"
        sudo clevis luks list -d "$LUKSDEV"
        if yesno "  Re-bind it to the current Secure Boot state (after a firmware/SB change)?" n; then
          SLOT=$(sudo clevis luks list -d "$LUKSDEV" | awk -F: '/tpm2/ {print $1; exit}')
          sudo clevis luks regen -q -d "$LUKSDEV" -s "$SLOT"
          ok "Re-bound slot $SLOT"
        fi
      else
        info "Binding $LUKSDEV to the TPM (PCR 7). Enter your LUKS passphrase when asked."
        sudo clevis luks bind -d "$LUKSDEV" tpm2 "$TPM_PCRS"
        sudo clevis luks list -d "$LUKSDEV"
        ok "Bound: the TPM releases the key only while Secure Boot state is unchanged"
      fi
    fi
    rebuild_initramfs

    # New keyslot/token -> fresh header backup
    HDR="$HOME/luks-header-$(hostname)-$(date +%Y%m%d).img"
    sudo rm -f "$HDR"
    sudo cryptsetup luksHeaderBackup "$LUKSDEV" --header-backup-file "$HDR"
    sudo chown "$USER:$USER" "$HDR"
    ok "LUKS header backed up to $HDR (copy it off this machine)"
  fi
fi

# =============================================================================
# 4. Core utilities + printing
# =============================================================================
if yesno "Step 4: install core utilities and printing?" y; then
  snap "pre-core-utils"
  info "Installing core utilities and printing"
  CORE_PKGS=(
    plocate                  # fast 'locate'
    man-db manpages
    wget git rclone rsync
    unzip zip 7zip
    htop btop tree jq fastfetch
    fonts-terminus fonts-terminus-otb

    # Printing (Mint ships most of this; system-config-printer is the GUI)
    cups cups-filters cups-browsed
    printer-driver-cups-pdf  # print-to-PDF
    printer-driver-gutenprint
    ghostscript
    system-config-printer

    # Network printer discovery
    avahi-daemon libnss-mdns
  )
  apt_install "${CORE_PKGS[@]}"
  sudo systemctl enable --now cups.service avahi-daemon.service 2>/dev/null || true
  sudo systemctl enable --now plocate-updatedb.timer 2>/dev/null || true
  sudo usermod -aG lpadmin "$USER"
  ok "Core utilities and printing installed"
fi

# =============================================================================
# 5. Network tools
# =============================================================================
if yesno "Step 5: install network tools?" y; then
  snap "pre-network-tools"
  info "Installing network tools"
  NET_PKGS=(
    bind9-dnsutils bind9-host         # dig, nslookup, host
    iputils-ping iputils-tracepath iputils-arping
    inetutils-telnet
    net-tools                         # ifconfig, netstat (legacy)
    traceroute mtr-tiny
    nmap tcpdump iperf3 ethtool whois
    netcat-openbsd
  )
  apt_install "${NET_PKGS[@]}"
  ok "Network tools installed"
fi

# =============================================================================
# 6. Sync & VPN: Syncthing, Tailscale, Mullvad
# =============================================================================
if yesno "Step 6: install Syncthing, Tailscale and Mullvad VPN?" y; then
  snap "pre-sync-vpn"

  info "Installing Syncthing"
  apt_install syncthing
  systemctl --user enable --now syncthing.service 2>/dev/null \
    && ok "Syncthing running as a user service (http://127.0.0.1:8384)" \
    || warn "Enable it later: systemctl --user enable --now syncthing"

  # Tailscale's Ubuntu repo for the codename behind Mint (resolute = 26.04).
  # Falls back to Tailscale's install.sh, which also maps Mint to Ubuntu.
  info "Installing Tailscale (Ubuntu $UBU_CODENAME repo)"
  if ! have tailscale; then
    if sudo curl -fsSLo /usr/share/keyrings/tailscale-archive-keyring.gpg \
         "https://pkgs.tailscale.com/stable/ubuntu/$UBU_CODENAME.noarmor.gpg" \
       && sudo curl -fsSLo /etc/apt/sources.list.d/tailscale.list \
         "https://pkgs.tailscale.com/stable/ubuntu/$UBU_CODENAME.tailscale-keyring.list"; then
      retry sudo apt-get update
    else
      warn "No Tailscale repo for '$UBU_CODENAME' yet; using Tailscale's install.sh"
      sudo rm -f /etc/apt/sources.list.d/tailscale.list
      wait_net && curl -fsSL https://tailscale.com/install.sh | sh || true
    fi
  fi
  apt_install tailscale
  have tailscale && sudo systemctl enable --now tailscaled.service && ok "Tailscale installed"

  info "Installing Mullvad VPN"
  if ! dpkg -s mullvad-vpn &>/dev/null; then
    retry sudo curl -fsSLo /usr/share/keyrings/mullvad-keyring.asc \
      https://repository.mullvad.net/deb/mullvad-keyring.asc
    echo "deb [signed-by=/usr/share/keyrings/mullvad-keyring.asc arch=$(dpkg --print-architecture)] https://repository.mullvad.net/deb/stable stable main" \
      | sudo tee /etc/apt/sources.list.d/mullvad.list >/dev/null
    retry sudo apt-get update
  fi
  apt_install mullvad-vpn
  if dpkg -s mullvad-vpn &>/dev/null; then
    sudo systemctl enable mullvad-daemon.service
    ok "Mullvad VPN installed"
  fi
fi

# =============================================================================
# 7. Virtualization: QEMU / KVM / libvirt + TPM + SMB
# =============================================================================
if yesno "Step 7: install the virtualization stack?" y; then
  snap "pre-virtualization"
  info "Installing virtualization stack"
  VIRT_PKGS=(
    qemu-system-x86 qemu-utils
    libvirt-daemon-system libvirt-clients
    virt-manager virt-viewer virtinst
    ovmf                     # UEFI + Secure Boot firmware for Win11
    swtpm swtpm-tools        # TPM 2.0 for Win11
    dnsmasq-base
    virtiofsd
    bridge-utils
    cpu-checker              # kvm-ok

    # SMB / CIFS (Nemo browses smb:// through gvfs-backends)
    samba smbclient cifs-utils gvfs-backends
  )
  apt_install "${VIRT_PKGS[@]}"

  info "Configuring virtualization"
  [[ -e /dev/kvm ]] && ok "KVM is available" \
    || warn "/dev/kvm missing: enable Intel VT-x (and VT-d) in firmware"
  sudo systemctl enable --now libvirtd.service 2>/dev/null || true
  sudo usermod -aG libvirt,kvm "$USER"

  mkdir -p "$HOME/.config/libvirt"
  grep -qs '^uri_default' "$HOME/.config/libvirt/libvirt.conf" \
    || echo 'uri_default = "qemu:///system"' >> "$HOME/.config/libvirt/libvirt.conf"

  # Move libvirt's NAT network off 192.168.122.x if the LAN already uses it
  if sudo virsh net-info default &>/dev/null; then
    if ip -4 route | grep -v virbr | grep -q '192\.168\.122\.'; then
      warn "Your LAN uses 192.168.122.0/24; moving libvirt's network to 192.168.123.0/24"
      sudo virsh net-destroy default 2>/dev/null || true
      sudo virsh net-dumpxml default | sed 's/192\.168\.122\./192.168.123./g' > /tmp/default-net.xml
      sudo virsh net-define /tmp/default-net.xml && rm -f /tmp/default-net.xml
    fi
    sudo virsh net-autostart default >/dev/null
    sudo virsh net-start default 2>/dev/null || true
    ok "libvirt 'default' network active and set to autostart"
  fi

  # Samba server off until you configure shares
  sudo systemctl disable --now smbd.service nmbd.service 2>/dev/null || true

  if lsattr -d /var/lib/libvirt/images 2>/dev/null | awk '{print $1}' | grep -q C; then
    ok "/var/lib/libvirt/images is No_COW (+C)"
  else
    warn "/var/lib/libvirt/images is NOT No_COW. If it's empty: sudo chattr +C /var/lib/libvirt/images"
  fi

  # Lean Hyper-V block that fixed the Win11 boot loop on the other PCs
  cat > "$HOME/win11-hyperv-block.xml" <<'EOF'
<!-- Paste into the Win11 VM's <features> (virsh edit). Leave out
     reenlightenment and stimer/direct: they caused the repair-loop boot.
     Keep VMX exposed (no vmx 'disable' line) so VBS/Credential Guard work. -->
<hyperv mode="custom">
  <relaxed state="on"/>
  <vapic state="on"/>
  <spinlocks state="on" retries="8191"/>
  <vpindex state="on"/>
  <runtime state="on"/>
  <synic state="on"/>
  <stimer state="on"/>
  <frequencies state="on"/>
  <tlbflush state="on"/>
  <ipi state="on"/>
  <avic state="on"/>
</hyperv>
EOF
  ok "Virtualization configured; saved ~/win11-hyperv-block.xml (Samba server left disabled)"
fi

# =============================================================================
# 8. Flatpak apps (Mint ships Flatpak with Flathub already set up)
# =============================================================================
if yesno "Step 8: install Flatpak apps?" y; then
  snap "pre-flatpak"
  apt_install flatpak
  retry sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo

  # LibreOffice, Thunderbird, a calculator and a calendar come with Mint already
  FLATPAKS=(
    com.github.tchx84.Flatseal              # Flatpak permissions editor
    io.github.flattool.Warehouse            # Flatpak manager
    io.github.giantpinkrobots.flatsweep     # leftover cleaner
    com.microsoft.Edge
    com.ticktick.TickTick
    net.cozic.joplin_desktop
    dev.deedles.Trayscale                   # Tailscale tray GUI (GTK, fits Cinnamon)
    org.gnome.Snapshot                      # webcam
    us.zoom.Zoom
  )
  info "Installing Flatpak apps"
  wait_net
  retry sudo flatpak install -y --noninteractive --system flathub "${FLATPAKS[@]}"
  ok "Flatpak apps installed"
fi

# =============================================================================
# 9. Vendor apps: Brave Origin, RealVNC Viewer
# =============================================================================
if yesno "Step 9: install Brave Origin and RealVNC Viewer?" y; then
  snap "pre-vendor-apps"
  info "Installing Brave Origin (official Brave installer)"
  if dpkg -s brave-origin &>/dev/null; then
    ok "Brave Origin already installed"
  elif wait_net && curl -fsS https://dl.brave.com/install.sh | FLAVOR=origin sh; then
    ok "Brave Origin installed"
  else
    warn "Brave Origin install failed. Retry: curl -fsS https://dl.brave.com/install.sh | FLAVOR=origin sh"
  fi

  info "Installing RealVNC Viewer"
  if dpkg -s realvnc-vnc-viewer &>/dev/null; then
    ok "RealVNC Viewer already installed"
  else
    shopt -s nullglob
    VNC_DEBS=("$HOME"/Downloads/VNC-Viewer-*-Linux-x64.deb "$HOME"/VNC-Viewer-*-Linux-x64.deb)
    shopt -u nullglob
    if ((${#VNC_DEBS[@]})); then
      VNC_DEB=$(printf '%s\n' "${VNC_DEBS[@]}" | sort -V | tail -n1)
      retry "${APT[@]}" install "$VNC_DEB"
      ok "RealVNC Viewer installed from $(basename "$VNC_DEB")"
    else
      warn "No VNC-Viewer-*-Linux-x64.deb in ~/Downloads. Get the DEB x64 from"
      warn "  https://www.realvnc.com/en/connect/download/viewer/linux/"
      warn "then: sudo apt-get install ~/Downloads/VNC-Viewer-*-Linux-x64.deb"
    fi
  fi
fi

# =============================================================================
# 10. Backup tools
# =============================================================================
if yesno "Step 10: install backup tools?" y; then
  snap "pre-backup-tools"
  info "Installing backup tools"
  BACKUP_PKGS=(
    restic                  # encrypted, deduplicated backups
    borgbackup borgmatic    # Borg + config-driven runs
    vorta                   # Qt GUI for Borg
    rsync rclone
    btrfs-progs             # btrfs send/receive for snapshot backups
    partclone clonezilla    # imaging
  )
  apt_install "${BACKUP_PKGS[@]}"
  ok "Backup tools installed"
fi

# =============================================================================
# 11. UFW firewall
# =============================================================================
if yesno "Step 11: set up the UFW firewall?" y; then
  snap "pre-ufw"
  info "Configuring UFW"
  apt_install ufw gufw
  sudo ufw default deny incoming
  sudo ufw default allow outgoing

  # Warpinator (Mint's LAN file sharing): transfer 42000 tcp/udp, auth 42001 tcp
  sudo ufw allow 42000 comment 'Warpinator'
  sudo ufw allow 42001/tcp comment 'Warpinator auth'
  ok "Warpinator ports open"

  # KDE Connect (phone integration), if it's installed (e.g. with Plasma)
  if dpkg -s kdeconnect &>/dev/null; then
    sudo ufw allow 1714:1764/tcp comment 'KDE Connect'
    sudo ufw allow 1714:1764/udp comment 'KDE Connect'
    ok "KDE Connect ports 1714-1764 open"
  fi

  if have syncthing; then
    sudo ufw allow 22000/tcp comment 'Syncthing'
    sudo ufw allow 22000/udp comment 'Syncthing'
    sudo ufw allow 21027/udp comment 'Syncthing discovery'
    ok "Syncthing ports open"
  fi

  if have tailscale; then
    sudo ufw allow in on tailscale0 comment 'Tailscale'
    ok "Inbound on tailscale0 allowed (Tailscale ACLs still apply)"
  fi

  if have virsh; then
    sudo ufw allow in on virbr0 to any port 67 proto udp comment 'libvirt DHCP'
    sudo ufw allow in on virbr0 to any port 53 comment 'libvirt DNS'
    sudo ufw route allow in on virbr0 comment 'libvirt NAT'
    sudo ufw route allow out on virbr0 comment 'libvirt NAT'
    ok "libvirt virbr0 rules added"
  fi

  sudo ufw --force enable
  sudo systemctl enable --now ufw.service
  sudo ufw status verbose
  ok "UFW enabled"
fi

# =============================================================================
# Checks
# =============================================================================
info "Final checks"
FAILS=0
chk() { local d=$1; shift; if "$@" &>/dev/null; then ok "$d"; else warn "FAIL: $d"; FAILS=$((FAILS+1)); fi; }
chk "Root is the @ subvolume"                bash -c "findmnt -no SOURCE / | grep -q '\[/@\]'"
chk "/boot is the ext4 partition"            bash -c "findmnt -no FSTYPE /boot | grep -qx ext4"
chk "HWE kernel metapackage installed"       bash -c "dpkg -l 'linux-generic-hwe-*' | grep -q '^ii'"
chk "crypttab in current initramfs"          initrd_has "/boot/initrd.img-$(uname -r)" crypttab
chk "zram swap active"                       bash -c "swapon --show=NAME --noheadings | grep -q zram"
if lspci -d 10de: 2>/dev/null | grep -q .; then
  chk "NVIDIA GPU on nouveau"                bash -c "lspci -k -d 10de: | grep -q 'in use: nouveau'"
fi
if [[ $INITRD_GEN == dracut ]]; then
  chk "TPM2 enrolled on the LUKS device"     tpm_bound
  chk "crypttab tries the TPM (tpm2-device)" grep -qE "^${MAPPER}[[:space:]].*tpm2-device=" /etc/crypttab
  chk "TPM2 libraries in current initramfs"  initrd_has "/boot/initrd.img-$(uname -r)" libtss2
elif have clevis; then
  chk "TPM2 pin bound to the LUKS device"    tpm_bound
  chk "Clevis in current initramfs"          initrd_has "/boot/initrd.img-$(uname -r)" bin/clevis
fi
if have snapper; then
  chk "Snapper config '$SNAPPER_CFG'"        sudo snapper -c "$SNAPPER_CFG" get-config
  chk "grub-btrfsd running"                  systemctl is-active grub-btrfsd
  chk "/boot copy hook installed"            test -f /etc/apt/apt.conf.d/50bootbackup
  chk "/.bootbackup has kernels"             bash -c "compgen -G '/.bootbackup/vmlinuz-*'"
fi
have virsh && chk "libvirtd active"          systemctl is-active libvirtd
have ufw   && chk "UFW active"               bash -c "sudo ufw status | grep -q 'Status: active'"
if have ufw && dpkg -s kdeconnect &>/dev/null; then
  chk "UFW allows KDE Connect"                 bash -c "sudo ufw status | grep -q '1714:1764'"
fi
((FAILS)) && warn "$FAILS check(s) failed; see above and $LOG" || ok "All checks passed"

echo
ok "Post-install complete."
cat <<EOF

Next steps:
  * Reboot. If step 3 ran, the disk unlocks with NO passphrase (the prompt
    may flash for a second). Group changes (libvirt, kvm, lpadmin) apply too.
  * Copy ~/luks-header-*.img off this machine (vault / USB), then delete it here.
  * Update Manager: if it nags about Timeshift not being set up, dismiss it
    (Snapper handles snapshots here). Don't configure Timeshift.
  * Graphics:    inxi -G   or   glxinfo -B   (Intel iGPU drives the desktop)
                 DRI_PRIME=1 glxinfo -B | grep -i renderer   (T600 via nouveau)
  * Snapshots:   snapper list   (also in GRUB's "snapshots" submenu)
  * Tailscale:   sudo tailscale up
                 sudo tailscale set --operator=\$USER   (Trayscale without root)
  * Mullvad:     mullvad account login <account-number>
  * Syncthing:   http://127.0.0.1:8384
  * Samba:       server disabled; edit /etc/samba/smb.conf, then
                 sudo systemctl enable --now smbd
  * Kernel:      HWE kernels arrive with normal updates (apt / Update Manager)
  * If the TPM stops unlocking (BIOS/Secure Boot/dbx update): type the
    passphrase once, then run this script again and answer y to step 3 ->
    "Re-bind/Re-enroll". By hand:
      dracut:          sudo systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs=7 <luks-partition>
      initramfs-tools: sudo clevis luks regen -d <luks-partition> -s <slot>
  * Rollback:    see README "Rolling back" (restore @ AND /boot from /.bootbackup)
EOF
if yesno "Reboot now?" y; then
  sudo systemctl reboot
fi
