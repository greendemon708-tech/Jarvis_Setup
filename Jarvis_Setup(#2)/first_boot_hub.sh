#!/bin/bash
# ============================================================
#  BOARD 2 — FIRST BOOT SCRIPT
#  Run after reboot into new Ubuntu:
#  ssh jarvis@<hub-ip>
#  sudo bash /opt/jarvis/first_boot_hub.sh
# ============================================================

set -euo pipefail
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
ok()   { echo -e "${GREEN}[✓]${NC} $1"; }
log()  { echo -e "${CYAN}[HUB-BOOT]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }

[[ $EUID -ne 0 ]] && { echo "Run as root: sudo bash first_boot_hub.sh"; exit 1; }

source /opt/jarvis/.env 2>/dev/null || true

echo ""
echo "  J.A.R.V.I.S. Hub — First Boot"
echo "  ═══════════════════════════════"
echo ""

# ── Detect audio devices ──────────────────────────────
log "Scanning audio devices..."
echo ""
echo "  Sound cards found:"
aplay -l 2>/dev/null | grep "^card" || echo "  (none yet — check USB mic is plugged in)"
echo ""
echo "  Microphones found:"
arecord -l 2>/dev/null | grep "^card" || echo "  (none yet)"
echo ""

# ── Detect RealSense ──────────────────────────────────
log "Checking Intel RealSense D415..."
if command -v rs-enumerate-devices &>/dev/null; then
    rs-enumerate-devices 2>/dev/null | grep -i "D415" \
        && ok "RealSense D415 detected." \
        || warn "D415 not detected. Ensure it is in a USB 3.0 port (blue connector)."
else
    warn "rs-enumerate-devices not found. RealSense SDK may need a reboot to activate."
fi

# ── Test Board 1 connectivity ─────────────────────────
log "Testing connection to Ollama server (Board 1)..."
BOARD1_IP="${BOARD1_IP:-192.168.1.100}"
if curl -sf "http://${BOARD1_IP}:8099/health" >/dev/null 2>&1; then
    ok "Board 1 (${BOARD1_IP}:8099) reachable."
    curl -s "http://${BOARD1_IP}:8099/health" | python3 -m json.tool
else
    warn "Cannot reach Board 1 at ${BOARD1_IP}."
    warn "Make sure Board 1 is powered on and on the same network."
    warn "Update BOARD1_IP in /opt/jarvis/.env when ready."
fi

# ── Test audio playback ───────────────────────────────
log "Testing projector speaker (you should hear a tone)..."
speaker-test -t sine -f 440 -D default -l 1 2>/dev/null || \
    aplay /usr/share/sounds/alsa/Front_Left.wav 2>/dev/null || \
    warn "Audio test failed — check HDMI connection to projector"

# ── Test TTS ──────────────────────────────────────────
log "Testing JARVIS voice (espeak)..."
espeak-ng -s 155 -p 40 -v en-gb \
    "Good morning. All systems nominal, sir." 2>/dev/null || \
    warn "espeak-ng TTS test failed. Check audio output."

# ── ALSA card index detection and .env update ─────────
log "Auto-detecting USB microphone card index..."
USB_MIC_CARD=$(arecord -l 2>/dev/null | grep -i "usb" | head -1 | grep -oP 'card \K[0-9]+' || echo "1")
log "USB mic detected on ALSA card $USB_MIC_CARD"

# Update asound.conf with correct card number
sed -i "s/card 1/card $USB_MIC_CARD/g" /etc/asound.conf 2>/dev/null || true
ok "ALSA config updated for USB mic (card $USB_MIC_CARD)."

# ── Start services ────────────────────────────────────
log "Starting JARVIS services..."
systemctl start jarvis-hub 2>/dev/null || warn "jarvis-hub failed to start — check: journalctl -u jarvis-hub"

# ── Confirm ───────────────────────────────────────────
HUB_IP=$(ip -4 addr show | grep -oP '(?<=inet\s)\d+(\.\d+){3}' \
         | grep -v 127 | head -1)

echo ""
echo -e "${GREEN}══════════════════════════════════════════════════════${NC}"
echo -e "${GREEN}  BOARD 2 (JARVIS HUB) IS READY${NC}"
echo -e "${GREEN}══════════════════════════════════════════════════════${NC}"
echo ""
echo "  Hub IP (from Mac):  ${HUB_IP}"
echo "  SSH:                ssh jarvis@${HUB_IP}"
echo "  Files (Mac→Hub):    scp myfile.txt jarvis@${HUB_IP}:/home/jarvis/"
echo "  Files (Hub→Mac):    scp jarvis@${HUB_IP}:/home/jarvis/file.txt ~/Desktop/"
echo ""
echo "  JARVIS logs:        journalctl -u jarvis-hub -f"
echo "  Edit config:        nano /opt/jarvis/.env"
echo "  Restart JARVIS:     systemctl restart jarvis-hub"
echo ""
echo "  Say 'Jarvis' + any command to begin."
echo ""
echo "$HUB_IP" > /home/jarvis/hub_ip.txt
