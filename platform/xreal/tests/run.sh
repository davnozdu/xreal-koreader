#!/bin/bash
# Drives a built package on any aarch64 Linux without the glasses.
#   run.sh PACKAGE_DIR OUTPUT_DIR
set -u
PKG=$(cd "$1" && pwd); mkdir -p "$2"; OUT=$(cd "$2" && pwd); HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d); mkdir -p "$WORK/books"
python3 "$HERE/make_books.py" "$WORK/books" || exit 1
gcc -O2 -Wall -shared -fPIC -o "$WORK/fake_display.so" "$HERE/fake_display.c" -lpthread || exit 1
export FAKE_DISPLAY="$WORK/fake_display.so" TEST_OUT="$OUT" XREAL_DEVICE=1 LC_ALL=C HOME="$WORK"
export XREAL_TEST_HOOK="$HERE/scenario.lua" XREAL_BOOKS="$WORK/books" LD_LIBRARY_PATH="$PKG/libs"
fail=0
phase() { # name expected-exit view extra-settings file
    export TEST_PHASE=$1
    if [ "$3" = - ]; then unset XREAL_VIEW_MODE; else export XREAL_VIEW_MODE=$3; fi
    rm -rf "$PKG"/settings.reader.lua* "$PKG"/docsettings "$PKG"/history.lua "$WORK"/books/*.sdr
    sed -n "/<<EOF/,/^EOF/p" "$PKG/koreader.sh" | sed '1d;$d' | sed "s#\$DATA/books#$WORK/books#; s#^}#    $4\n}#" > "$PKG/settings.reader.lua"
    (cd "$PKG" && LD_PRELOAD="$FAKE_DISPLAY" timeout 180 ./luajit reader.lua "$5") > "$OUT/$1.log" 2>&1
    rc=$?
    grep TEST "$OUT/$1.log"
    if [ $rc -ne "$2" ]; then echo "FAIL $1: exit $rc, expected $2"; tail -40 "$OUT/$1.log"; fail=1; else echo "PASS $1"; fi
}
phase book 0 0 '' "$WORK/books/book.epub"
phase scroll 0 0 '' "$WORK/books/book.epub"
phase wide 0 1 '' "$WORK/books/book.epub"
phase comic 0 2 '["xreal_scroll_pps"] = 60,' "$WORK/books/comic.cbz"
phase files 0 0 '' "$WORK/books"
phase keyboard 0 0 '' "$WORK/books/book.epub"
phase exit 0 0 '' "$WORK/books/book.epub"
phase window 85 - '' "$WORK/books/book.epub"
phase filewindow 86 - '' "$WORK/books"
rm -f /usrdata/opt/packages/koreader/xreal_view.conf
for f in "$OUT"/*.ppm; do python3 -c 'import sys;from PIL import Image;Image.open(sys.argv[1]).save(sys.argv[1][:-3]+"png")' "$f" && rm "$f"; done
exit $fail
