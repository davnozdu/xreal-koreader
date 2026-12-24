#!/bin/sh
# Launcher script for KOReader on XREAL One Pro.
set -e

HERE=$(cd "$(dirname "$0")" && pwd)
cd "$HERE"

export XREAL_DEVICE=1
export KOREADER_DIR="$HERE"
export HOME="${HOME:-/usrdata}"
export LD_LIBRARY_PATH="$HERE/libs:/usr/lib:/lib:${LD_LIBRARY_PATH:-}"
export LC_ALL=C

mkdir -p /usrdata/books

exec "$HERE/luajit" "$HERE/reader.lua" "$@"
