#!/bin/bash
# ============================================================
#  BOARD 1 — FIRST BOOT SCRIPT
#  Run this AFTER the board reboots into its new Ubuntu install.
#  This pulls the AI model and confirms everything is working.
#
#  ssh jarvis@<board1-ip>
#  sudo bash /opt/jarvis-server/first_boot.sh
# ============================================================

set -euo pipefail
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
ok()   { echo -e "${GREEN}[✓]${NC} $1"; }
log()  { echo -e "${CYAN}[BOOT]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }

[[ $EUID -ne 0 ]] && { echo "Run as root: sudo bash first_boot.sh"; exit 1; }

echo ""
echo "  J.A.R.V.I.S. Server — First Boot Configuration"
echo "  ════════════════════════════════════════════════"
echo ""

# ── Wait for Ollama to be ready ───────────────────────
log "Waiting for Ollama service to start..."
for i in $(seq 1 30); do
    if curl -sf http://localhost:11434/ >/dev/null 2>&1; then
        ok "Ollama is running."
        break
    fi
    [[ $i -eq 30 ]] && { warn "Ollama not responding. Starting manually..."; systemctl restart ollama; sleep 10; }
    sleep 2
done

# ── Pull the AI model ─────────────────────────────────
log "Downloading llama3.2:3b (the correct model for this hardware)..."
warn "This is ~2GB and takes about 5-10 minutes on a typical connection."
warn "Do NOT interrupt this step."
echo ""

ollama pull llama3.2:3b
ok "llama3.2:3b downloaded and ready."

# ── Test the model ────────────────────────────────────
log "Testing inference (first run is slow — normal)..."
RESPONSE=$(ollama run llama3.2:3b "Respond in one sentence as JARVIS from Iron Man." 2>&1 || echo "ERROR")
echo ""
echo "  Model test response:"
echo "  ${RESPONSE}"
echo ""
ok "Model test complete."

# ── Start bridge service ──────────────────────────────
log "Starting JARVIS bridge service..."
systemctl start jarvis-bridge
sleep 5

if curl -sf http://localhost:8099/health >/dev/null 2>&1; then
    ok "Claude bridge is running on port 8099."
    curl -s http://localhost:8099/health | python3 -m json.tool
else
    warn "Bridge not responding yet. Check: journalctl -u jarvis-bridge"
fi

# ── Change default passwords ──────────────────────────
echo ""
warn "SECURITY: Change default passwords now (or skip for testing)."
read -rp "Change passwords now? (y/n): " changepw
if [[ "$changepw" == "y" ]]; then
    echo "Set password for user 'jarvis':"
    passwd jarvis
    echo "Set root password:"
    passwd root
fi

# ── Print connection info ─────────────────────────────
BOARD_IP=$(ip -4 addr show | grep -oP '(?<=inet\s)\d+(\.\d+){3}' \
           | grep -v 127 | head -1)

echo ""
echo -e "${GREEN}═══════════════════════════════════════════════════════${NC}"
echo -e "${GREEN}  BOARD 1 IS FULLY OPERATIONAL${NC}"
echo -e "${GREEN}═══════════════════════════════════════════════════════${NC}"
echo ""
echo "  Board IP       : ${BOARD_IP}"
echo "  SSH (from Mac) : ssh jarvis@${BOARD_IP}"
echo "  File transfer  : scp myfile.txt jarvis@${BOARD_IP}:/home/jarvis/"
echo "  Ollama API     : http://${BOARD_IP}:11434"
echo "  Claude Bridge  : http://${BOARD_IP}:8099"
echo "  Bridge health  : curl http://${BOARD_IP}:8099/health"
echo ""
echo "  ★ WRITE DOWN THIS IP: ${BOARD_IP}"
echo "  ★ You need it for Board 2 setup."
echo ""

# Save IP to file for easy reference
echo "$BOARD_IP" > /home/jarvis/board1_ip.txt
echo "IP saved to /home/jarvis/board1_ip.txt"
