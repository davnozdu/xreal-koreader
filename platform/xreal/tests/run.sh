#!/bin/bash
# Drives a built package on any aarch64 Linux without the glasses.
#   run.sh PACKAGE_DIR OUTPUT_DIR [buttons|scroll]     (both by default; scroll measures speed)
set -u
PKG=$(cd "$1" && pwd); mkdir -p "$2"; OUT=$(cd "$2" && pwd); HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d); mkdir -p "$WORK/books"
python3 "$HERE/make_books.py" "$WORK/books" || exit 1
gcc -O2 -Wall -shared -fPIC -o "$WORK/fake_display.so" "$HERE/fake_display.c" -lpthread || exit 1
export FAKE_DISPLAY="$WORK/fake_display.so" TEST_OUT="$OUT" XREAL_DEVICE=1 LC_ALL=C HOME="$WORK"
export XREAL_TEST_HOOK="$HERE/scenario.lua" XREAL_BOOKS="$WORK/books"
phase() ( # name expected-exit view extra-settings file
    # every phase has its own books and its own copy of the program (hard links): they run side by side
    P="$WORK/$1"; cp -al "$PKG" "$P" 2>/dev/null || cp -a "$PKG" "$P"
    cp -r "$WORK/books" "$WORK/books-$1"
    export TEST_PHASE=$1 HOME="$WORK/books-$1" XREAL_BOOKS="$WORK/books-$1" LD_LIBRARY_PATH="$P/libs"
    if [ "$3" = - ]; then unset XREAL_VIEW_MODE; else export XREAL_VIEW_MODE=$3; fi
    rm -rf "$P"/settings.reader.lua* "$P"/docsettings "$P"/history.lua
    sed -n "/<<EOF/,/^EOF/p" "$P/koreader.sh" | sed '1d;$d' | sed "s#\$DATA/books#$XREAL_BOOKS#; s#^}#    $4\n}#" > "$P/settings.reader.lua"
    (cd "$P" && LD_PRELOAD="$FAKE_DISPLAY" timeout 120 ./luajit reader.lua "$XREAL_BOOKS/$5") > "$OUT/$1.log" 2>&1
    rc=$?
    if [ $rc -ne "$2" ]; then echo "FAIL $1: exit $rc, expected $2"; tail -30 "$OUT/$1.log"; else echo "PASS $1"; grep "^TEST" "$OUT/$1.log"; fi
)
CONF=/usrdata/opt/packages/koreader/xreal_view.conf; rm -f $CONF
part=${3:-all}
{
    if [ $part != scroll ]; then
        phase book 0 0 '' book.epub &
        phase wear 0 0 '' book.epub &
        { phase wide 0 1 '' book.epub; phase files 0 0 '' ''; } &
        { phase comic 0 2 '["xreal_scroll_pps"] = 60,' comic.cbz; phase exit 0 0 '' book.epub; } &
        { phase keyboard 0 0 '' book.epub; phase window 85 - '' book.epub; rm -f $CONF; phase filewindow 86 - '' ''; rm -f $CONF; } &
        wait
    fi
    [ $part = buttons ] || phase scroll 0 0 '' book.epub
} | tee "$OUT/result.txt"
fail=0; grep -q "^FAIL" "$OUT/result.txt" && fail=1
case $part in scroll) want=1 ;; buttons) want=9 ;; *) want=10 ;; esac
[ "$(grep -c "^PASS" "$OUT/result.txt")" = $want ] || fail=1
for f in "$OUT"/*.ppm; do python3 -c 'import sys;from PIL import Image;Image.open(sys.argv[1]).save(sys.argv[1][:-3]+"png")' "$f" && rm "$f"; done
exit $fail
