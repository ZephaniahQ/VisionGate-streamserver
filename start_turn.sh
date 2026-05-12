#!/bin/bash

# -- Config -----------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MEDIAMTX_BIN="$SCRIPT_DIR/mediamtx"
MEDIAMTX_CFG="$SCRIPT_DIR/mediamtx.yml"

WEBRTC_PORT=8889
WEBRTC_TCP_PORT=20755
RTSP_PORT=8554

# Ngrok TCP (Static - Hobby Tier)
NGROK_WEBRTC_ADDR="1.tcp.in.ngrok.io:20755"

# Serveo WHEP (Restored)
SERVEO_KEY="$HOME/.ssh/serveo_key"
WEBRTC_DOMAIN="visiongate-whep.serveousercontent.com"

SUPABASE_URL="https://ekenepjdjhsutkwbvcch.supabase.co"
SUPABASE_KEY="eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImVrZW5lcGpkamhzdXRrd2J2Y2NoIiwicm9sZSI6ImFub24iLCJpYXQiOjE3NzQ1ODIyMDEsImV4cCI6MjA5MDE1ODIwMX0.iFXYc6uTyHJZltboGAQtBn0qyDPzRZHkLHxYfDQBZwg"

# -- Parse args -------------------------------------------------
TEST_MODE=false
TEST_VIDEO=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --test)
      TEST_MODE=true
      TEST_VIDEO="$2"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1"
      echo "Usage: $0 [--test /path/to/video.mp4]"
      exit 1
      ;;
  esac
done

if $TEST_MODE; then
  if [ -z "$TEST_VIDEO" ] || [ ! -f "$TEST_VIDEO" ]; then
    echo "  x Video file not found or not specified for test mode."
    exit 1
  fi
fi

# -- Cleanup on exit --------------------------------------------
cleanup() {
  echo ""
  echo "> Shutting down..."
  [ -n "$FFMPEG_PID" ]      && kill "$FFMPEG_PID"      2>/dev/null
  [ -n "$MEDIAMTX_PID" ]    && kill "$MEDIAMTX_PID"    2>/dev/null
  [ -n "$NGROK_PID" ]       && kill "$NGROK_PID"       2>/dev/null
  [ -n "$SERVEO_WHEP_PID" ] && kill "$SERVEO_WHEP_PID" 2>/dev/null
  [ -n "$TEMP_CFG" ]        && rm -f "$TEMP_CFG"
  echo "  Done"
  exit 0
}
trap cleanup SIGINT SIGTERM

echo ""
echo "=================================================="
echo "  VisionGate -- Camera Stream Server"
if $TEST_MODE; then
  echo "  [TEST MODE]  $(basename "$TEST_VIDEO")"
fi
echo "=================================================="

# -- 1. Start MediaMTX ------------------------------------------
echo "> Starting MediaMTX..."

if $TEST_MODE; then
  TEMP_CFG="$(mktemp /tmp/mediamtx_XXXXXX.yml)"
  sed '/^paths:/,$d' "$MEDIAMTX_CFG" > "$TEMP_CFG"
  cat >> "$TEMP_CFG" << 'EOF'
paths:
  camera:
    source: publisher
  all_others:
EOF
  ACTIVE_CFG="$TEMP_CFG"
else
  ACTIVE_CFG="$MEDIAMTX_CFG"
fi

"$MEDIAMTX_BIN" "$ACTIVE_CFG" > /tmp/mediamtx.log 2>&1 &
MEDIAMTX_PID=$!

sleep 2
if ! kill -0 "$MEDIAMTX_PID" 2>/dev/null; then
  echo "  x MediaMTX crashed immediately. Log:"
  cat /tmp/mediamtx.log
  cleanup
fi

# -- 2. Push test video (if test mode) --------------------------
if $TEST_MODE; then
  echo "> Pushing test video via ffmpeg..."
  ffmpeg -re -stream_loop -1 -i "$TEST_VIDEO" -vcodec copy -acodec copy -f rtsp -rtsp_transport tcp "rtsp://localhost:${RTSP_PORT}/camera" > /tmp/ffmpeg_test.log 2>&1 &
  FFMPEG_PID=$!
  sleep 2
fi

# -- 3. Start serveo tunnel for WebRTC handshake (WHEP) ---------
echo "> Starting serveo tunnel for WebRTC handshake..."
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
  echo "  x Serveo WHEP tunnel failed to start"
  cleanup
fi
echo "  Serveo WHEP tunnel established"

# -- 4. Start ngrok tunnels (RTSP + WebRTC TCP) -----------------
echo "> Starting ngrok tunnels (RTSP + WebRTC TCP)..."

NGROK_AUTH=$(grep authtoken ~/.config/ngrok/ngrok.yml | awk '{print $2}')

cat > /tmp/ngrok_visiongate.yml << EOF
version: "3"
agent:
  authtoken: ${NGROK_AUTH}
tunnels:
  rtsp:
    proto: tcp
    addr: $RTSP_PORT
  webrtc:
    proto: tcp
    addr: $WEBRTC_TCP_PORT
    remote_addr: $NGROK_WEBRTC_ADDR
EOF

ngrok start --all --config /tmp/ngrok_visiongate.yml > /tmp/ngrok.log 2>&1 &
NGROK_PID=$!

echo "  Waiting for ngrok to initialize..."
for i in $(seq 1 20); do
  if curl -s http://localhost:4040/api/tunnels 2>/dev/null | grep -q '"public_url"'; then
    break
  fi
  sleep 1
done

# Grab the dynamic RTSP URL
RTSP_URL=$(curl -s http://localhost:4040/api/tunnels | python3 -c "import sys, json; print(next((t['public_url'].replace('tcp://', 'rtsp://') + '/camera' for t in json.load(sys.stdin).get('tunnels', []) if t['name'] == 'rtsp'), ''))" 2>/dev/null)

if [ -z "$RTSP_URL" ]; then
  echo "  x Failed to get dynamic RTSP URL from ngrok. Check /tmp/ngrok.log"
  cleanup
fi

# -- 5. Push RTSP URL to Supabase -------------------------------
echo "> Pushing RTSP URL to Supabase..."
PUSH_RESULT=$(curl -s -o /dev/null -w "%{http_code}" -X PATCH \
  "${SUPABASE_URL}/rest/v1/stream_config?id=eq.1" \
  -H "apikey: ${SUPABASE_KEY}" \
  -H "Authorization: Bearer ${SUPABASE_KEY}" \
  -H "Content-Type: application/json" \
  -d "{\"rtsp_url\": \"${RTSP_URL}\"}")

if [ "$PUSH_RESULT" = "204" ]; then
  echo "  RTSP URL pushed to Supabase"
else
  echo "  x Failed to push to Supabase (HTTP $PUSH_RESULT)"
fi

# -- Print URLs -------------------------------------------------
echo ""
echo "=================================================="
echo "  Public URLs & Routing Info"
echo "=================================================="
echo "  Route Cascade: UDP -> Ngrok TCP -> Metered TURN"
echo ""
echo "  WebRTC WHEP Handshake (Serveo, static):"
echo "  https://${WEBRTC_DOMAIN}/camera/whep"
echo ""
echo "  WebRTC Media TCP Fallback (Ngrok Static TCP):"
echo "  ${NGROK_WEBRTC_ADDR}"
echo ""
echo "  RTSP Stream (Ngrok Dynamic TCP):"
echo "  ${RTSP_URL}"
echo "=================================================="
echo "  Press Ctrl+C to stop everything"
echo "=================================================="
echo ""

# Keep alive
wait $MEDIAMTX_PID
