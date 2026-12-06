# LinuxMintInstall

Linux Mint 27 "Adrien" (Ubuntu 26.04 LTS base) on the Dell Precision 3561 test laptop. It's the same design as [LMDEInstall](https://github.com/rccerrillo/LMDEInstall), ported to Mint 27:

- **LUKS2-encrypted btrfs** with Snapper-ready subvolumes
- **TPM2 auto-unlock** at boot, bound to PCR 7 (Secure Boot state), with the passphrase as fallback
- **Snapper + grub-btrfs**: apt pre/post snapshots, bootable snapshots from the GRUB menu
- **Ubuntu HWE kernel** metapackage, so newer kernels (7.3 and later) arrive with normal updates
- **nouveau** for the NVIDIA T600 (no proprietary driver, no DKMS), Intel iGPU drives the desktop
- **zram** swap, no hibernation
- Secure Boot **on** with the stock Microsoft keys (shim + signed GRUB + Ubuntu's signed kernel)

> **Beta.** Mint 27 is in beta (final expected around Christmas 2026). The scripts check every step and stop or warn rather than guess. Send the output if something looks off.

| Script | Runs where | What it does |
|---|---|---|
| `01-mint-install.sh prep` | Mint 27 live USB | Wipe, partition, LUKS2, btrfs + subvolumes, mount at `/target` |
| `live-installer-expert-mode` | Mint 27 live USB | Mint's installer copies the system into `/target` |
| `01-mint-install.sh pause` | Mint 27 live USB | Writes `fstab` + `crypttab` while the installer is paused |
| `01-mint-install.sh finish` | Mint 27 live USB | HWE kernel, zram, initramfs config, GRUB, checks |
| `02-mint-postinstall.sh` | Installed system, as you | Snapper/grub-btrfs, TPM unlock, apps, VPNs, libvirt, UFW |
| `01-mint-install.sh check` / `mount` | Mint 27 live USB | Verify or rescue-mount the installed system later |

Every section below lists the commands the scripts run.

---

## 1. Design

### What's different from LMDE

| | LMDE 7 | Mint 27 |
|---|---|---|
| Base | Debian 13 trixie | Ubuntu 26.04 LTS "resolute" |
| Installer | live-installer (expert mode) | **same** live-installer (replaced Ubiquity) |
| Newer kernel | trixie-backports | **HWE** metapackage `linux-generic-hwe-26.04` |
| Initramfs | initramfs-tools | **dracut** (Ubuntu 26.04's default), detected at install time |
| TPM unlock | Clevis + clevis-initramfs | **systemd-cryptenroll** on dracut, Clevis if it's initramfs-tools |
| Firmware | firmware-misc-nonfree etc. | `linux-firmware` |

**Initramfs detection.** Ubuntu 26.04 builds the initramfs with dracut. I couldn't confirm whether Mint 27 kept that or switched back to initramfs-tools like LMDE. `finish` checks which one the installed system uses, configures that one, and writes it to `/etc/linuxmintinstall.conf`. `02` reads that file to pick the matching TPM method. To force one: `sudo INITRD_GEN=dracut ./01-mint-install.sh finish` (or `initramfs-tools`).

### Disk layout

```
nvme0n1
├─ p1   1 GiB  FAT32 "EFI"          /boot/efi   shim + GRUB
├─ p2   2 GiB  ext4  "boot"         /boot       kernels + initramfs (NOT encrypted)
└─ p3   rest   LUKS2 "cryptroot"  → /dev/mapper/cryptroot → btrfs "mint"
        @                 /
        @home             /home
        @snapshots        /.snapshots
        @var_log          /var/log
        @var_cache        /var/cache
        @var_tmp          /var/tmp
        @libvirt_images   /var/lib/libvirt/images   (chattr +C, uncompressed)
```

btrfs mount options: `noatime,compress=zstd:1,space_cache=v2` (`noatime` only on the VM image subvolume).

### Why `/boot` is outside the encryption

GRUB can only unlock LUKS with a typed passphrase, never the TPM. So `/boot` is a small unencrypted ext4 partition, and the initramfs unlocks root, from the TPM once step 3 has run. An apt hook copies `/boot` into `/.bootbackup` on `@` before and after every apt run, so each Snapper snapshot carries the kernels that matched it.

### Security trade-off

PCR 7 measures the Secure Boot state, not the kernel or initramfs. Kernel updates therefore don't break auto-unlock. It also means someone with physical access could tamper with the unencrypted initramfs and get the TPM to release the key. That's acceptable for a test laptop. The passphrase and the LUKS header backup are your recovery path.

---

## 2. Before you start

1. **Download** `linuxmint-27-cinnamon-64bit-beta.iso` and its `sha256sum.txt` from a Mint mirror's `testing` folder, then verify:
   ```bash
   sha256sum -c --ignore-missing sha256sum.txt
   ```
2. **Write the USB** (replace `sdX`):
   ```bash
   sudo dd bs=4M conv=fsync oflag=direct status=progress if=linuxmint-27-cinnamon-64bit-beta.iso of=/dev/sdX
   ```
3. **Dell 3561 BIOS (F2)**:
   - Boot mode: **UEFI**, Legacy/CSM off
   - Storage → SATA/NVMe operation: **AHCI**
   - Security → **TPM 2.0 / Intel PTT: On**
   - Secure Boot: **On**, Deployed mode, factory (Microsoft) keys
   - Virtualization: VT-x on, VT-d on
4. Have a **second USB stick** ready for the LUKS header backup.

---

## 3. Phase 1: prepare the disk (live session)

Boot the USB (F12 → UEFI USB), connect to Wi-Fi, open a terminal:

```bash
sudo apt-get update && sudo apt-get install -y git
git clone https://github.com/rccerrillo/LinuxMintInstall.git
cd LinuxMintInstall
sudo ./01-mint-install.sh prep
```

### What `prep` runs

```bash
apt-get install -y gdisk btrfs-progs cryptsetup dosfstools e2fsprogs arch-install-scripts efibootmgr

wipefs -af /dev/nvme0n1
sgdisk --zap-all /dev/nvme0n1
sgdisk -n1:0:+1G -t1:ef00 -c1:EFI \
       -n2:0:+2G -t2:8300 -c2:boot \
       -n3:0:0   -t3:8309 -c3:cryptroot /dev/nvme0n1
mkfs.fat -F32 -n EFI /dev/nvme0n1p1
mkfs.ext4 -L boot /dev/nvme0n1p2

cryptsetup luksFormat --type luks2 --label cryptroot /dev/nvme0n1p3      # argon2id default
cryptsetup open --allow-discards /dev/nvme0n1p3 cryptroot
cryptsetup luksHeaderBackup /dev/nvme0n1p3 --header-backup-file /media/.../luks-header-mint-YYYYMMDD.img

mkfs.btrfs -L mint /dev/mapper/cryptroot
mount /dev/mapper/cryptroot /target
for sv in @ @home @snapshots @var_log @var_cache @var_tmp @libvirt_images; do
  btrfs subvolume create /target/$sv
done
umount /target

O=noatime,compress=zstd:1,space_cache=v2
mount -o $O,subvol=/@                   /dev/mapper/cryptroot /target
mount --mkdir -o $O,subvol=/@home       /dev/mapper/cryptroot /target/home
mount --mkdir -o $O,subvol=/@snapshots  /dev/mapper/cryptroot /target/.snapshots
mount --mkdir -o $O,subvol=/@var_log    /dev/mapper/cryptroot /target/var/log
mount --mkdir -o $O,subvol=/@var_cache  /dev/mapper/cryptroot /target/var/cache
mount --mkdir -o $O,subvol=/@var_tmp    /dev/mapper/cryptroot /target/var/tmp
mount --mkdir -o noatime,subvol=/@libvirt_images /dev/mapper/cryptroot /target/var/lib/libvirt/images
mount --mkdir /dev/nvme0n1p2 /target/boot
mount --mkdir /dev/nvme0n1p1 /target/boot/efi
chattr +C /target/var/lib/libvirt/images
```

The numbered list `prep` prints at the end is **steps to follow, not a menu**.

---

## 4. Phase 2: the installer in expert mode

In a **new terminal tab** (keep the first one open):

```bash
sudo live-installer-expert-mode
```

The Python `SyntaxWarning` / `Skipping unknown language code` lines in the terminal are harmless.

1. Language, time zone (America/Phoenix), keyboard.
2. User: name, username, password, hostname. Leave **home encryption off**.
3. Installation type: **Manual Partitioning** (never Automated, which would wipe the disk again).
4. Partitioning window: click **Expert mode**.
5. Advanced options: leave **"Install the GRUB boot menu on /dev/nvme0n1"** checked. On UEFI it goes to the ESP at `/target/boot/efi`.
6. Summary should say **"Use already mounted /target"**. Click **Install**.
7. Wait for **"Installation paused"**.

---

## 5. Phase 3: while the installer is paused

In the first tab:

```bash
sudo ./01-mint-install.sh pause
```

It writes `/target/etc/fstab` (UUIDs, `subvol=` names, never numeric IDs):

```
UUID=<btrfs>  /                        btrfs  noatime,compress=zstd:1,space_cache=v2,subvol=/@               0 0
UUID=<btrfs>  /home                    btrfs  noatime,compress=zstd:1,space_cache=v2,subvol=/@home           0 0
UUID=<btrfs>  /.snapshots              btrfs  noatime,compress=zstd:1,space_cache=v2,subvol=/@snapshots      0 0
UUID=<btrfs>  /var/log                 btrfs  noatime,compress=zstd:1,space_cache=v2,subvol=/@var_log        0 0
UUID=<btrfs>  /var/cache               btrfs  noatime,compress=zstd:1,space_cache=v2,subvol=/@var_cache      0 0
UUID=<btrfs>  /var/tmp                 btrfs  noatime,compress=zstd:1,space_cache=v2,subvol=/@var_tmp        0 0
UUID=<btrfs>  /var/lib/libvirt/images  btrfs  noatime,subvol=/@libvirt_images                                0 0
UUID=<boot>   /boot                    ext4   defaults,noatime                                               0 2
UUID=<esp>    /boot/efi                vfat   umask=0077                                                     0 1
```

and `/target/etc/crypttab`:

```
cryptroot UUID=<luks-partition-uuid> none luks,discard
```

Back in the installer click **Next**. When it finishes and asks to restart, choose **No**.

---

## 6. Phase 4: finish (still in the live session)

```bash
sudo ./01-mint-install.sh finish
```

It remounts `/boot` and `/boot/efi` (the installer unmounts them), detects the initramfs generator, then chroots in.

### What `finish` runs in the chroot

```bash
echo "INITRD_GEN=<dracut|initramfs-tools>" > /etc/linuxmintinstall.conf
apt-get install -y cryptsetup systemd-cryptsetup btrfs-progs zram-tools rsync efibootmgr linux-firmware intel-microcode
# initramfs-tools only:
apt-get install -y cryptsetup-initramfs
```

**dracut only.** Include crypttab and the crypt/btrfs modules, and name the LUKS device on the kernel command line:

```bash
cat > /etc/dracut.conf.d/90-linuxmintinstall.conf <<'EOF'
add_dracutmodules+=" crypt btrfs systemd "
install_items+=" /etc/crypttab "
EOF
cat > /etc/default/grub.d/60-linuxmintinstall.cfg <<'EOF'
GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX rd.luks.uuid=<luks-partition-uuid>"
EOF
```

**Everything else:**

```bash
apt-get install -y linux-generic-hwe-26.04          # HWE kernel track
# zram: zstd, 25% of RAM
sed -i 's/^#\?ALGO=.*/ALGO=zstd/; s/^#\?PERCENT=.*/PERCENT=25/' /etc/default/zramswap
systemctl enable zramswap
mkdir -p /var/log/journal
dracut -f --regenerate-all       # or: update-initramfs -u -k all
update-grub
```

If the installer didn't put shim on the ESP, `finish` installs `grub-efi-amd64-signed shim-signed` and runs `grub-install --efi-directory=/boot/efi --bootloader-id=ubuntu`. It copies `02-mint-postinstall.sh` into your home folder.

### The checks it runs

shim and GRUB on the ESP, UEFI entry → shim, GRUB root `subvol=@`, fstab and crypttab correct, generator recorded, the dracut config plus `rd.luks.uuid` (dracut) or `cryptsetup-initramfs` (initramfs-tools), every initramfs containing `crypttab` and `btrfs`, HWE metapackage installed, no NVIDIA blob, zram, `+C` VM dir, journal dir.

**Copy the LUKS header backup off the machine**, answer `y` to reboot, and remove the USB.

---

## 7. First boot

1. Type the **LUKS passphrase once** (no TPM yet).
2. Log in to Cinnamon, open a terminal:
   ```bash
   uname -r
   cat /etc/linuxmintinstall.conf               # which initramfs generator
   lspci -k | grep -A3 -i nvidia                # Kernel driver in use: nouveau
   sudo dmesg | grep -iE 'nouveau|gsp'          # no firmware errors
   mokutil --sb-state                           # SecureBoot enabled
   ```
3. If Driver Manager offers the NVIDIA driver, **decline**.

---

## 8. Post-install: `02-mint-postinstall.sh`

```bash
~/02-mint-postinstall.sh
```

Run it as your user. It asks yes/no per step. After step 2 it takes a Snapper snapshot before each later step.

### Step 1: Update + sanity checks
`apt-get full-upgrade`, base tools, then checks the kernel/HWE, Secure Boot and nouveau (with GSP firmware errors).

### Step 2: Snapper + grub-btrfs + `/boot` copy
Same as LMDE:
```bash
sudo apt-get install snapper btrfs-progs btrfs-assistant
sudo umount /.snapshots && sudo rmdir /.snapshots
sudo snapper -c root create-config /
sudo btrfs subvolume delete /.snapshots
sudo mkdir /.snapshots && sudo mount -a && sudo chmod 750 /.snapshots
sudo snapper -c root set-config ALLOW_GROUPS=sudo SYNC_ACL=yes TIMELINE_CREATE=yes \
  TIMELINE_LIMIT_HOURLY=5 TIMELINE_LIMIT_DAILY=7 TIMELINE_LIMIT_WEEKLY=2 \
  TIMELINE_LIMIT_MONTHLY=0 TIMELINE_LIMIT_YEARLY=0 NUMBER_LIMIT=20 NUMBER_LIMIT_IMPORTANT=10
sudo systemctl enable --now snapper-timeline.timer snapper-cleanup.timer
```
`/etc/apt/apt.conf.d/50bootbackup` (sorts before snapper's `80snapper` hook):
```
DPkg::Pre-Invoke  { "if mountpoint -q /boot; then rsync -a --delete --exclude=/efi/ /boot/ /.bootbackup/ || true; fi"; };
DPkg::Post-Invoke { "if mountpoint -q /boot; then rsync -a --delete --exclude=/efi/ /boot/ /.bootbackup/ || true; fi"; };
```
grub-btrfs comes from the repo if available, otherwise upstream (`git clone https://github.com/Antynea/grub-btrfs` → `make install` → `systemctl enable --now grub-btrfsd`). **Timeshift** stays installed but **unconfigured**.

### Step 3: TPM2 auto-unlock (PCR 7)
Only with Secure Boot **on**. The method follows `/etc/linuxmintinstall.conf`.

**dracut** (Ubuntu 26.04 default). This uses systemd's own TPM enrollment, the same as your Arch script:
```bash
sudo apt-get install tpm2-tools libtss2-tcti-device*
sudo systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=7 /dev/nvme0n1p3     # asks the passphrase
# /etc/crypttab gains tpm2-device=auto:
#   cryptroot UUID=<luks-uuid> none luks,discard,tpm2-device=auto
echo 'add_dracutmodules+=" tpm2-tss "' | sudo tee /etc/dracut.conf.d/91-linuxmintinstall-tpm.conf
sudo dracut -f --regenerate-all
sudo lsinitrd /boot/initrd.img-$(uname -r) | grep libtss2
```

**initramfs-tools.** Clevis, exactly like LMDE:
```bash
sudo apt-get install clevis clevis-tpm2 clevis-luks clevis-initramfs tpm2-tools
sudo clevis luks bind -d /dev/nvme0n1p3 tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}'
sudo update-initramfs -u -k all
```

Either way, it writes a fresh `~/luks-header-<host>-YYYYMMDD.img`. Copy it off the machine.

### Steps 4–11: Apps and services
| Step | Contents | Mint 27 notes |
|---|---|---|
| 4 Core + printing | plocate, git, rclone, 7zip, btop, fastfetch, Terminus, CUPS, Avahi, system-config-printer | |
| 5 Network tools | dig, mtr, nmap, tcpdump, iperf3, ethtool, netcat | |
| 6 Sync & VPN | Syncthing (user service), Tailscale, Mullvad | Tailscale from its **Ubuntu `resolute` repo**, falling back to its install.sh |
| 7 Virtualization | QEMU/KVM, libvirt, virt-manager, OVMF, swtpm, virtiofsd, Samba (disabled), gvfs-backends | writes `~/win11-hyperv-block.xml` |
| 8 Flatpak | Flatseal, Warehouse, Flatsweep, Edge, TickTick, Joplin, Trayscale, Snapshot, Zoom | LibreOffice/Thunderbird/Calculator/calendar come with Mint |
| 9 Vendor apps | Brave Origin, RealVNC Viewer (`~/Downloads/VNC-Viewer-*-Linux-x64.deb`) | |
| 10 Backup tools | restic, borg + borgmatic, Vorta, rclone, partclone, clonezilla | no Timeshift |
| 11 UFW | deny in / allow out, Warpinator, Syncthing, `tailscale0`, libvirt `virbr0`, gufw | KDE Connect 1714–1764 tcp/udp too, if `kdeconnect` is installed |

**Reboot.** The disk should unlock with no passphrase.

---

## 9. Day-to-day

### Updates
`sudo apt-get update && sudo apt-get full-upgrade`, or Update Manager. Each run takes pre/post snapshots and refreshes `/.bootbackup`. HWE kernels come along with the regular updates.

### TPM stopped unlocking
A BIOS, Secure Boot or `dbx` update changes PCR 7. Type the passphrase once, then rerun `02`, answer `y` to step 3, and choose **Re-enroll/Re-bind**. By hand:
```bash
# dracut
sudo systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs=7 /dev/nvme0n1p3
# initramfs-tools
sudo clevis luks list -d /dev/nvme0n1p3 && sudo clevis luks regen -d /dev/nvme0n1p3 -s <slot>
```

### Booting a snapshot
GRUB → snapshots submenu. It boots **read-only** with the kernels on `/boot`. `/var/log`, `/var/cache` and `/var/tmp` stay writable. If Cinnamon won't start read-only, use a TTY (Ctrl+Alt+F2). If the snapshot predates the current kernel, pick the older kernel.

### Rolling back (make a snapshot permanent)
From the running system (from the live USB, use `/target/boot/` in the `rsync` line):
```bash
sudo mount -o subvolid=5 /dev/mapper/cryptroot /mnt
sudo mv /mnt/@ /mnt/@broken
sudo btrfs subvolume snapshot /mnt/@snapshots/<N>/snapshot /mnt/@
sudo rsync -a --delete --exclude=/efi/ /mnt/@/.bootbackup/ /boot/     # matching kernels
sudo umount /mnt && sudo reboot
# after reboot: sudo update-grub; later delete @broken
```
Skip `snapper rollback` (it expects openSUSE's default-subvolume layout).

### Rescue from the live USB
```bash
sudo ./01-mint-install.sh check
sudo ./01-mint-install.sh mount && sudo arch-chroot /target
sudo umount -R /target && sudo cryptsetup close cryptroot
```

---

## 10. Troubleshooting

| Symptom | Fix |
|---|---|
| Installer doesn't see the NVMe | BIOS storage → AHCI |
| `pause` says `/target/etc` isn't there | Run it only at "Installation paused" |
| Boot drops to an emergency/initramfs shell, root not found | Live USB → `mount` → chroot → check the crypttab UUID matches `blkid /dev/nvme0n1p3`; on dracut check `/etc/dracut.conf.d/90-linuxmintinstall.conf` and `rd.luks.uuid` in `/boot/grub/grub.cfg`; rebuild (`dracut -f --regenerate-all` or `update-initramfs -u -k all`) |
| `finish` picked the wrong generator | `sudo INITRD_GEN=dracut ./01-mint-install.sh finish` (or `initramfs-tools`) |
| Still asks for the passphrase after step 3 | `mokutil --sb-state`; dracut: `sudo systemd-cryptenroll /dev/nvme0n1p3` lists `tpm2`, crypttab has `tpm2-device=auto`, `lsinitrd` shows `libtss2`; initramfs-tools: `clevis luks list`, `lsinitramfs ... \| grep clevis` |
| nouveau GSP firmware errors | `sudo apt-get install --only-upgrade linux-firmware`, reboot |
| No snapshots in GRUB | `systemctl status grub-btrfsd`, `snapper list`, `sudo update-grub` |
| `/boot` fills up | `sudo apt-get autoremove --purge` |
