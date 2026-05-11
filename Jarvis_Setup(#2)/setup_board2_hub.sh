#!/bin/bash
# ============================================================
#  BOARD 2 — JARVIS HUB SETUP
#  Intel Atom x5-Z8350 | 4GB RAM | 32GB eMMC
#
#  Peripherals:
#   - Projector (HDMI) with built-in speaker
#   - Intel RealSense D415 (USB 3.0)
#   - USB microphone
#   - Network connection to Board 1
#
#  !! EDIT THESE TWO LINES BEFORE RUNNING !!
BOARD1_IP="192.168.1.100"       # ← IP printed at end of Board 1 first_boot.sh
ANTHROPIC_API_KEY=""            # ← Your API key (optional, leave blank for local only)
#  !! ──────────────────────────────────── !!
# ============================================================

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
log()  { echo -e "${CYAN}[HUB]${NC} $1"; }
ok()   { echo -e "${GREEN}[✓]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
die()  { echo -e "${RED}[✗] $1${NC}"; exit 1; }

[[ $EUID -ne 0 ]] && die "Run as root: sudo bash setup_board2_hub.sh"

# Verify we're on live USB, not eMMC
RUNNING_FROM=$(findmnt -n -o SOURCE /)
if echo "$RUNNING_FROM" | grep -q "mmcblk"; then
    die "Booted from eMMC. Please reboot from the USB live drive."
fi

echo -e "${BOLD}"
cat << 'BANNER'
╔══════════════════════════════════════════════════════╗
║         JARVIS SYSTEM — BOARD 2: HUB NODE            ║
║         Voice · Camera · Projector · AI Interface    ║
╚══════════════════════════════════════════════════════╝
BANNER
echo -e "${NC}"

warn "This will COMPLETELY ERASE eMMC (Lampix) and install the JARVIS Hub."
echo -e "  Board 1 IP: ${CYAN}${BOARD1_IP}${NC}"
read -rp "Type CONFIRM to proceed: " ans
[[ "$ans" == "CONFIRM" ]] || { echo "Aborted."; exit 0; }

# ════════════════════════════════════════════════════════
# PHASE 1 — PARTITION + FORMAT eMMC
# ════════════════════════════════════════════════════════
EMMC="/dev/mmcblk0"
log "Detecting eMMC..."
if [[ ! -b "$EMMC" ]]; then
    EMMC=$(lsblk -dpno NAME,TYPE | awk '$2=="disk"' | grep -i mmc | head -1 | awk '{print $1}')
    [[ -z "$EMMC" ]] && die "eMMC not found. Run: lsblk"
fi
ok "eMMC: $EMMC"

log "Wiping Lampix partition table..."
wipefs -a "$EMMC"
sgdisk --zap-all "$EMMC"

log "Creating partitions..."
sgdisk -n 1:0:+512M  -t 1:EF00 -c 1:"EFI"  "$EMMC"
sgdisk -n 2:0:+2G    -t 2:8200 -c 2:"swap" "$EMMC"
sgdisk -n 3:0:0      -t 3:8300 -c 3:"root" "$EMMC"
partprobe "$EMMC"
sleep 2

mkfs.fat -F32 -n EFI  "${EMMC}p1"
mkswap -L swap        "${EMMC}p2"
mkfs.ext4 -L root -F  "${EMMC}p3"
ok "Partitions created and formatted."

# ════════════════════════════════════════════════════════
# PHASE 2 — BOOTSTRAP UBUNTU
# ════════════════════════════════════════════════════════
TARGET="/mnt/newroot"
mkdir -p "$TARGET"
mount "${EMMC}p3" "$TARGET"
mkdir -p "$TARGET/boot/efi"
mount "${EMMC}p1" "$TARGET/boot/efi"

log "Installing Ubuntu 22.04 base (takes ~10 min)..."
apt-get install -y debootstrap --quiet 2>/dev/null || true
debootstrap --arch=amd64 jammy "$TARGET" http://archive.ubuntu.com/ubuntu/ \
    || die "debootstrap failed — check internet connection."
ok "Ubuntu base installed."

for d in dev dev/pts proc sys run; do
    mount --bind "/$d" "$TARGET/$d" 2>/dev/null \
    || mount -t tmpfs tmpfs "$TARGET/$d" 2>/dev/null || true
done

# ════════════════════════════════════════════════════════
# PHASE 3 — CONFIGURE INSIDE CHROOT
# ════════════════════════════════════════════════════════
log "Configuring system..."

# Pass variables into chroot
export BOARD1_IP_EXPORT="$BOARD1_IP"
export ANTHROPIC_KEY_EXPORT="$ANTHROPIC_API_KEY"

chroot "$TARGET" /bin/bash << 'CHROOT'
set -e
export DEBIAN_FRONTEND=noninteractive

cat > /etc/apt/sources.list << 'SRC'
deb http://archive.ubuntu.com/ubuntu jammy main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu jammy-updates main restricted universe multiverse
deb http://security.ubuntu.com/ubuntu jammy-security main restricted universe multiverse
SRC

apt-get update -qq

# Core packages
apt-get install -y \
    linux-image-generic linux-headers-generic \
    grub-efi-amd64 efibootmgr \
    openssh-server \
    curl wget git build-essential \
    python3 python3-pip python3-dev \
    nodejs npm \
    # ── Audio ──────────────────────────────────────────
    pulseaudio pulseaudio-utils \
    alsa-utils \
    portaudio19-dev libportaudio2 libsndfile1 \
    espeak espeak-ng \
    # ── Display / X ────────────────────────────────────
    xorg openbox \
    chromium-browser \
    xdotool wmctrl x11-xserver-utils \
    # ── USB / camera ───────────────────────────────────
    udev libusb-1.0-0 libusb-1.0-0-dev \
    v4l-utils \
    # ── System tools ───────────────────────────────────
    htop net-tools ufw ca-certificates locales sudo \
    --no-install-recommends -qq

locale-gen en_US.UTF-8
update-locale LANG=en_US.UTF-8

echo "jarvis-hub" > /etc/hostname
cat > /etc/hosts << 'HOSTS'
127.0.0.1   localhost
127.0.1.1   jarvis-hub
HOSTS

cat > /etc/fstab << 'FSTAB'
/dev/mmcblk0p3  /          ext4  errors=remount-ro  0 1
/dev/mmcblk0p1  /boot/efi  vfat  umask=0077         0 1
/dev/mmcblk0p2  none       swap  sw                 0 0
FSTAB

echo "root:jarvis123" | chpasswd
useradd -m -s /bin/bash -G sudo,audio,video,plugdev,input jarvis
echo "jarvis:jarvis123" | chpasswd

grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=ubuntu --recheck
update-grub
systemctl enable ssh

CHROOT

ok "System base configured."

# ── Python AI dependencies ─────────────────────────────
log "Installing Python AI packages..."
chroot "$TARGET" pip3 install --break-system-packages \
    SpeechRecognition \
    pyttsx3 \
    pyaudio \
    anthropic \
    numpy \
    requests \
    websockets \
    2>/dev/null || warn "Some pip packages failed — run pip3 install manually after boot."
ok "Python AI packages installed."

# ── Intel RealSense D415 SDK ───────────────────────────
log "Installing Intel RealSense SDK..."
chroot "$TARGET" /bin/bash << 'RS_CHROOT'
# Add Intel RealSense repo key
apt-key adv --keyserver keyserver.ubuntu.com \
    --recv-key F6E65AC044F831AC80A06380C8B3A55A6F3EFCD 2>/dev/null || \
apt-key adv --keyserver hkp://keyserver.ubuntu.com:80 \
    --recv-key F6E65AC044F831AC80A06380C8B3A55A6F3EFCD 2>/dev/null || true

# Add RealSense repo for jammy
echo "deb https://librealsense.intel.com/Debian/apt-repo jammy main" \
    | tee /etc/apt/sources.list.d/realsense.list

apt-get update -qq
apt-get install -y \
    librealsense2 \
    librealsense2-dkms \
    librealsense2-utils \
    librealsense2-dev \
    --no-install-recommends -qq 2>/dev/null || warn "RealSense apt install failed — will try pip on first boot"

pip3 install pyrealsense2 --break-system-packages 2>/dev/null || true

# udev rule for RealSense (non-root USB access)
cat > /etc/udev/rules.d/99-realsense-libusb.rules << 'UDEV'
SUBSYSTEM=="usb", ATTRS{idVendor}=="8086", MODE="0666", GROUP="plugdev"
UDEV

RS_CHROOT
ok "RealSense SDK configured."

# ── Audio: projector speaker + USB mic ────────────────
log "Configuring dual audio: projector HDMI speaker + USB mic..."
chroot "$TARGET" /bin/bash << 'AUDIO_CHROOT'
# PulseAudio config: HDMI out (projector speaker) + USB mic in
mkdir -p /etc/pulse

cat > /etc/pulse/default.pa << 'PA'
.nofail

# Load base modules
load-module module-device-restore
load-module module-stream-restore
load-module module-card-restore
load-module module-augment-properties
load-module module-switch-on-port-available
load-module module-udev-detect
load-module module-native-protocol-unix

# Auto-detect all hardware including USB audio
load-module module-detect

# HDMI audio output (projector's built-in speaker)
# Card index 0 = Intel HDMI, device 3 = HDMI
# This ensures TTS voice plays through the projector speaker
load-module module-alsa-sink \
    device=hw:0,3 \
    sink_name=hdmi_projector \
    sink_properties="device.description='Projector HDMI Speaker'" \
    rate=44100 \
    channels=2 \
    fragments=4 \
    fragment_size=4096

# USB microphone input (auto-detected)
# When a USB mic is plugged in it becomes the default source
load-module module-switch-on-connect

# Set defaults
set-default-sink   hdmi_projector
set-default-source @DEFAULT_SOURCE@

PA

# ALSA config — fallback if PulseAudio has issues
cat > /etc/asound.conf << 'ALSA'
# Default playback: HDMI (projector speaker)
# Default capture: USB microphone (detected as card 1 or 2)
pcm.!default {
    type asym
    playback.pcm {
        type plug
        slave.pcm "hdmi_out"
    }
    capture.pcm {
        type plug
        slave.pcm "usb_mic"
    }
}
ctl.!default {
    type hw
    card 0
}
pcm.hdmi_out {
    type hw
    card 0
    device 3
}
pcm.usb_mic {
    type hw
    card 1
    device 0
}
ALSA

# Enable PulseAudio system service (so it starts at boot for the jarvis user)
cat > /etc/systemd/system/pulseaudio.service << 'PASVC'
[Unit]
Description=PulseAudio Sound Server
After=sound.target

[Service]
Type=simple
User=jarvis
ExecStart=/usr/bin/pulseaudio --system=false --daemonize=false --log-target=journal
Restart=on-failure

[Install]
WantedBy=default.target
PASVC

systemctl enable pulseaudio 2>/dev/null || true

AUDIO_CHROOT
ok "Audio configured (HDMI projector speaker + USB mic)."

# ── Xorg / Display ────────────────────────────────────
log "Configuring display for projector..."
chroot "$TARGET" /bin/bash << 'DISP_CHROOT'
mkdir -p /etc/X11

cat > /etc/X11/xorg.conf << 'XORG'
Section "Device"
    Identifier  "Intel"
    Driver      "intel"
    Option      "TearFree" "true"
    Option      "DRI"      "3"
EndSection

Section "Monitor"
    Identifier  "Projector"
    Option      "DPMS"  "true"
EndSection

Section "Screen"
    Identifier  "Screen0"
    Device      "Intel"
    Monitor     "Projector"
    DefaultDepth 24
    SubSection "Display"
        Depth   24
        Modes   "1920x1080" "1280x720" "1024x768"
    EndSubSection
EndSection
XORG

# Xorg auto-start (non-display-manager, simple approach)
cat > /etc/systemd/system/jarvis-xorg.service << 'XSVC'
[Unit]
Description=JARVIS Xorg Display Server
After=network.target

[Service]
Type=simple
User=root
ExecStart=/usr/bin/Xorg :0 -nolisten tcp vt7
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
XSVC

systemctl enable jarvis-xorg

DISP_CHROOT
ok "Display configured."

# ── JARVIS application files ───────────────────────────
log "Installing JARVIS application..."
mkdir -p "$TARGET/opt/jarvis"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Copy app files from flash drive (same folder as this script)
for f in jarvis_hub.py jarvis_ui.html; do
    if [[ -f "$SCRIPT_DIR/$f" ]]; then
        cp "$SCRIPT_DIR/$f" "$TARGET/opt/jarvis/$f"
        ok "Copied: $f"
    else
        warn "$f not found on flash drive — copy to /opt/jarvis/ after boot"
    fi
done

# Write environment config
cat > "$TARGET/opt/jarvis/.env" << ENVFILE
BOARD1_IP=${BOARD1_IP}
OLLAMA_PORT=8099
ANTHROPIC_API_KEY=${ANTHROPIC_API_KEY}
DISPLAY=:0
WAKE_WORD=jarvis
VOICE_RATE=155
VOICE_VOLUME=90
CLAP_THRESHOLD=2800
GESTURE_COOLDOWN=2.0
OLLAMA_MODEL=llama3.2:3b
ENVFILE

ok "JARVIS config written."

# ── JARVIS systemd service ─────────────────────────────
chroot "$TARGET" /bin/bash << 'JARSVC'
cat > /etc/systemd/system/jarvis-hub.service << 'SVC'
[Unit]
Description=J.A.R.V.I.S. Hub Application
After=jarvis-xorg.service pulseaudio.service network.target sound.target
Wants=jarvis-xorg.service pulseaudio.service

[Service]
Type=simple
User=root
WorkingDirectory=/opt/jarvis
EnvironmentFile=/opt/jarvis/.env
Environment=DISPLAY=:0
ExecStartPre=/bin/sleep 8
ExecStart=/usr/bin/python3 /opt/jarvis/jarvis_hub.py
Restart=on-failure
RestartSec=15
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
SVC

systemctl enable jarvis-hub

JARSVC

# ── SSH / Mac access ───────────────────────────────────
chroot "$TARGET" /bin/bash << 'SSH2'
cat > /etc/ssh/sshd_config.d/jarvis.conf << 'SSH'
PermitRootLogin yes
PasswordAuthentication yes
PubkeyAuthentication yes
AllowTcpForwarding yes
SSH

cat > /etc/motd << 'MOTD'

  ╔══════════════════════════════════════════╗
  ║   J.A.R.V.I.S. HUB NODE                 ║
  ║   Voice · Gestures · Projector · AI      ║
  ╚══════════════════════════════════════════╝
  Welcome back, sir.

MOTD

SSH2

# ── Firewall ───────────────────────────────────────────
chroot "$TARGET" /bin/bash << 'FW2'
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp comment "SSH"
ufw --force enable
FW2

# ── Cleanup ───────────────────────────────────────────
log "Cleaning up..."
for d in run sys proc dev/pts dev; do
    umount -l "$TARGET/$d" 2>/dev/null || true
done
umount "$TARGET/boot/efi"
umount "$TARGET"

# ════════════════════════════════════════════════════════
echo ""
echo -e "${GREEN}${BOLD}══════════════════════════════════════════════════════${NC}"
echo -e "${GREEN}${BOLD}  BOARD 2 SETUP COMPLETE${NC}"
echo -e "${GREEN}${BOLD}══════════════════════════════════════════════════════${NC}"
echo ""
echo "  Next steps:"
echo ""
echo "  1. Remove USB drive"
echo "  2. Connect HDMI projector, USB mic, RealSense D415"
echo "  3. Type: reboot"
echo "  4. On first boot, run:"
echo "     ssh jarvis@<this-board-ip>"
echo "     sudo bash /opt/jarvis/first_boot_hub.sh"
echo ""
echo -e "  Board 1 IP configured: ${CYAN}${BOARD1_IP}${NC}"
echo ""
