#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

echo "============================================================"
echo "  TikTok Live Chat Overlay + Cloudflare Quick Tunnel"
echo "============================================================"
echo

PYTHON_BIN="python3"
if ! command -v "$PYTHON_BIN" >/dev/null 2>&1; then
  PYTHON_BIN="python"
fi

if ! command -v "$PYTHON_BIN" >/dev/null 2>&1; then
  echo "[ERROR] Python 3 was not found in PATH."
  exit 1
fi

if ! "$PYTHON_BIN" -c "import fastapi, uvicorn, TikTokLive" >/dev/null 2>&1; then
  echo "[ERROR] Missing Python dependencies."
  echo "Run: pip install -r requirements.txt"
  exit 1
fi

if ! command -v cloudflared >/dev/null 2>&1; then
  echo "[ERROR] cloudflared was not found in PATH."
  echo "macOS:  brew install cloudflared"
  echo "Linux:  https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/"
  exit 1
fi

SERVER_PID=""
cleanup() {
  echo
  echo "Shutting down local overlay server..."
  if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

echo "[1/2] Starting local overlay server on http://localhost:8000 ..."
"$PYTHON_BIN" server.py "$@" &
SERVER_PID=$!

sleep 2

echo "[2/2] Starting Cloudflare Quick Tunnel..."
echo
echo "  Local preview:     http://localhost:8000"
echo "  Send test message: http://localhost:8000/test"
echo
echo "  Copy the https://<random>.trycloudflare.com URL below and paste it into:"
echo "  TikTok Live Studio -> Add Source -> Link"
echo "  Press Ctrl+C to stop both the tunnel and the local server."
echo

cloudflared tunnel --url http://localhost:8000 2>&1 | while IFS= read -r line; do
  echo "$line"
  if [[ "$line" =~ (https://[a-zA-Z0-9-]+\.trycloudflare\.com) ]]; then
    URL="${BASH_REMATCH[1]}"
    echo
    echo "============================================================"
    echo "  TIKTOK LIVE STUDIO LINK URL:"
    echo "  $URL"
    echo "============================================================"
    echo
  fi
done
