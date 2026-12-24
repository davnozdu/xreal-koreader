#!/bin/sh
# Установка KOReader на очки XREAL One Pro (запускать на очках от root).
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
PKG=/usrdata/opt/packages/koreader

if grep -q " /media_data " /proc/mounts; then DATA=/media_data; else DATA=/usrdata; fi
mkdir -p "$PKG" "$DATA/books" "$DATA/fonts"
[ "$HERE" = "$PKG" ] || cp -af "$HERE"/* "$PKG/"
chmod +x "$PKG/koreader.sh" "$PKG/luajit"

if [ -x /usrdata/opt/lib/scan_apps.sh ]; then
    /usrdata/opt/lib/scan_apps.sh
fi
sync
echo "KOReader установлен: меню лаунчера -> KOReader"
echo "Книги и комиксы кладите в $DATA/books, свои шрифты в $DATA/fonts"
