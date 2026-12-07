#!/usr/bin/env bash
# Copy the plugin to a Kindle's KOReader over SSH (Dropbear).
# Usage: KINDLE_HOST=192.168.x.x [KINDLE_PORT=2222] ./scripts/deploy.sh
set -euo pipefail
HOST="${KINDLE_HOST:?Please set KINDLE_HOST, e.g. KINDLE_HOST=192.168.1.50 ./scripts/deploy.sh}"
PORT="${KINDLE_PORT:-2222}"
SRC="$(cd "$(dirname "$0")/../plugin/qidian.koplugin" && pwd)"
ssh -p "$PORT" root@"$HOST" 'mkdir -p /mnt/us/koreader/plugins/qidian.koplugin'
COPYFILE_DISABLE=1 tar -C "$SRC" -cf - . | ssh -p "$PORT" root@"$HOST" 'tar -C /mnt/us/koreader/plugins/qidian.koplugin -xf -'
echo "deployed to $HOST; restart KOReader"
