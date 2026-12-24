#!/bin/sh
# Установка KOReader на очки XREAL One Pro (запускать на очках от root).
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
PKG=/usrdata/opt/packages/koreader

mkdir -p "$PKG" /usrdata/books
cp -af "$HERE"/* "$PKG/"
chmod +x "$PKG/koreader.sh" "$PKG/luajit"

if [ -x /usrdata/opt/lib/scan_apps.sh ]; then
    /usrdata/opt/lib/scan_apps.sh
fi
sync
echo "KOReader установлен: меню лаунчера -> KOReader"
echo "Книги и комиксы кладите в /usrdata/books"
