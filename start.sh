#!/bin/bash

# ── Config ─────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MEDIAMTX_BIN="$SCRIPT_DIR/mediamtx"
MEDIAMTX_CFG="$SCRIPT_DIR/mediamtx.yml"
WEBRTC_PORT=8889
RTSP_PORT=8554
SERVEO_KEY="$HOME/.ssh/serveo_key"
WEBRTC_DOMAIN="visiongate-whep.serveousercontent.com"
SUPABASE_URL="https://ekenepjdjhsutkwbvcch.supabase.co"
SUPABASE_KEY="eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImVrZW5lcGpkamhzdXRrd2J2Y2NoIiwicm9sZSI6ImFub24iLCJpYXQiOjE3NzQ1ODIyMDEsImV4cCI6MjA5MDE1ODIwMX0.iFXYc6uTyHJZltboGAQtBn0qyDPzRZHkLHxYfDQBZwg"

# ── Cleanup on exit ────────────────────────────────────────────
cleanup() {
  echo ""
  echo "▸ Shutting down..."
  [ -n "$MEDIAMTX_PID" ]    && kill "$MEDIAMTX_PID"    2>/dev/null
  [ -n "$NGROK_PID" ]       && kill "$NGROK_PID"       2>/dev/null
  [ -n "$SERVEO_WHEP_PID" ] && kill "$SERVEO_WHEP_PID" 2>/dev/null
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

# ── Start serveo tunnel for WebRTC (WHEP) ──────────────────────
echo "▸ Starting serveo tunnel for WebRTC..."
ssh -i "$SERVEO_KEY" \
    -o StrictHostKeyChecking=no \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -R "${WEBRTC_DOMAIN}:80:localhost:${WEBRTC_PORT}" \
    -N \
    serveo.net &
SERVEO_WHEP_PID=$!

sleep 4
if ! kill -0 "$SERVEO_WHEP_PID" 2>/dev/null; then
  echo "  ✗ Serveo WHEP tunnel failed to start"
  exit 1
fi
echo "  ✓ Serveo WHEP tunnel established"

# ── Start ngrok for RTSP ───────────────────────────────────────
echo "▸ Starting ngrok tunnel for RTSP..."

cat > /tmp/ngrok_visiongate.yml << EOF
version: "3"
agent:
  authtoken: $(grep authtoken ~/.config/ngrok/ngrok.yml | awk '{print $2}')

tunnels:
  rtsp:
    proto: tcp
    addr: $RTSP_PORT
EOF

ngrok start --all --config /tmp/ngrok_visiongate.yml > /tmp/ngrok.log 2>&1 &
NGROK_PID=$!

echo "  Waiting for ngrok..."
for i in $(seq 1 20); do
  if curl -s http://localhost:4040/api/tunnels 2>/dev/null | grep -q '"public_url"'; then
    break
  fi
  sleep 1
done

RTSP_URL=$(curl -s http://localhost:4040/api/tunnels | python3 -c "
import sys, json
data = json.load(sys.stdin)
for t in data.get('tunnels', []):
    if t.get('name') == 'rtsp':
        url = t['public_url'].replace('tcp://', 'rtsp://')
        print(url + '/camera')
        break
" 2>/dev/null)

if [ -z "$RTSP_URL" ]; then
  echo "  ✗ Failed to get RTSP URL from ngrok"
  cat /tmp/ngrok.log
  exit 1
fi
echo "  ✓ RTSP tunnel established"

# ── Push RTSP URL to Supabase ──────────────────────────────────
echo "▸ Pushing RTSP URL to Supabase..."
PUSH_RESULT=$(curl -s -o /dev/null -w "%{http_code}" -X PATCH \
  "${SUPABASE_URL}/rest/v1/stream_config?id=eq.1" \
  -H "apikey: ${SUPABASE_KEY}" \
  -H "Authorization: Bearer ${SUPABASE_KEY}" \
  -H "Content-Type: application/json" \
  -d "{\"rtsp_url\": \"${RTSP_URL}\"}")

if [ "$PUSH_RESULT" = "204" ]; then
  echo "  ✓ RTSP URL pushed to Supabase"
else
  echo "  ✗ Failed to push to Supabase (HTTP $PUSH_RESULT)"
  exit 1
fi

# ── Print URLs ─────────────────────────────────────────────────
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Public URLs"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "  WebRTC WHEP (static):"
echo "  https://${WEBRTC_DOMAIN}/camera/whep"
echo ""
echo "  RTSP stream (pushed to Supabase):"
echo "  ${RTSP_URL}"
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Press Ctrl+C to stop everything"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

# ── Keep alive ─────────────────────────────────────────────────
wait $MEDIAMTX_PID
