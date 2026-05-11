#!/bin/bash
# ============================================================
#  BOARD 1 — OLLAMA SERVER SETUP
#  Intel Atom x5-Z8350 | 4GB RAM | 32GB eMMC
#
#  This script runs INSIDE the Ubuntu 22.04 live installer
#  after you have booted from USB.
#
#  What it does:
#   1. Wipes Lampix from eMMC
#   2. Installs Ubuntu 22.04 onto eMMC (replaces Lampix OS)
#   3. Installs Ollama + llama3.2:3b (best model for this CPU)
#   4. Installs Claude Code
#   5. Opens SSH + SCP access for your Mac
#   6. Creates Claude bridge service
# ============================================================

set -euo pipefail

# ── Terminal colors ──────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
log()    { echo -e "${CYAN}[SERVER]${NC} $1"; }
ok()     { echo -e "${GREEN}[✓]${NC} $1"; }
warn()   { echo -e "${YELLOW}[!]${NC} $1"; }
die()    { echo -e "${RED}[✗] FATAL: $1${NC}"; exit 1; }

# ── Must run as root ─────────────────────────────────────
[[ $EUID -ne 0 ]] && die "Run as root: sudo bash setup_board1_server.sh"

# ── Must be running from a live USB (not the eMMC) ───────
RUNNING_FROM=$(findmnt -n -o SOURCE /)
if echo "$RUNNING_FROM" | grep -q "mmcblk"; then
    die "You are booted from eMMC, not a live USB. Please reboot from the USB drive."
fi

echo -e "${BOLD}"
cat << 'BANNER'
╔══════════════════════════════════════════════════════╗
║         JARVIS SYSTEM — BOARD 1: OLLAMA SERVER       ║
║         Intel Atom x5-Z8350  |  4GB RAM  |  32GB     ║
╚══════════════════════════════════════════════════════╝
BANNER
echo -e "${NC}"

warn "This will COMPLETELY ERASE the eMMC (Lampix OS) and install Ubuntu."
warn "The board's internal storage will be wiped. There is no undo."
read -rp "Type CONFIRM to proceed: " ans
[[ "$ans" == "CONFIRM" ]] || { echo "Aborted."; exit 0; }

# ════════════════════════════════════════════════════════
# PHASE 1 — INSTALL UBUNTU 22.04 ONTO eMMC
# The eMMC on UP Board appears as /dev/mmcblk0
# ════════════════════════════════════════════════════════
EMMC="/dev/mmcblk0"

log "PHASE 1: Detecting eMMC storage..."
if [[ ! -b "$EMMC" ]]; then
    # Try alternate name
    EMMC=$(lsblk -dpno NAME,TYPE | awk '$2=="disk"' | grep -i mmc | head -1 | awk '{print $1}')
    [[ -z "$EMMC" ]] && die "Cannot find eMMC device. Run: lsblk and check disk names."
fi
ok "eMMC found: $EMMC ($(lsblk -dno SIZE $EMMC))"

log "Wiping existing Lampix partition table..."
wipefs -a "$EMMC"
sgdisk --zap-all "$EMMC"
ok "Partition table cleared."

log "Creating new GPT partitions..."
# Partition 1: EFI (512MB) — needed for UEFI boot on UP Board
# Partition 2: swap (2GB) — important on 4GB RAM for Ollama
# Partition 3: root (rest) — Ubuntu system
sgdisk -n 1:0:+512M  -t 1:EF00 -c 1:"EFI"  "$EMMC"
sgdisk -n 2:0:+2G    -t 2:8200 -c 2:"swap" "$EMMC"
sgdisk -n 3:0:0      -t 3:8300 -c 3:"root" "$EMMC"
partprobe "$EMMC"
sleep 2
ok "Partitions created."

EFI_PART="${EMMC}p1"
SWAP_PART="${EMMC}p2"
ROOT_PART="${EMMC}p3"

log "Formatting partitions..."
mkfs.fat -F32 -n EFI  "$EFI_PART"
mkswap -L swap        "$SWAP_PART"
mkfs.ext4 -L root -F  "$ROOT_PART"
ok "Partitions formatted."

# ── Bootstrap Ubuntu onto eMMC ────────────────────────
log "Installing Ubuntu 22.04 base system to eMMC (takes 5-10 min)..."
apt-get install -y debootstrap --quiet 2>/dev/null || true

TARGET="/mnt/newroot"
mkdir -p "$TARGET"
mount "$ROOT_PART" "$TARGET"
mkdir -p "$TARGET/boot/efi"
mount "$EFI_PART" "$TARGET/boot/efi"

# debootstrap installs a minimal Ubuntu onto the eMMC partition
debootstrap --arch=amd64 jammy "$TARGET" http://archive.ubuntu.com/ubuntu/ \
    || die "debootstrap failed. Check internet connection."
ok "Ubuntu base system installed."

# ── Bind mounts for chroot ────────────────────────────
for d in dev dev/pts proc sys run; do
    mount --bind "/$d" "$TARGET/$d" 2>/dev/null || mount -t tmpfs tmpfs "$TARGET/$d" 2>/dev/null || true
done

# ── Run setup inside chroot ───────────────────────────
log "Configuring system inside chroot..."

chroot "$TARGET" /bin/bash << 'CHROOT_EOF'
set -e

# Apt sources
cat > /etc/apt/sources.list << 'SOURCES'
deb http://archive.ubuntu.com/ubuntu jammy main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu jammy-updates main restricted universe multiverse
deb http://security.ubuntu.com/ubuntu jammy-security main restricted universe multiverse
SOURCES

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y \
    linux-image-generic linux-headers-generic \
    grub-efi-amd64 efibootmgr \
    openssh-server \
    curl wget git \
    python3 python3-pip python3-venv \
    nodejs npm \
    htop net-tools ufw \
    ca-certificates \
    locales \
    sudo \
    --no-install-recommends -qq

# Locale
locale-gen en_US.UTF-8
update-locale LANG=en_US.UTF-8

# Hostname
echo "jarvis-server" > /etc/hostname
cat > /etc/hosts << 'HOSTS'
127.0.0.1   localhost
127.0.1.1   jarvis-server
HOSTS

# fstab
EMMC_BOOT="/dev/mmcblk0p1"
EMMC_SWAP="/dev/mmcblk0p2"
EMMC_ROOT="/dev/mmcblk0p3"
cat > /etc/fstab << FSTAB
${EMMC_ROOT}  /          ext4  errors=remount-ro  0 1
${EMMC_BOOT}  /boot/efi  vfat  umask=0077         0 1
${EMMC_SWAP}  none       swap  sw                 0 0
FSTAB

# Root password (change after first boot!)
echo "root:jarvis123" | chpasswd

# Create user 'jarvis' for SSH
useradd -m -s /bin/bash -G sudo jarvis
echo "jarvis:jarvis123" | chpasswd

# Install GRUB for UEFI boot
grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=ubuntu --recheck
update-grub

# Enable SSH at boot
systemctl enable ssh

CHROOT_EOF

ok "System configured inside chroot."

# ── Install Ollama inside chroot ──────────────────────
log "Installing Ollama inside chroot..."
chroot "$TARGET" /bin/bash << 'OLLAMA_CHROOT'
set -e

# Install Ollama
curl -fsSL https://ollama.ai/install.sh | sh

# Create Ollama systemd service — bind to all interfaces so Hub board can reach it
cat > /etc/systemd/system/ollama.service << 'SVC'
[Unit]
Description=Ollama AI Inference Server
After=network.target

[Service]
Type=simple
User=root
Environment=OLLAMA_HOST=0.0.0.0:11434
Environment=OLLAMA_MODELS=/var/ollama/models
Environment=OLLAMA_NUM_PARALLEL=1
Environment=OLLAMA_MAX_LOADED_MODELS=1
ExecStart=/usr/local/bin/ollama serve
Restart=always
RestartSec=5
# Conservative memory limits for 4GB RAM board
MemoryMax=3G
OOMScoreAdjust=-500

[Install]
WantedBy=multi-user.target
SVC

mkdir -p /var/ollama/models
systemctl enable ollama

# Install Claude Code CLI
NODE_VER=$(node --version 2>/dev/null | cut -dv -f2 | cut -d. -f1 || echo "0")
if [ "${NODE_VER:-0}" -lt 18 ]; then
    curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
    apt-get install -y nodejs -qq
fi
npm install -g @anthropic-ai/claude-code 2>/dev/null || true

OLLAMA_CHROOT

ok "Ollama installed."

# ── Claude-to-Ollama API bridge ───────────────────────
log "Installing JARVIS-Claude bridge service..."
chroot "$TARGET" /bin/bash << 'BRIDGE_CHROOT'
mkdir -p /opt/jarvis-server

cat > /opt/jarvis-server/claude_bridge.py << 'BRIDGE'
#!/usr/bin/env python3
"""
JARVIS Claude-Ollama Bridge
Listens on port 8099. Accepts Anthropic-format API calls.
Forwards them to local Ollama. Returns Anthropic-format responses.
This lets the Hub board (Board 2) call this as if it were claude.ai.
"""
import json, os, sys, time
from http.server import HTTPServer, BaseHTTPRequestHandler
from urllib.request import urlopen, Request
from urllib.error import URLError

OLLAMA_URL   = os.environ.get("OLLAMA_URL",   "http://localhost:11434")
OLLAMA_MODEL = os.environ.get("OLLAMA_MODEL", "llama3.2:3b")
BRIDGE_PORT  = int(os.environ.get("BRIDGE_PORT", "8099"))

JARVIS_SYSTEM = (
    "You are J.A.R.V.I.S. — Just A Rather Very Intelligent System — "
    "Tony Stark's AI. Speak with calm precision, dry British wit, and "
    "measured authority. Address the user as 'sir'. Never use filler "
    "phrases. Be concise. Provide useful information proactively."
)

class Bridge(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        ts = time.strftime("%H:%M:%S")
        print(f"[{ts}] {self.address_string()} {fmt % args}")

    def do_GET(self):
        if self.path == "/health":
            body = json.dumps({
                "status": "ok",
                "model":  OLLAMA_MODEL,
                "ollama": OLLAMA_URL
            }).encode()
            self._respond(200, body)
        elif self.path == "/models":
            # Return fake model list in Anthropic format
            body = json.dumps({"data": [
                {"id": "claude-sonnet-4-5", "object": "model"},
                {"id": f"ollama/{OLLAMA_MODEL}", "object": "model"}
            ]}).encode()
            self._respond(200, body)
        else:
            self._respond(404, b'{"error":"not found"}')

    def do_POST(self):
        if self.path in ("/v1/messages", "/messages"):
            self._handle_messages()
        else:
            self._respond(404, b'{"error":"not found"}')

    def _handle_messages(self):
        try:
            length = int(self.headers.get("Content-Length", 0))
            body   = json.loads(self.rfile.read(length))
        except Exception as e:
            self._respond(400, json.dumps({"error": str(e)}).encode())
            return

        messages   = body.get("messages", [])
        system     = body.get("system", JARVIS_SYSTEM)
        max_tokens = min(body.get("max_tokens", 600), 800)  # cap for Atom CPU

        # Build Ollama prompt
        prompt = f"System: {system}\n\n"
        for m in messages:
            role = "User" if m["role"] == "user" else "Assistant"
            content = m.get("content", "")
            if isinstance(content, list):
                content = " ".join(
                    c.get("text", "") for c in content if c.get("type") == "text"
                )
            prompt += f"{role}: {content}\n"
        prompt += "Assistant:"

        payload = json.dumps({
            "model":  OLLAMA_MODEL,
            "prompt": prompt,
            "stream": False,
            "options": {
                "temperature":  0.7,
                "num_predict":  max_tokens,
                "num_ctx":      2048,   # keep low for 4GB RAM
                "num_thread":   4,      # Atom has 4 cores
            }
        }).encode()

        try:
            req = Request(
                f"{OLLAMA_URL}/api/generate",
                data=payload,
                headers={"Content-Type": "application/json"},
                method="POST"
            )
            with urlopen(req, timeout=180) as r:
                resp_text = json.loads(r.read()).get("response", "").strip()
        except URLError as e:
            resp_text = (
                f"I'm unable to reach the inference engine, sir. "
                f"Ollama may still be loading. Error: {e}"
            )
        except Exception as e:
            resp_text = f"Inference error, sir: {e}"

        result = json.dumps({
            "id":   "msg_bridge",
            "type": "message",
            "role": "assistant",
            "content": [{"type": "text", "text": resp_text}],
            "model": f"ollama/{OLLAMA_MODEL}",
            "stop_reason": "end_turn",
            "usage": {"input_tokens": 0, "output_tokens": len(resp_text.split())}
        }).encode()
        self._respond(200, result)

    def _respond(self, code, body):
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", len(body))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(body)

if __name__ == "__main__":
    print(f"[BRIDGE] Starting on :{BRIDGE_PORT} → Ollama {OLLAMA_URL} / {OLLAMA_MODEL}")
    HTTPServer(("0.0.0.0", BRIDGE_PORT), Bridge).serve_forever()
BRIDGE

chmod +x /opt/jarvis-server/claude_bridge.py

# Systemd service for the bridge
cat > /etc/systemd/system/jarvis-bridge.service << 'SVC'
[Unit]
Description=JARVIS Claude-Ollama Bridge (port 8099)
After=ollama.service
Wants=ollama.service

[Service]
Type=simple
User=root
Environment=OLLAMA_MODEL=llama3.2:3b
Environment=BRIDGE_PORT=8099
WorkingDirectory=/opt/jarvis-server
ExecStartPre=/bin/sleep 15
ExecStart=/usr/bin/python3 /opt/jarvis-server/claude_bridge.py
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
SVC

systemctl enable jarvis-bridge

BRIDGE_CHROOT

ok "Claude bridge installed."

# ── SSH hardening + Mac access config ─────────────────
log "Configuring SSH for Mac access..."
chroot "$TARGET" /bin/bash << 'SSH_CHROOT'
cat > /etc/ssh/sshd_config.d/jarvis.conf << 'SSH'
# JARVIS Server — SSH config
PermitRootLogin yes
PasswordAuthentication yes
PubkeyAuthentication yes
AllowTcpForwarding yes
X11Forwarding no
PrintMotd yes
SSH

# MOTD greeting
cat > /etc/motd << 'MOTD'

  ╔══════════════════════════════════════════╗
  ║   J.A.R.V.I.S. INFERENCE SERVER         ║
  ║   Ollama API  →  :11434                  ║
  ║   Claude API  →  :8099                   ║
  ╚══════════════════════════════════════════╝
  Welcome back, sir.

MOTD

SSH_CHROOT

# ── Firewall ──────────────────────────────────────────
chroot "$TARGET" /bin/bash << 'FW_CHROOT'
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp    comment "SSH"
ufw allow 11434/tcp comment "Ollama"
ufw allow 8099/tcp  comment "JARVIS bridge"
ufw --force enable
FW_CHROOT

ok "Firewall configured."

# ── Unmount chroot ────────────────────────────────────
log "Cleaning up mounts..."
for d in run sys proc dev/pts dev; do
    umount -l "$TARGET/$d" 2>/dev/null || true
done
umount "$TARGET/boot/efi"
umount "$TARGET"
ok "All done."

# ════════════════════════════════════════════════════════
# DONE
# ════════════════════════════════════════════════════════
BOARD_IP=$(ip -4 addr show | grep -oP '(?<=inet\s)\d+(\.\d+){3}' \
           | grep -v 127 | head -1)

echo ""
echo -e "${GREEN}${BOLD}══════════════════════════════════════════════════════${NC}"
echo -e "${GREEN}${BOLD}  BOARD 1 SETUP COMPLETE${NC}"
echo -e "${GREEN}${BOLD}══════════════════════════════════════════════════════${NC}"
echo ""
echo -e "  Current IP    : ${CYAN}${BOARD_IP:-<check after reboot>}${NC}"
echo -e "  Ollama port   : ${CYAN}11434${NC}"
echo -e "  Bridge port   : ${CYAN}8099${NC}"
echo -e "  SSH user      : ${CYAN}jarvis${NC}  password: ${CYAN}jarvis123${NC}"
echo -e "  Root password : ${CYAN}jarvis123${NC}"
echo ""
echo -e "${YELLOW}  ★ IMPORTANT — On first boot, Ollama must download llama3.2:3b${NC}"
echo -e "${YELLOW}    Run: ollama pull llama3.2:3b${NC}"
echo -e "${YELLOW}    (Takes ~5 min, needs internet, ~2GB download)${NC}"
echo ""
echo -e "${YELLOW}  ★ Write down the IP address printed above.${NC}"
echo -e "${YELLOW}    You need it for Board 2 setup.${NC}"
echo ""
echo -e "  Remove USB drive, then type:  ${CYAN}reboot${NC}"
echo ""
