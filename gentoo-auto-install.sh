#!/usr/bin/env bash
# Gentoo LiveCD automatic installer for a single dedicated 2 TB-class disk.
# WARNING: This erases the selected target disk completely.
# The script refuses disks smaller than 1.5 TB to help protect a 1 TB backup disk.

set -Eeuo pipefail
trap 'echo; echo "INSTALLATION STOPPED at line $LINENO. Review the error above."; exit 1' ERR

LOG="/root/gentoo-auto-install.log"
exec > >(tee -a "$LOG") 2>&1

die() { echo "ERROR: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Missing command: $1. Use the official Gentoo minimal or livedvd environment with internet access."; }

[[ $EUID -eq 0 ]] || die "Run this script as root."
for cmd in lsblk findmnt sgdisk parted mkfs.fat mkfs.xfs mkswap mount chroot wget tar blkid; do need "$cmd"; done

echo "============================================================"
echo " Gentoo automatic installer"
echo " Target: one dedicated disk of at least 1.5 TB"
echo " Your 1 TB backup disk must remain disconnected if possible."
echo "============================================================"
echo
echo "Detected physical disks:"
lsblk -dpno NAME,SIZE,MODEL,TYPE | awk '$4=="disk" {print}'
echo

mapfile -t CANDIDATES < <(lsblk -dpno NAME,SIZE,TYPE | awk '
$3=="disk" {
  s=$2
  if (s ~ /T$/) {sub(/T$/,"",s); if (s+0 >= 1.5) print $1}
}')
((${#CANDIDATES[@]} > 0)) || die "No disk of at least 1.5 TB detected. Nothing has been changed."

echo "Eligible target disks (1.5 TB or larger):"
printf '  %s\n' "${CANDIDATES[@]}"
echo
read -r -p "Type the EXACT disk path to install Gentoo onto (example: /dev/nvme0n1): " TARGET
[[ -b "$TARGET" ]] || die "That is not a block device."
[[ " ${CANDIDATES[*]} " == *" $TARGET "* ]] || die "Target is not in the eligible >=1.5 TB list."
[[ "$(lsblk -dnro TYPE "$TARGET")" == "disk" ]] || die "Choose the whole disk, not a partition."
SIZE_TEXT="$(lsblk -dnro SIZE "$TARGET")"
MODEL="$(lsblk -dnro MODEL "$TARGET" | xargs)"
echo
echo "SELECTED: $TARGET | $SIZE_TEXT | $MODEL"
echo "ALL partitions and data on this disk will be destroyed."
echo "The script will not select or format a disk under 1.5 TB."
read -r -p 'To confirm, type ERASE-2TB: ' CONFIRM
[[ "$CONFIRM" == "ERASE-2TB" ]] || die "Confirmation did not match. Nothing has been formatted."

# Refuse to proceed if any mounted partition on the target is mounted outside /run or /mnt.
while read -r part; do
  [[ -n "$part" ]] || continue
  mp="$(findmnt -rn -S "$part" -o TARGET || true)"
  [[ -z "$mp" ]] || die "$part is mounted at $mp. Unmount it first, then rerun."
done < <(lsblk -lnpo NAME "$TARGET" | tail -n +2)

echo
echo "Checking internet access..."
wget -q --spider --timeout=15 https://distfiles.gentoo.org/ || die "No internet access. Connect Ethernet/Wi-Fi and rerun."

# Determine partition naming for NVMe, SATA, etc.
if [[ "$TARGET" =~ [0-9]$ ]]; then
  EFI="${TARGET}p1"
  SWAP="${TARGET}p2"
  ROOT="${TARGET}p3"
else
  EFI="${TARGET}1"
  SWAP="${TARGET}2"
  ROOT="${TARGET}3"
fi

echo
echo "Partition plan:"
echo "  EFI:  1 GiB FAT32 ($EFI)"
echo "  Swap: 16 GiB ($SWAP)"
echo "  Root: remaining space, XFS ($ROOT)"
read -r -p 'Type PARTITION to create this layout: ' PART_CONFIRM
[[ "$PART_CONFIRM" == "PARTITION" ]] || die "Partitioning cancelled."

# Remove old signatures and create GPT.
sgdisk --zap-all "$TARGET"
wipefs -af "$TARGET"
parted -s "$TARGET" mklabel gpt
parted -s "$TARGET" mkpart ESP fat32 1MiB 1025MiB
parted -s "$TARGET" set 1 esp on
parted -s "$TARGET" mkpart primary linux-swap 1025MiB 17409MiB
parted -s "$TARGET" set 2 swap on
parted -s "$TARGET" mkpart primary xfs 17409MiB 100%
partprobe "$TARGET"
udevadm settle || true
sleep 2
[[ -b "$EFI" && -b "$SWAP" && -b "$ROOT" ]] || die "Expected partitions did not appear. Stop and inspect lsblk."

mkfs.fat -F 32 -n GENTOO_EFI "$EFI"
mkswap -L GENTOO_SWAP "$SWAP"
mkfs.xfs -f -L GENTOO_ROOT "$ROOT"
swapon "$SWAP"

mkdir -p /mnt/gentoo
mount "$ROOT" /mnt/gentoo
mkdir -p /mnt/gentoo/boot
mount "$EFI" /mnt/gentoo/boot

echo
echo "Downloading latest Gentoo amd64 desktop systemd stage 3..."
BASE="https://distfiles.gentoo.org/releases/amd64/autobuilds/current-stage3-amd64-desktop-systemd"
INDEX="$(wget -qO- "$BASE/" | grep -oE 'stage3-amd64-desktop-systemd-[^"]+\.tar\.xz' | sort -V | tail -n1)"
[[ -n "$INDEX" ]] || die "Could not find a stage3 archive at $BASE. Check Gentoo mirror availability."
wget -c "$BASE/$INDEX" -O /mnt/gentoo/stage3.tar.xz
tar xpf /mnt/gentoo/stage3.tar.xz --xattrs-include='*.*' --numeric-owner -C /mnt/gentoo
rm -f /mnt/gentoo/stage3.tar.xz

# Configure DNS and mounts for chroot.
cp -L /etc/resolv.conf /mnt/gentoo/etc/resolv.conf
ROOT_UUID="$(blkid -s UUID -o value "$ROOT")"
EFI_UUID="$(blkid -s UUID -o value "$EFI")"
SWAP_UUID="$(blkid -s UUID -o value "$SWAP")"
cat > /mnt/gentoo/etc/fstab <<EOF
UUID=$ROOT_UUID  /      xfs   defaults,noatime  0 1
UUID=$EFI_UUID   /boot  vfat  umask=0077        0 2
UUID=$SWAP_UUID  none   swap  sw                0 0
EOF

# Make Portage configuration.
mkdir -p /mnt/gentoo/etc/portage
cat > /mnt/gentoo/etc/portage/make.conf <<'EOF'
COMMON_FLAGS="-O2 -pipe -march=native"
CFLAGS="${COMMON_FLAGS}"
CXXFLAGS="${COMMON_FLAGS}"
MAKEOPTS="-j8"
VIDEO_CARDS="nvidia"
INPUT_DEVICES="libinput"
USE="X wayland gtk gnome gnome-keyring pipewire bluetooth vulkan opengl"
ACCEPT_LICENSE="*"
EOF

mount --types proc /proc /mnt/gentoo/proc
mount --rbind /sys /mnt/gentoo/sys
mount --make-rslave /mnt/gentoo/sys
mount --rbind /dev /mnt/gentoo/dev
mount --make-rslave /mnt/gentoo/dev
mount --bind /run /mnt/gentoo/run

cat > /mnt/gentoo/root/inside-gentoo.sh <<'CHROOT'
#!/usr/bin/env bash
set -Eeuo pipefail
source /etc/profile
export PS1="(gentoo-installer) ${PS1:-\\u@\\h:\\w\\$ }"

# Repository and profile setup.
mkdir -p /etc/portage/repos.conf
if [[ ! -f /etc/portage/repos.conf/gentoo.conf ]]; then
cat > /etc/portage/repos.conf/gentoo.conf <<'EOF'
[DEFAULT]
main-repo = gentoo

[gentoo]
location = /var/db/repos/gentoo
sync-type = webrsync
sync-uri = https://github.com/gentoo/gentoo
auto-sync = yes
EOF
fi

emerge-webrsync
eselect profile list
PROFILE_NUM="$(eselect profile list | awk 'tolower($0) ~ /desktop.*gnome.*systemd|gnome.*systemd/ {gsub(/[][]/,"",$1); print $1; exit}')"
if [[ -n "$PROFILE_NUM" ]]; then
  echo "Selecting GNOME/systemd profile number $PROFILE_NUM"
  eselect profile set "$PROFILE_NUM"
else
  echo "No GNOME + systemd profile was automatically identified."
  echo "Choose the GNOME/systemd profile number from the list above."
  read -r -p "Profile number: " PROFILE_NUM
  [[ "$PROFILE_NUM" =~ ^[0-9]+$ ]] || { echo "Invalid profile number"; exit 1; }
  eselect profile set "$PROFILE_NUM"
fi

# Basic system identity, locale and time.
echo "gentoo-pc" > /etc/hostname
ln -sf /usr/share/zoneinfo/Europe/Dublin /etc/localtime
sed -i 's/^#\(en_IE.UTF-8 UTF-8\)/\1/' /etc/locale.gen || true
grep -q '^en_IE.UTF-8 UTF-8' /etc/locale.gen || echo 'en_IE.UTF-8 UTF-8' >> /etc/locale.gen
grep -q '^en_GB.UTF-8 UTF-8' /etc/locale.gen || echo 'en_GB.UTF-8 UTF-8' >> /etc/locale.gen
locale-gen
eselect locale set en_IE.utf8 || true
env-update
source /etc/profile

# Set passwords interactively.
echo
echo "Set the root password:"
passwd
read -r -p "Enter your new regular username (lowercase, e.g. charlotte): " NEWUSER
[[ "$NEWUSER" =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "Invalid username"; exit 1; }
useradd -m -G wheel,audio,video,usb,plugdev -s /bin/zsh "$NEWUSER"
echo "Set password for $NEWUSER:"
passwd "$NEWUSER"

# Install and configure core system, GNOME, boot, networking and graphics.
emerge --sync
emerge --ask=n --verbose --update --deep --newuse @world
emerge --ask=n app-admin/sudo app-portage/gentoolkit sys-apps/usbutils \
  sys-kernel/gentoo-kernel-bin sys-kernel/dracut sys-boot/grub \
  sys-apps/systemd sys-apps/dbus net-misc/networkmanager \
  gnome-base/gnome gnome-base/gdm x11-drivers/nvidia-drivers \
  x11-terms/gnome-terminal app-misc/ca-certificates \
  www-client/firefox app-shells/zsh app-shells/starship

# sudo for wheel group.
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

# Generate initramfs for the installed binary kernel.
KVER="$(basename "$(find /lib/modules -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n1)")"
[[ -n "$KVER" ]] || { echo "Could not find installed kernel modules"; exit 1; }
dracut --force --hostonly "/boot/initramfs-${KVER}.img" "$KVER"

# Enable services.
systemctl enable NetworkManager
systemctl enable gdm
systemctl enable systemd-timesyncd

# GRUB UEFI installation.
grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=Gentoo --recheck
grub-mkconfig -o /boot/grub/grub.cfg

# Zsh and Starship defaults.
chsh -s /bin/zsh "$NEWUSER"
cat > "/home/$NEWUSER/.zshrc" <<'EOF'
eval "$(starship init zsh)"
EOF
chown "$NEWUSER:$NEWUSER" "/home/$NEWUSER/.zshrc"

echo
echo "Gentoo installation inside chroot is complete."
CHROOT
chmod +x /mnt/gentoo/root/inside-gentoo.sh

echo
echo "Entering Gentoo to finish installation."
chroot /mnt/gentoo /bin/bash /root/inside-gentoo.sh

echo
echo "============================================================"
echo " Gentoo installation steps completed."
echo "============================================================"
echo "Review the log at: $LOG"
echo "Unmounting filesystems..."
swapoff "$SWAP" || true
umount -R /mnt/gentoo
echo
read -r -p "Reboot now? Type REBOOT to restart: " REBOOT_CONFIRM
if [[ "$REBOOT_CONFIRM" == "REBOOT" ]]; then
  reboot
else
  echo "Not rebooted. You can reboot manually when ready."
fi
