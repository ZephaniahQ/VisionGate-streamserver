#!/bin/bash

# ── Config ─────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MEDIAMTX_BIN="$SCRIPT_DIR/mediamtx"
MEDIAMTX_CFG="$SCRIPT_DIR/mediamtx.yml"
HLS_PORT=8888
RTSP_PORT=8554

# ── Cleanup on exit ────────────────────────────────────────────
cleanup() {
  echo ""
  echo "▸ Shutting down..."
  [ -n "$MEDIAMTX_PID" ] && kill "$MEDIAMTX_PID" 2>/dev/null
  [ -n "$NGROK_PID" ]    && kill "$NGROK_PID"    2>/dev/null
  echo "  ✓ Done"
  exit 0
}
trap cleanup SIGINT SIGTERM

# ── Header ─────────────────────────────────────────────────────
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  VisionGate — Camera Stream Server"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# ── Start MediaMTX ─────────────────────────────────────────────
echo "▸ Starting MediaMTX..."
"$MEDIAMTX_BIN" "$MEDIAMTX_CFG" > /tmp/mediamtx.log 2>&1 &
MEDIAMTX_PID=$!

# Wait for stream to come online
echo "  Waiting for camera stream..."
for i in $(seq 1 20); do
  if grep -q "stream is available and online" /tmp/mediamtx.log 2>/dev/null; then
    echo "  ✓ Camera stream online"
    break
  fi
  if ! kill -0 "$MEDIAMTX_PID" 2>/dev/null; then
    echo "  ✗ MediaMTX crashed. Log:"
    cat /tmp/mediamtx.log
    exit 1
  fi
  sleep 1
done

# ── Start ngrok ────────────────────────────────────────────────
echo "▸ Starting ngrok tunnels..."

# Write ngrok config for two tunnels
cat > /tmp/ngrok_visiongate.yml << EOF
version: "3"
agent:
  authtoken: $(grep authtoken ~/.config/ngrok/ngrok.yml | awk '{print $2}')

tunnels:
  hls:
    proto: http
    addr: $HLS_PORT
  rtsp:
    proto: tcp
    addr: $RTSP_PORT
EOF

ngrok start --all --config /tmp/ngrok_visiongate.yml > /tmp/ngrok.log 2>&1 &
NGROK_PID=$!

# Wait for ngrok API to be ready
echo "  Waiting for ngrok..."
for i in $(seq 1 15); do
  if curl -s http://localhost:4040/api/tunnels > /dev/null 2>&1; then
    break
  fi
  sleep 1
done

# Parse tunnel URLs from ngrok API
sleep 1
TUNNELS=$(curl -s http://localhost:4040/api/tunnels)

HLS_URL=$(echo "$TUNNELS" | python3 -c "
import sys, json
data = json.load(sys.stdin)
for t in data.get('tunnels', []):
    if t.get('name') == 'hls':
        print(t['public_url'].replace('http://', 'https://'))
        break
" 2>/dev/null)

RTSP_URL=$(echo "$TUNNELS" | python3 -c "
import sys, json
data = json.load(sys.stdin)
for t in data.get('tunnels', []):
    if t.get('name') == 'rtsp':
        print(t['public_url'].replace('tcp://', 'rtsp://'))
        break
" 2>/dev/null)

# ── Print URLs ─────────────────────────────────────────────────
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Public URLs"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "  HLS stream  (→ paste into React frontend):"
echo "  ${HLS_URL}/camera/index.m3u8"
echo ""
echo "  RTSP stream (→ paste into Colab):"
echo "  ${RTSP_URL}/ISAPI/Streaming/Channels/101"
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Press Ctrl+C to stop everything"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

# ── Keep alive ─────────────────────────────────────────────────
wait $MEDIAMTX_PID
