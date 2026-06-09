#!/bin/bash
###############################################################################
#  Artix Linux Installer — Framework Laptop & System76 (auto-detected)
#  ──────────────────────────────────────────────────────────────────
#  Supported machines (auto-detected via DMI):
#    • Framework Laptop (AMD or Intel)
#    • System76 laptops, incl. Darter Pro darp5 (Intel)
#    • Generic fallback (microcode/GPU chosen from CPU vendor)
#
#  Features:
#    • OpenRC init system
#    • Full-disk LUKS2 encryption (including /boot; ESP unencrypted)
#    • Optional Secure Boot via sbctl (own keys, no shim)
#    • Plymouth boot splash
#    • Btrfs + Snapper + snap-pac (auto snapshots on pacman transactions)
#    • grub-btrfs (boot into snapshots from GRUB)
#    • XLibre display server
#    • Optional Workman keyboard layout (initramfs + console + Xorg)
#      GRUB LUKS prompt stays QWERTY (UEFI laptops have no AT keyboard)
#    • Auto-login on tty1 (no display manager), zsh default shell
#    • Optional user config tarball extraction
#
#  References:
#    https://wiki.artixlinux.org/Main/Installation
#    https://wiki.artixlinux.org/Main/InstallationWithFullDiskEncryption
#    https://wiki.archlinux.org/title/GRUB
#    https://wiki.archlinux.org/title/Dm-crypt/Encrypting_an_entire_system
#    https://wiki.archlinux.org/title/Unified_Extensible_Firmware_Interface/Secure_Boot
#    https://wiki.archlinux.org/title/Snapper
#    https://wiki.archlinux.org/title/Plymouth
#    https://wiki.archlinux.org/title/Framework_Laptop_16
#    https://wiki.artixlinux.org/Site/XlibreOnArtix
#    https://github.com/workman-layout/Workman
#
#  IMPORTANT:
#    • Boot the Artix OpenRC base ISO in UEFI mode.
#    • If you choose Secure Boot: put firmware in "Setup Mode" BEFORE running
#      (and re-enter Setup Mode on re-runs if sbctl already enrolled keys).
#    • This script WILL DESTROY all data on the target disk.
#    • Run as root from the live ISO. Requires internet.
#    • Safe to re-run: cleans up leftover mounts/LUKS from previous attempts.
#
#  Usage:
#    chmod +x install-artix.sh
#    ./install-artix.sh
###############################################################################

set -euo pipefail
trap 'echo "ERROR on line $LINENO. Aborting."; exit 1' ERR

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
section() { echo -e "\n${CYAN}${BOLD}══════════════════════════════════════════${NC}"; echo -e "${CYAN}${BOLD}  $*${NC}"; echo -e "${CYAN}${BOLD}══════════════════════════════════════════${NC}\n"; }

[[ $EUID -ne 0 ]] && error "This script must be run as root."
[[ ! -d /sys/firmware/efi ]] && error "Not booted in UEFI mode."

section "Artix Linux Installer – Framework / System76"

pacman -Sy --noconfirm gdisk
pacman -U --noconfirm "https://archive.artixlinux.org/packages/p/parted/parted-3.4-2-x86_64.pkg.tar.zst"

# ─── Cleanup from previous runs ─────────────────────────────────────────────
info "Checking for leftovers from a previous run..."
if mountpoint -q /mnt 2>/dev/null || mount | grep -q " on /mnt"; then
    warn "Found mounts under /mnt – unmounting..."
    swapoff /mnt/swap/swapfile 2>/dev/null || true
    umount -R /mnt 2>/dev/null || true; sleep 1
fi
if [[ -e /dev/mapper/cryptroot ]]; then
    warn "Found open LUKS container 'cryptroot' – closing..."
    cryptsetup close cryptroot 2>/dev/null || true; sleep 1
fi
info "Cleanup complete."

# ─── Gather user input ──────────────────────────────────────────────────────
echo -e "${BOLD}Available block devices:${NC}"
lsblk -d -o NAME,SIZE,MODEL | grep -v "loop\|sr\|ram"
echo ""

read -rp "Target disk (e.g. nvme0n1): " DISK_NAME
DISK="/dev/${DISK_NAME}"
[[ ! -b "$DISK" ]] && error "Device $DISK does not exist."

read -rp "Hostname [artix]: " HOSTNAME
HOSTNAME=${HOSTNAME:-artix}

read -rp "Username: " USERNAME
[[ -z "$USERNAME" ]] && error "Username cannot be empty."

# User password (with retry)
while true; do
    read -srp "Password for ${USERNAME}: " USER_PASSWORD; echo
    [[ -z "$USER_PASSWORD" ]] && { warn "Password cannot be empty."; continue; }
    read -srp "Confirm password for ${USERNAME}: " USER_PASSWORD2; echo
    [[ "$USER_PASSWORD" == "$USER_PASSWORD2" ]] && break
    warn "Passwords do not match. Please try again."
done

# Root password (separate, with retry)
while true; do
    read -srp "Root password: " ROOT_PASSWORD; echo
    [[ -z "$ROOT_PASSWORD" ]] && { warn "Password cannot be empty."; continue; }
    read -srp "Confirm root password: " ROOT_PASSWORD2; echo
    [[ "$ROOT_PASSWORD" == "$ROOT_PASSWORD2" ]] && break
    warn "Passwords do not match. Please try again."
done

# LUKS passphrase (with retry)
while true; do
    read -srp "LUKS encryption passphrase: " LUKS_PASS; echo
    [[ -z "$LUKS_PASS" ]] && { warn "Passphrase cannot be empty."; continue; }
    read -srp "Confirm LUKS passphrase: " LUKS_PASS2; echo
    [[ "$LUKS_PASS" == "$LUKS_PASS2" ]] && break
    warn "Passphrases do not match. Please try again."
done

read -rp "Timezone [America/Chicago]: " TIMEZONE
TIMEZONE=${TIMEZONE:-America/Chicago}

read -rp "Locale [en_US.UTF-8]: " LOCALE
LOCALE=${LOCALE:-en_US.UTF-8}

# ─── Workman keyboard layout (optional) ─────────────────────────────────────
USE_WORKMAN="n"
read -rp "Use Workman keyboard layout? [y/N]: " USE_WORKMAN
USE_WORKMAN="${USE_WORKMAN,,}" # lowercase

# ─── Secure Boot (optional) ──────────────────────────────────────────────────
USE_SECUREBOOT="n"
read -rp "Set up Secure Boot with sbctl? (requires firmware in Setup Mode) [y/N]: " USE_SECUREBOOT
USE_SECUREBOOT="${USE_SECUREBOOT,,}"

# ─── Hardware Detection ──────────────────────────────────────────────────────
# Detect the machine via DMI so we install the right microcode, GPU drivers,
# kernel modules, and vendor-specific support packages.
section "Detecting Hardware"

SYS_VENDOR="$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || echo unknown)"
PRODUCT_NAME="$(cat /sys/class/dmi/id/product_name 2>/dev/null || echo unknown)"
PRODUCT_VERSION="$(cat /sys/class/dmi/id/product_version 2>/dev/null || echo unknown)"
PRODUCT_SKU="$(cat /sys/class/dmi/id/product_sku 2>/dev/null || echo unknown)"

info "Vendor:  ${SYS_VENDOR}"
info "Product: ${PRODUCT_NAME} (${PRODUCT_VERSION})"

# Defaults (generic Intel fallback)
MACHINE="generic"
CPU_VENDOR="$(grep -m1 vendor_id /proc/cpuinfo | awk '{print $3}')"

case "${SYS_VENDOR}" in
    *Framework*)
        MACHINE="framework"
        info "Detected: Framework laptop"
        ;;
    *System76*|*system76*)
        MACHINE="system76"
        info "Detected: System76 laptop (${PRODUCT_VERSION})"
        ;;
    *)
        warn "Unknown vendor. Using generic config based on CPU vendor."
        ;;
esac

# Determine CPU microcode and GPU stack from the actual CPU vendor.
# (More robust than guessing from the model name.)
if [[ "${CPU_VENDOR}" == "AuthenticAMD" ]]; then
    UCODE="amd-ucode"
    GPU_MODULE="amdgpu"
    GPU_PACKAGES="mesa vulkan-radeon libva-mesa-driver"
    XLIBRE_VIDEO="xlibre-video-amdgpu"
    info "CPU: AMD — using amd-ucode + amdgpu/radeon stack."
else
    # Intel (GenuineIntel) or unknown → Intel stack
    UCODE="intel-ucode"
    GPU_MODULE="i915"
    GPU_PACKAGES="mesa vulkan-intel intel-media-driver"
    # Intel uses the built-in modesetting driver; no separate xlibre video pkg.
    XLIBRE_VIDEO=""
    info "CPU: Intel — using intel-ucode + i915/modesetting stack."
fi

# Partition naming
if [[ "$DISK" == *"nvme"* ]] || [[ "$DISK" == *"mmcblk"* ]]; then
    PART1="${DISK}p1"; PART2="${DISK}p2"
else
    PART1="${DISK}1"; PART2="${DISK}2"
fi

CRYPT_NAME="cryptroot"
CRYPT_DEV="/dev/mapper/${CRYPT_NAME}"
BTRFS_OPTS="noatime,ssd,compress=zstd,space_cache=v2,discard=async"

echo ""
warn "This will DESTROY all data on ${DISK}!"
read -rp "Type 'YES' to continue: " CONFIRM
[[ "$CONFIRM" != "YES" ]] && error "Aborted by user."

###############################################################################
# PHASE 1: Partitioning & Encryption
###############################################################################
section "Phase 1: Partitioning & Encryption"

info "Wiping partition table..."
sgdisk --zap-all "$DISK"
sgdisk -n 1:0:+512M -t 1:EF00 -c 1:"EFI" "$DISK"
sgdisk -n 2:0:0     -t 2:8309 -c 2:"LUKS" "$DISK"
partprobe "$DISK"; sleep 2

info "Formatting EFI partition..."
mkfs.fat -F32 "$PART1"

info "Setting up LUKS2 encryption..."
echo -n "$LUKS_PASS" | cryptsetup luksFormat \
    --type luks2 --cipher aes-xts-plain64 --key-size 512 \
    --hash sha512 --pbkdf pbkdf2 --label CRYPTROOT --batch-mode "$PART2" -

info "Opening LUKS container..."
echo -n "$LUKS_PASS" | cryptsetup luksOpen "$PART2" "$CRYPT_NAME" -

###############################################################################
# PHASE 2: Btrfs
###############################################################################
section "Phase 2: Btrfs Filesystem & Subvolumes"

mkfs.btrfs -f -L ARTIX "$CRYPT_DEV"
mount "$CRYPT_DEV" /mnt

btrfs subvolume create /mnt/@
btrfs subvolume create /mnt/@home
btrfs subvolume create /mnt/@snapshots
btrfs subvolume create /mnt/@var_log
btrfs subvolume create /mnt/@var_cache
btrfs subvolume create /mnt/@var_tmp
btrfs subvolume create /mnt/@swap
umount /mnt

mount -o "${BTRFS_OPTS},subvol=@" "$CRYPT_DEV" /mnt
mkdir -p /mnt/{home,.snapshots,var/log,var/cache,var/tmp,swap,boot,boot/efi}
mount -o "${BTRFS_OPTS},subvol=@home"      "$CRYPT_DEV" /mnt/home
mount -o "${BTRFS_OPTS},subvol=@snapshots"  "$CRYPT_DEV" /mnt/.snapshots
mount -o "${BTRFS_OPTS},subvol=@var_log"    "$CRYPT_DEV" /mnt/var/log
mount -o "${BTRFS_OPTS},subvol=@var_cache"  "$CRYPT_DEV" /mnt/var/cache
mount -o "${BTRFS_OPTS},subvol=@var_tmp"    "$CRYPT_DEV" /mnt/var/tmp
mount -o noatime,subvol=@swap               "$CRYPT_DEV" /mnt/swap
mount "$PART1" /mnt/boot/efi

###############################################################################
# PHASE 3: Base System
###############################################################################
section "Phase 3: Installing Base System"

basestrap /mnt \
    base base-devel openrc elogind-openrc \
    linux linux-headers linux-firmware ${UCODE} \
    btrfs-progs cryptsetup cryptsetup-openrc device-mapper-openrc \
    grub efibootmgr \
    networkmanager networkmanager-openrc \
    openssh openssh-openrc \
    vim nano sudo git wget curl zsh

fstabgen -U /mnt >> /mnt/etc/fstab
sed -i 's/,subvolid=[0-9]*//' /mnt/etc/fstab
cat /mnt/etc/fstab

# ─── Copy userconfig tarball if it exists ────────────────────────────────────
# Place userconfig.tar next to this script (or in the current directory).
# It will be extracted into /home/$USERNAME/ after user creation.
TARBALL=""
for candidate in "$(dirname "$0")/userconfig.tar" "./userconfig.tar"; do
    if [[ -f "$candidate" ]]; then
        TARBALL="$(realpath "$candidate")"
        info "Found user config tarball: ${TARBALL}"
        cp "$TARBALL" /mnt/root/userconfig.tar
        break
    fi
done
if [[ -z "$TARBALL" ]]; then
    info "No userconfig.tar found – skipping user config extraction."
fi

###############################################################################
# PHASE 4: Chroot Configuration
###############################################################################
section "Phase 4: Chroot Configuration"

cat > /mnt/install-chroot.sh << 'CHROOT_SCRIPT_HEADER'
#!/bin/bash
set -euo pipefail
CHROOT_SCRIPT_HEADER

cat >> /mnt/install-chroot.sh << CHROOT_VARS
HOSTNAME="${HOSTNAME}"
USERNAME="${USERNAME}"
USER_PASSWORD="${USER_PASSWORD}"
ROOT_PASSWORD="${ROOT_PASSWORD}"
LUKS_PASS="${LUKS_PASS}"
TIMEZONE="${TIMEZONE}"
LOCALE="${LOCALE}"
USE_WORKMAN="${USE_WORKMAN}"
USE_SECUREBOOT="${USE_SECUREBOOT}"
MACHINE="${MACHINE}"
UCODE="${UCODE}"
GPU_MODULE="${GPU_MODULE}"
GPU_PACKAGES="${GPU_PACKAGES}"
XLIBRE_VIDEO="${XLIBRE_VIDEO}"
CRYPT_NAME="${CRYPT_NAME}"
CRYPT_DEV="${CRYPT_DEV}"
PART2="${PART2}"
PART1="${PART1}"
BTRFS_OPTS="${BTRFS_OPTS}"
HAS_TARBALL="${TARBALL:+yes}"
CHROOT_VARS

cat >> /mnt/install-chroot.sh << 'CHROOT_BODY'

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }

# ─── Timezone & Locale ──────────────────────────────────────────────────────
info "Setting timezone to ${TIMEZONE}..."
ln -sf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
hwclock --systohc

sed -i "s/^#${LOCALE}/${LOCALE}/" /etc/locale.gen
locale-gen
echo "LANG=${LOCALE}" > /etc/locale.conf

# ─── Keyboard Layout ────────────────────────────────────────────────────────
if [[ "$USE_WORKMAN" == "y" ]]; then
    info "Installing Workman keyboard layout..."

    # Install to the STANDARD kbd keymaps tree so loadkeys can find it
    # AND resolve its include directives (e.g. "include linux-with-alt-and-altgr").
    # Putting it in /usr/local/ breaks include resolution in the initramfs.
    WORKMAN_DIR="/usr/share/kbd/keymaps/i386/workman"
    mkdir -p "${WORKMAN_DIR}"
    curl -sSfL \
        "https://raw.githubusercontent.com/workman-layout/Workman/master/linux_console/workman.iso15.kmap" \
        -o "${WORKMAN_DIR}/workman.map" || true

    if [[ -s "${WORKMAN_DIR}/workman.map" ]]; then
        info "Workman keymap downloaded successfully."

        # IMPORTANT: Workman applies to the initramfs LUKS prompt (via mkinitcpio
        # keymap hook) and the tty console (via OpenRC keymaps service) and Xorg.
        #
        # However, the GRUB LUKS passphrase prompt is ALWAYS QWERTY on these
        # UEFI laptops. GRUB EFI uses the UEFI Simple Text Input Protocol,
        # which delivers keycodes as QWERTY. The at_keyboard module (which
        # supports custom keymaps) requires an i8042 AT keyboard controller
        # that these laptops do not have.
        #
        # Since a keyfile is embedded in the initramfs, the initramfs never
        # asks for the passphrase — only GRUB does. So your LUKS passphrase
        # will be typed in QWERTY at the GRUB prompt. Choose a passphrase
        # accordingly (numbers + punctuation are the same in both layouts).
        warn "NOTE: GRUB LUKS passphrase prompt is ALWAYS QWERTY (hardware limit)."
        warn "The keyfile handles the initramfs unlock automatically."
        warn "Use a LUKS passphrase with chars identical in QWERTY & Workman"
        warn "(numbers, punctuation). Letters differ between the layouts."

        # 1. OpenRC console keymap — sets layout on tty after boot.
        #    OpenRC reads /etc/conf.d/keymaps, NOT vconsole.conf.
        sed -i 's|^keymap=.*|keymap="workman"|' /etc/conf.d/keymaps

        # 2. vconsole.conf — read by mkinitcpio's keymap hook.
        #    Just the name "workman" works because the file is in the
        #    standard search tree now.
        echo "KEYMAP=workman" > /etc/vconsole.conf

        # 3. Xorg/XLibre — Workman is a variant of the "us" layout in xkb
        mkdir -p /etc/X11/xorg.conf.d
        cat > /etc/X11/xorg.conf.d/00-keyboard.conf << 'XKBCONF'
Section "InputClass"
    Identifier "system-keyboard"
    MatchIsKeyboard "on"
    Option "XkbLayout"  "us"
    Option "XkbVariant" "workman"
EndSection
XKBCONF
    else
        warn "Failed to download Workman keymap. Using default US layout."
        USE_WORKMAN="n"
    fi
else
    echo "KEYMAP=us" > /etc/vconsole.conf
fi

# ─── Hostname & Hosts ───────────────────────────────────────────────────────
echo "${HOSTNAME}" > /etc/hostname
cat > /etc/hosts << EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${HOSTNAME}.localdomain ${HOSTNAME}
EOF

# ─── Users ───────────────────────────────────────────────────────────────────
info "Creating users..."
echo "root:${ROOT_PASSWORD}" | chpasswd

# Create a group matching the username (standard Linux practice for user privacy)
groupadd "${USERNAME}"
useradd -m -g "${USERNAME}" -G wheel,video,audio,input,storage,power -s /usr/bin/zsh "${USERNAME}"
echo "${USERNAME}:${USER_PASSWORD}" | chpasswd

# Sudo for the wheel group. TEMPORARILY passwordless for the unattended
# build/AUR phase below — paru calls `sudo pacman` internally for every AUR
# package, which would otherwise prompt for a password each time. This single
# wheel rule (rather than a separate drop-in) avoids sudoers ordering issues:
# files in /etc/sudoers.d are parsed in lexical order and the LAST matching
# rule wins, so a separate "00-nopasswd" file would be overridden by "wheel".
# The rule is restored to password-required at the END of the chroot.
echo "%wheel ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/wheel
chmod 440 /etc/sudoers.d/wheel

# ─── Extract user config tarball ─────────────────────────────────────────────
if [[ "${HAS_TARBALL}" == "yes" && -f /root/userconfig.tar ]]; then
    info "Extracting userconfig.tar into /home/${USERNAME}/..."
    tar xf /root/userconfig.tar -C "/home/${USERNAME}/"
    rm -f /root/userconfig.tar
    info "User config tarball extracted."
fi

# Ensure home directory ownership is correct (user:user_group)
chown -R "${USERNAME}:${USERNAME}" "/home/${USERNAME}/"

# ─── Enable Repositories ─────────────────────────────────────────────────────
# Repo order matters on Artix: ALL Artix repos (incl. [lib32]) must come ABOVE
# the Arch repos. Artix's [lib32] provides 32-bit libs built against Artix base
# packages; Arch's [multilib] provides things Artix doesn't rebuild (e.g. steam).
# Mixing Arch [multilib] WITHOUT Artix [lib32] breaks dependency resolution
# (lib32-expat wants Arch's expat version, which Artix doesn't have).
info "Enabling Artix lib32 + Arch repositories..."
pacman -Sy --noconfirm artix-archlinux-support

# 1. Enable Artix [lib32] (uncomment the existing block in the Artix section).
#    Match EXACTLY "#[lib32]" so we don't touch "#[lib32-gremlins]".
sed -i '/^#\[lib32\]$/{s/^#//; n; s/^#//}' /etc/pacman.conf
# Fallback: if [lib32] still isn't active, insert it before the first Arch repo
# (or at end of file if Arch repos not added yet).
if ! grep -q '^\[lib32\]' /etc/pacman.conf; then
    cat >> /etc/pacman.conf << 'ARTIXLIB32'

[lib32]
Include = /etc/pacman.d/mirrorlist
ARTIXLIB32
fi

# 2. Enable Arch [extra] and [multilib] (these use the Arch mirrorlist).
if ! grep -q "\[extra\]" /etc/pacman.conf; then
    cat >> /etc/pacman.conf << 'ARCHREPOS'

[extra]
Include = /etc/pacman.d/mirrorlist-arch

[multilib]
Include = /etc/pacman.d/mirrorlist-arch

ARCHREPOS
fi

info "Enabling XLibre repository..."
if ! grep -q "\[xlibre\]" /etc/pacman.conf; then
    curl -sS https://x11libre.net/repo/arch_based/x86_64/0x73580DE2EDDFA6D6.gpg \
        | pacman-key --add -
    pacman-key --lsign-key 73580DE2EDDFA6D6
    sed -i '/^\[extra\]/i \[xlibre\]\nServer = https:\/\/x11libre.net\/repo\/arch_based\/$arch\/\n' \
        /etc/pacman.conf
fi

pacman -Sy

# ─── Install Additional Packages ────────────────────────────────────────────
info "Installing additional packages..."

pacman -S --noconfirm \
    ${GPU_PACKAGES} \
    fprintd acpid acpid-openrc lm_sensors

# snapper and grub-btrfs now; snap-pac is installed LAST (after all packages)
# so its pre/post hooks don't fire during the chroot installs (where snapper
# can't reach D-Bus and would spam "fatal library error" on every transaction).
pacman -S --noconfirm snapper grub-btrfs

pacman -S --noconfirm \
    pipewire pipewire-openrc \
    pipewire-pulse pipewire-jack pipewire-alsa \
    wireplumber wireplumber-openrc \
    sof-firmware alsa-utils

pacman -S --noconfirm iwd bluez bluez-utils bluez-openrc nfs-utils

pacman -S --noconfirm plymouth

pacman -S --noconfirm \
    xlibre-xserver xlibre-xserver-common xlibre-xserver-devel \
    xlibre-input-libinput xlibre-input-evdev \
    xlibre-video-vesa xlibre-video-fbdev \
    xorg-xinit xorg-xrandr xorg-xset xorg-xsetroot xorg-xprop xorg-xdpyinfo

# GPU-specific Xorg driver. AMD uses xlibre-video-amdgpu; Intel uses the
# built-in modesetting driver (no separate package needed).
if [[ -n "${XLIBRE_VIDEO}" ]]; then
    pacman -S --noconfirm ${XLIBRE_VIDEO}
fi

pacman -S --noconfirm \
    man-db man-pages texinfo dosfstools mtools \
    htop bash-completion terminus-font \
    zsh zsh-completions

pacman -S --noconfirm \
    polybar bspwm sxhkd qutebrowser unclutter xcompmgr network-manager-applet redshift evince dmenu arandr firefox btop zathura xwallpaper libnotify dunst sxiv libid3tag mpv yt-dlp gimp inkscape neovim tree pass qrencode pass-otp xdotool ffmpeg curl xclip wmctrl gawk brightnessctl pulsemixer pavucontrol maim scrot i3lock imagemagick xorg-xprop xorg-xwininfo openbsd-netcat nmap tesseract xorg-xbacklight cpupower pasystray python-tldextract zsh-syntax-highlighting net-tools stow

# ─── Additional Packages (from user package list) ───────────────────────────
info "Installing additional user packages..."

# Document viewers & editors
pacman -S --noconfirm \
    zathura-djvu zathura-pdf-mupdf zathura-ps zathura-cb \
    libreoffice-fresh pandoc

# Media & codecs
pacman -S --noconfirm \
    gst-plugins-base gst-plugins-good gst-plugins-bad gst-plugins-ugly \
    audacity rawtherapee

# Development tools
pacman -S --noconfirm \
    go python-pynvim graphviz lilypond source-highlight w3m \
    python-pyqt5 python-opengl \
    qt5-base qt5-multimedia qt5-tools qt5-svg qt5-xmlpatterns \
    qt5-declarative qt5-serialport qt5-x11extras qt5-speech \
    opencv vtk boost boost-libs \
    ctags screen tmux xorg-xev
# NOTE: qt5-sensors and pcl are AUR-only — installed later via paru.
# NOTE: python-pyqt5-webengine and qtwebkit need qt5-webengine + qt5-webchannel,
#       which Arch REMOVED from the repos (Qt5 deprecation). They're now AUR-only
#       and build qt5-webengine from source (very heavy). See HEAVY_AUR below.

# Typesetting
pacman -S --noconfirm \
    texlive-xetex texlive-binextra tex-gyre-fonts

# Networking & VPN
pacman -S --noconfirm \
    wireguard-tools wireguard-openrc openresolv \
    networkmanager-openvpn strongswan \
    dnsmasq iproute2
# NOTE: bridge-utils was removed from the Arch repos. Its functionality is now
#       in iproute2 (the `bridge` command + `ip link ... type bridge`).

# Communication
pacman -S --noconfirm \
    mumble signal-desktop discord

# Virtualization (qemu + libvirt + virt-manager)
pacman -S --noconfirm \
    qemu-full qemu-block-gluster qemu-block-iscsi \
    libvirt libvirt-openrc virt-manager \
    samba dmidecode edk2-ovmf swtpm

# Security & forensics
pacman -S --noconfirm \
    hashcat radare2 binwalk sleuthkit \
    python-capstone python-matplotlib python-pyqtgraph \
    python-numba python-gnupg

# Compression & archives
pacman -S --noconfirm \
    zip unzip p7zip squashfs-tools unrar cabextract \
    mtd-utils lbzip2

# System utilities
pacman -S --noconfirm \
    nvtop mesa-utils fastfetch gptfdisk ntfs-3g exfatprogs

# 3D / creative
pacman -S --noconfirm blender

# Printing (CUPS)
pacman -S --noconfirm \
    cups cups-browsed cups-openrc colord \
    dosbox libgphoto2 wine-gecko

# Gaming (requires multilib). Explicitly install the matching lib32 GPU driver
# so the lib32-opengl-driver dependency doesn't default to an nvidia provider
# under --noconfirm. lib32-mesa satisfies lib32-opengl-driver for AMD & Intel.
if [[ "${GPU_MODULE}" == "amdgpu" ]]; then
    LIB32_GPU="lib32-mesa lib32-vulkan-radeon"
else
    LIB32_GPU="lib32-mesa lib32-vulkan-intel"
fi
pacman -S --noconfirm ${LIB32_GPU} steam

# Mobile device support
pacman -S --noconfirm libimobiledevice usbmuxd

# Torrenting
pacman -S --noconfirm deluge deluge-gtk

# Fonts
pacman -S --noconfirm ttf-hack

# HAM radio
pacman -S --noconfirm hamlib

# Ollama (AI)
pacman -S --noconfirm ollama

# Add user to libvirt group for virt-manager access
usermod -aG libvirt "${USERNAME}"

# ─── Install paru (AUR helper) ──────────────────────────────────────────────
# Installed EARLY (right after the repo packages) so it's available for both
# the System76 vendor packages (hardware tweaks) and the AUR section below.
# Runs as the user; the temporary NOPASSWD wheel rule keeps makepkg -si unattended.
info "Installing paru AUR helper..."
sudo -u "${USERNAME}" bash << 'PARUINSTALL'
set -e
cd /tmp
rm -rf paru-git
git clone https://aur.archlinux.org/paru-git.git
cd paru-git
makepkg -si --noconfirm
cd /tmp
rm -rf paru-git
PARUINSTALL

if command -v paru &>/dev/null; then
    info "paru installed successfully."
else
    warn "paru installation failed. Install manually after reboot."
fi

# ─── LUKS Keyfile ───────────────────────────────────────────────────────────
info "Creating LUKS keyfile..."
mkdir -p /etc/cryptsetup-keys.d
dd bs=512 count=4 if=/dev/random of=/etc/cryptsetup-keys.d/cryptroot.key iflag=fullblock
chmod 000 /etc/cryptsetup-keys.d/cryptroot.key
echo -n "${LUKS_PASS}" | cryptsetup luksAddKey "${PART2}" \
    /etc/cryptsetup-keys.d/cryptroot.key -

# ─── Swapfile for Hibernate ──────────────────────────────────────────────────
info "Creating swapfile for suspend-then-hibernate..."
# Btrfs swapfiles must live in their own subvolume with no COW.
# @swap was created in Phase 2 and mounted at /swap.
RAM_KB=$(grep MemTotal /proc/meminfo | awk '{print $2}')
SWAP_MB=$(( RAM_KB / 1024 ))
info "Detected ${SWAP_MB}MB RAM — creating matching swapfile..."

# Use btrfs filesystem mkswapfile if available (kernel 6.1+), else manual method
if btrfs filesystem mkswapfile --size "${SWAP_MB}M" /swap/swapfile 2>/dev/null; then
    info "Swapfile created with btrfs mkswapfile."
else
    truncate -s 0 /swap/swapfile
    chattr +C /swap/swapfile
    fallocate -l "${SWAP_MB}M" /swap/swapfile
    chmod 600 /swap/swapfile
    mkswap /swap/swapfile
    info "Swapfile created manually."
fi
swapon /swap/swapfile

# Get resume offset for the kernel (needed for hibernation on btrfs)
RESUME_OFFSET=$(filefrag -v /swap/swapfile | awk '$1=="0:" {print substr($4, 1, length($4)-2)}')
info "Swap resume_offset=${RESUME_OFFSET}"

# ─── mkinitcpio ──────────────────────────────────────────────────────────────
info "Configuring mkinitcpio..."
sed -i "s/^MODULES=.*/MODULES=(${GPU_MODULE} btrfs)/" /etc/mkinitcpio.conf

# Keymap is in /usr/share/kbd/keymaps/ (standard tree), so the keymap
# hook finds it automatically. No need to add it to FILES.
sed -i 's|^FILES=.*|FILES=(/etc/cryptsetup-keys.d/cryptroot.key)|' \
    /etc/mkinitcpio.conf

# keyboard+keymap BEFORE encrypt; resume AFTER encrypt (for hibernate)
sed -i 's/^HOOKS=.*/HOOKS=(base udev autodetect microcode modconf kms keyboard keymap consolefont plymouth block encrypt resume filesystems fsck)/' \
    /etc/mkinitcpio.conf

# ─── GRUB ────────────────────────────────────────────────────────────────────
info "Configuring GRUB..."
CRYPT_UUID=$(blkid -s UUID -o value "${PART2}")

cat > /etc/default/grub << GRUBCONF
GRUB_DEFAULT=0
GRUB_TIMEOUT=5
GRUB_TIMEOUT_STYLE=menu
GRUB_DISTRIBUTOR="Artix"
GRUB_CMDLINE_LINUX_DEFAULT="cryptdevice=UUID=${CRYPT_UUID}:${CRYPT_NAME}:allow-discards cryptkey=rootfs:/etc/cryptsetup-keys.d/cryptroot.key root=${CRYPT_DEV} rootflags=subvol=@ resume=${CRYPT_DEV} resume_offset=${RESUME_OFFSET} quiet splash"
GRUB_CMDLINE_LINUX=""
GRUB_ENABLE_CRYPTODISK=y
# NOTE: Do NOT set GRUB_TERMINAL_INPUT="at_keyboard" on these laptops.
# They have no i8042 AT keyboard controller — the keyboard is USB/HID
# handled by UEFI firmware. at_keyboard makes GRUB deaf to all keypresses.
# GRUB will use QWERTY via the UEFI console protocol.
GRUB_GFXMODE=auto,2560x1600x32,1920x1200x32,1920x1080x32
GRUB_GFXPAYLOAD_LINUX=keep
GRUB_DISABLE_OS_PROBER=true
GRUBCONF

# ─── Install GRUB ───────────────────────────────────────────────────────────
# NOTE: at_keyboard and keylayouts modules are intentionally OMITTED.
# These laptops have no i8042 AT keyboard controller. Including at_keyboard
# makes GRUB completely unresponsive to keyboard input. The GRUB LUKS
# passphrase prompt will always use QWERTY. The initramfs + tty use Workman.
info "Installing GRUB..."
GRUB_MODULES="normal test efi_gop efi_uga search echo linux all_video"
GRUB_MODULES+=" gfxmenu gfxterm_background gfxterm"
GRUB_MODULES+=" loadenv configfile tpm"
GRUB_MODULES+=" luks2 cryptodisk gcry_rijndael gcry_sha512 pbkdf2"
GRUB_MODULES+=" btrfs part_gpt fat"

grub-install --target=x86_64-efi --efi-directory=/boot/efi \
    --bootloader-id=ARTIX --modules="${GRUB_MODULES}" --disable-shim-lock

grub-mkconfig -o /boot/grub/grub.cfg

# ─── Secure Boot ─────────────────────────────────────────────────────────────
if [[ "$USE_SECUREBOOT" == "y" ]]; then
    info "Setting up Secure Boot with sbctl..."
    pacman -S --noconfirm sbctl
    sbctl create-keys
    sbctl enroll-keys -m
    sbctl sign -s /boot/efi/EFI/ARTIX/grubx64.efi
    sbctl sign -s /boot/vmlinuz-linux
    info "Signed files:"
    sbctl list-files
else
    info "Secure Boot setup skipped (not requested)."
fi

# ─── Plymouth ────────────────────────────────────────────────────────────────
info "Configuring Plymouth..."
# Theme is set later in the dedicated "Plymouth Theme" section (after packages).
# We only set up the OpenRC service scripts here.

cat > /etc/init.d/plymouth << 'PLYMOUTHRC'
#!/sbin/openrc-run
name="Plymouth Boot Splash"
description="Show Plymouth boot splash screen"
command="/usr/bin/plymouthd"
command_args="--mode=boot --pid-file=/run/plymouth/pid --attach-to-session"

depend() {
    after udev
    before display-manager
    keyword -jail -prefix -systemd-nspawn -vserver
}

start_pre() {
    mkdir -p /run/plymouth
    /usr/bin/plymouth --show-splash 2>/dev/null || true
}

stop() {
    /usr/bin/plymouth --quit 2>/dev/null || true
    eend 0
}
PLYMOUTHRC
chmod 755 /etc/init.d/plymouth

cat > /etc/init.d/plymouth-quit << 'PLYMOUTHQUIT'
#!/sbin/openrc-run
name="Plymouth Quit"
description="Stop Plymouth boot splash at login prompt"

depend() {
    need localmount
    after *
    keyword -jail -prefix -systemd-nspawn -vserver
}

start() {
    /usr/bin/plymouth --quit 2>/dev/null || true
    eend 0
}
PLYMOUTHQUIT
chmod 755 /etc/init.d/plymouth-quit

if [[ -f /etc/rc.conf ]]; then
    sed -i 's/^rc_interactive=.*/rc_interactive="NO"/' /etc/rc.conf
else
    echo 'rc_interactive="NO"' > /etc/rc.conf
fi

# ─── Snapper (manual setup — no D-Bus in chroot) ────────────────────────────
info "Configuring Snapper..."
mkdir -p /.snapshots
chmod 750 /.snapshots

mkdir -p /etc/snapper/configs
cat > /etc/snapper/configs/root << SNAPPERCONF
SUBVOLUME="/"
FSTYPE="btrfs"
TIMELINE_CREATE="no"
TIMELINE_CLEANUP="yes"
TIMELINE_MIN_AGE="1800"
TIMELINE_LIMIT_HOURLY="0"
TIMELINE_LIMIT_DAILY="0"
TIMELINE_LIMIT_WEEKLY="0"
TIMELINE_LIMIT_MONTHLY="0"
TIMELINE_LIMIT_YEARLY="0"
NUMBER_CLEANUP="yes"
NUMBER_MIN_AGE="1800"
NUMBER_LIMIT="12"
NUMBER_LIMIT_IMPORTANT="12"
ALLOW_USERS="${USERNAME}"
ALLOW_GROUPS="wheel"
EMPTY_PRE_POST_CLEANUP="yes"
EMPTY_PRE_POST_MIN_AGE="1800"
SNAPPERCONF

sed -i "s/^SNAPPER_CONFIGS=.*/SNAPPER_CONFIGS=\"root\"/" /etc/conf.d/snapper

# NOTE: Initial snapshot is created AFTER all packages are installed (see below).

# Pacman hooks
mkdir -p /etc/pacman.d/hooks

# Hook: run snapper cleanup after every pacman transaction.
# Without this, snap-pac creates pre/post snapshots but nothing ever
# deletes old ones — they grow without limit.
cat > /etc/pacman.d/hooks/97-snapper-cleanup.hook << 'SNAPCLEAN'
[Trigger]
Operation = Upgrade
Operation = Install
Operation = Remove
Type = Package
Target = *

[Action]
Description = Cleaning up old Snapper snapshots...
When = PostTransaction
Exec = /usr/bin/snapper -c root cleanup number
SNAPCLEAN

cat > /etc/pacman.d/hooks/95-grub-btrfs.hook << 'GRUBHOOK'
[Trigger]
Operation = Upgrade
Operation = Install
Operation = Remove
Type = Package
Target = *

[Action]
Description = Updating GRUB menu with Btrfs snapshots...
When = PostTransaction
Exec = /usr/bin/grub-mkconfig -o /boot/grub/grub.cfg
Depends = grub
Depends = grub-btrfs
GRUBHOOK

if [[ "$USE_SECUREBOOT" == "y" ]]; then
    # With Secure Boot: reinstall GRUB and re-sign with sbctl on grub updates
    cat > /etc/pacman.d/hooks/96-grub-install.hook << 'GRUBINSTALLHOOK'
[Trigger]
Operation = Upgrade
Type = Package
Target = grub

[Action]
Description = Reinstalling and re-signing GRUB after update...
When = PostTransaction
Exec = /bin/sh -c 'grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=ARTIX --modules="normal test efi_gop efi_uga search echo linux all_video gfxmenu gfxterm_background gfxterm loadenv configfile tpm luks2 cryptodisk gcry_rijndael gcry_sha512 pbkdf2 btrfs part_gpt fat" --disable-shim-lock && sbctl sign /boot/efi/EFI/ARTIX/grubx64.efi'
Depends = grub
Depends = sbctl
GRUBINSTALLHOOK
else
    # Without Secure Boot: just reinstall GRUB on grub updates (no signing)
    cat > /etc/pacman.d/hooks/96-grub-install.hook << 'GRUBINSTALLHOOK'
[Trigger]
Operation = Upgrade
Type = Package
Target = grub

[Action]
Description = Reinstalling GRUB after update...
When = PostTransaction
Exec = /usr/bin/grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=ARTIX --modules="normal test efi_gop efi_uga search echo linux all_video gfxmenu gfxterm_background gfxterm loadenv configfile tpm luks2 cryptodisk gcry_rijndael gcry_sha512 pbkdf2 btrfs part_gpt fat"
Depends = grub
GRUBINSTALLHOOK
fi

# ─── Auto-login on tty1 ─────────────────────────────────────────────────────
info "Configuring auto-login on tty1..."
mkdir -p /etc/conf.d
cat > /etc/conf.d/agetty.tty1 << AGETTYCONF
agetty_options="--autologin ${USERNAME} --noclear"
baud=""
term_type="linux"
AGETTYCONF

# ─── Enable OpenRC Services ─────────────────────────────────────────────────
info "Enabling OpenRC services..."
rc-update add local default
rc-update add localmount default
rc-update add netmount default
rc-update add udev sysinit
rc-update add dmesg sysinit
rc-update add cgroups sysinit
rc-update add hwclock boot
rc-update add hostname boot
rc-update add keymaps boot
rc-update add consolefont boot
rc-update add modules boot
rc-update add dmcrypt boot
rc-update add NetworkManager default
rc-update add bluetoothd default
rc-update add acpid default
rc-update add elogind default
rc-update add libvirtd default
rc-update add cupsd default
rc-update add plymouth sysinit
rc-update add plymouth-quit default

# ─── Regenerate initramfs & GRUB ────────────────────────────────────────────
info "Regenerating initramfs..."
mkinitcpio -P

info "Final GRUB config..."
grub-mkconfig -o /boot/grub/grub.cfg

if [[ "$USE_SECUREBOOT" == "y" ]]; then
    info "Verifying Secure Boot..."
    sbctl verify || warn "Some files may not be signed."
fi

# ─── Hardware-Specific Tweaks ───────────────────────────────────────────────
info "Applying hardware-specific tweaks for: ${MACHINE}..."
mkdir -p /etc/sensors.d

# Backlight control for video group (applies to all laptops)
cat > /etc/udev/rules.d/99-backlight.rules << 'BACKLIGHT'
ACTION=="add", SUBSYSTEM=="backlight", RUN+="/bin/chmod g+w /sys/class/backlight/%k/brightness"
ACTION=="add", SUBSYSTEM=="backlight", RUN+="/bin/chgrp video /sys/class/backlight/%k/brightness"
BACKLIGHT

cat > /etc/conf.d/wireless-regdom << 'REGDOM'
WIRELESS_REGDOM="US"
REGDOM

case "${MACHINE}" in
    framework)
        info "Framework: no extra vendor packages needed (well supported by mainline)."
        ;;
    system76)
        # System76 provides hardware-support packages (DKMS modules for ACPI
        # quirks, fan/keyboard control, and the system76-power daemon).
        # These live in the AUR. paru was installed earlier, so this works.
        info "System76: installing vendor support packages from AUR..."
        if command -v paru &>/dev/null; then
            # system76-dkms: EC/ACPI driver; system76-acpi-dkms: extra ACPI;
            # system76-power: power profiles & GPU switching; firmware-manager: GUI
            sudo -u "${USERNAME}" paru -S --noconfirm --skipreview \
                system76-dkms system76-acpi-dkms system76-power firmware-manager 2>/dev/null \
                || warn "Some System76 AUR packages failed — install manually later."
            # Enable system76-power daemon if its OpenRC service exists
            rc-update add system76-power default 2>/dev/null || true
        else
            warn "paru not available — skipping System76 vendor packages."
        fi
        # The darp5 and similar Intel System76 laptops benefit from i915 fbc
        # tweaks for power saving (safe default; can be removed if it causes flicker).
        mkdir -p /etc/modprobe.d
        echo "options i915 enable_fbc=1" > /etc/modprobe.d/i915.conf
        ;;
    *)
        info "Generic machine: applied common backlight/regdom tweaks only."
        ;;
esac

# ─── Elogind: Suspend-then-Hibernate on Lid Close ───────────────────────────
# elogind handles lid/power events on non-systemd systems via logind.conf.
# suspend-then-hibernate: suspends to RAM first, then hibernates to disk
# after HibernateDelaySec, ensuring the system can always resume.
info "Configuring suspend-then-hibernate on lid close..."
mkdir -p /etc/elogind/logind.conf.d
cat > /etc/elogind/logind.conf.d/lid-suspend.conf << 'ELOGIND'
[Login]
HandleLidSwitch=suspend-then-hibernate
HandleLidSwitchExternalPower=suspend-then-hibernate
HandleLidSwitchDocked=ignore
HibernateDelaySec=900
ELOGIND

# Ensure /swap/swapfile is in fstab
if ! grep -q "/swap/swapfile" /etc/fstab; then
    echo "/swap/swapfile none swap defaults 0 0" >> /etc/fstab
fi

# ─── AUR Packages via paru ──────────────────────────────────────────────────
# paru was installed earlier. The temporary NOPASSWD wheel rule keeps these unattended.
# Add any AUR packages you want installed below, space-separated.
AUR_PACKAGES=""
AUR_PACKAGES+=" librepods-git passmenu-otp-git dmenu-bluetooth zsh-vi-mode pinentry-dmenu pbzx"
AUR_PACKAGES+=" teams-for-linux-electron-bin"
# Email
AUR_PACKAGES+=" mutt-wizard"
# Browsers
AUR_PACKAGES+=" qutebrowser-git python-adblock ungoogled-chromium ladybird-git nyxt"
# Browser extensions
AUR_PACKAGES+=" firefox-extension-violentmonkey-bin"
# Development
AUR_PACKAGES+=" dblatex depot-tools-git angle mermaid-cli"
# Communication
AUR_PACKAGES+=" slack-desktop zoom"
# VPN/Networking
AUR_PACKAGES+=" wireguard-vanity-keygen networkmanager-strongswan"
# Audio
AUR_PACKAGES+=" noisetorch"
# AI
AUR_PACKAGES+=" ollama-vulkan ollama-openrc"
# Security / reverse engineering
AUR_PACKAGES+=" r2ghidra iaito dnspyex-wine-bin patcher9x-git"
# HAM radio
AUR_PACKAGES+=" gpredict chirp-next dmrconfig-git sdrtrunk-bin"
# 3D scanning / SLAM (lighter ones)
AUR_PACKAGES+=" openni2 libfreenect qt5-sensors"
# GPU compute
AUR_PACKAGES+=" rocm-core"
# Virtualization
AUR_PACKAGES+=" virtio-win"
# Media
AUR_PACKAGES+=" mpv-handler n-m3u8dl-re-bin"
# 3D printing
AUR_PACKAGES+=" cura-bin"
# LED lighting
AUR_PACKAGES+=" xlights-appimage"
# Network logging
AUR_PACKAGES+=" netlogger"
# Compression
AUR_PACKAGES+=" arj lhasa"
# Fonts
AUR_PACKAGES+=" ttf-poppins"
# Filesystem
AUR_PACKAGES+=" hfsprogs"
# Password manager
AUR_PACKAGES+=" dmenu-lpass-nu"
# Electron apps
AUR_PACKAGES+=" electron41-bin"
# Music/Band
AUR_PACKAGES+=" openmarch-bin"

# ─── Heavy / fragile AUR builds ─────────────────────────────────────────────
# These compile huge C++ codebases from source (often 30+ min each, high RAM)
# and break upstream periodically. They're installed separately and a failure
# here will NOT abort the whole install. Comment out any you don't need.
HEAVY_AUR=""
# SLAM / point-cloud stack — large builds with deep dependency chains.
HEAVY_AUR+=" pcl g2o gtsam rtabmap"

# Install regular AUR packages — one at a time so a single failure doesn't
# abort the rest (and doesn't trip the script's error trap).
if [[ -n "$AUR_PACKAGES" ]] && command -v paru &>/dev/null; then
    info "Installing AUR packages..."
    for pkg in ${AUR_PACKAGES}; do
        info "  → ${pkg}"
        sudo -u "${USERNAME}" paru -S --noconfirm --skipreview "${pkg}" \
            || warn "AUR package '${pkg}' failed — skipping."
    done
fi

# Install heavy AUR packages (also non-fatal, one at a time).
if [[ -n "$HEAVY_AUR" ]] && command -v paru &>/dev/null; then
    warn "Building heavy AUR packages (this can take a long time)..."
    for pkg in ${HEAVY_AUR}; do
        info "  → ${pkg} (heavy build)"
        sudo -u "${USERNAME}" paru -S --noconfirm --skipreview "${pkg}" \
            || warn "Heavy AUR package '${pkg}' failed — install manually later."
    done
fi

# AUR-provided OpenRC services (added after the AUR packages are present)
rc-update add ollama default 2>/dev/null || true

# ─── Plymouth Theme ─────────────────────────────────────────────────────────
# Using a generic built-in theme that ships with the plymouth package.
# "bgrt" shows the firmware/OEM boot logo with a spinner (clean, professional).
# Other built-in options: spinner, fade-in, glow, script, solar, tribar, details.
info "Setting generic Plymouth theme (bgrt)..."
plymouth-set-default-theme -R bgrt

# ─── Install snap-pac LAST ──────────────────────────────────────────────────
# Now that every package is installed, add snap-pac so its hooks are present
# for the real system but never fired during this chroot install.
info "Installing snap-pac (automatic pacman snapshots)..."
pacman -S --noconfirm snap-pac

# ─── Initial Snapshot (after ALL packages are installed) ─────────────────────
# This is snapshot #1, created manually. Empty <cleanup> tag means snapper
# will NEVER auto-delete it. snap-pac snapshots use cleanup=number and
# are subject to NUMBER_LIMIT (12 max).
info "Creating initial installation snapshot..."
# Find the next available snapshot number (snap-pac may have already created some)
SNAP_NUM=$(ls -1 /.snapshots/ 2>/dev/null | sort -n | tail -1)
SNAP_NUM=$(( ${SNAP_NUM:-0} + 1 ))
mkdir -p "/.snapshots/${SNAP_NUM}"
btrfs subvolume snapshot / "/.snapshots/${SNAP_NUM}/snapshot"
cat > "/.snapshots/${SNAP_NUM}/info.xml" << SNAPINFO
<?xml version="1.0"?>
<snapshot>
  <type>single</type>
  <num>${SNAP_NUM}</num>
  <date>$(date -u '+%Y-%m-%d %H:%M:%S')</date>
  <description>Initial installation (all packages)</description>
  <cleanup></cleanup>
</snapshot>
SNAPINFO
info "Initial snapshot #${SNAP_NUM} created."

# Now clean up any snap-pac snapshots that accumulated during install
snapper -c root cleanup number 2>/dev/null || true

# ─── Restore password-required sudo ─────────────────────────────────────────
# The build/AUR phase is done. Put the wheel rule back to requiring a password
# so the installed system is secure.
info "Restoring password-required sudo for wheel..."
echo "%wheel ALL=(ALL:ALL) ALL" > /etc/sudoers.d/wheel
chmod 440 /etc/sudoers.d/wheel

info "Cleaning up..."
pacman -Scc --noconfirm 2>/dev/null || true

echo -e "\n${GREEN}${BOLD}  Chroot configuration complete!${NC}\n"

CHROOT_BODY

chmod +x /mnt/install-chroot.sh
info "Entering chroot..."
artix-chroot /mnt /install-chroot.sh

###############################################################################
# PHASE 5: Post-chroot Cleanup
###############################################################################
section "Phase 5: Cleanup & Finalization"

rm -f /mnt/install-chroot.sh
info "Unmounting..."
swapoff /mnt/swap/swapfile 2>/dev/null || true
umount -R /mnt
cryptsetup close "$CRYPT_NAME"

cat << 'POSTMSG'

  ╔══════════════════════════════════════════════════════════════╗
  ║   Installation Complete!                                     ║
  ╠══════════════════════════════════════════════════════════════╣
  ║                                                              ║
  ║  If you enabled Secure Boot: enable it in BIOS after reboot. ║
  ║  GRUB LUKS passphrase is QWERTY (UEFI hw limitation).        ║
  ║  Initramfs + tty + Xorg use Workman (if selected).           ║
  ║                                                              ║
  ║  Lid close = suspend-then-hibernate (15 min timeout).        ║
  ║                                                              ║
  ║  paru is installed. Add AUR packages to the AUR_PACKAGES     ║
  ║  variable in the script, or run: paru -S <package>           ║
  ║                                                              ║
  ║  Reboot now:  reboot                                         ║
  ╚══════════════════════════════════════════════════════════════╝

POSTMSG
