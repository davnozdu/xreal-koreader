#!/bin/sh
# Launcher script for KOReader on XREAL One Pro.
set -e

HERE=$(cd "$(dirname "$0")" && pwd)
cd "$HERE"

export XREAL_DEVICE=1
export KOREADER_DIR="$HERE"
export HOME="${HOME:-/media_data}"
export LD_LIBRARY_PATH="$HERE/libs:/usr/lib:/lib:${LD_LIBRARY_PATH:-}"
export LC_ALL=C

# /media_data is a 2 GB partition. When it is not mounted, the folder is on the small root
# file system: use /usrdata then, and never refuse to start because of a folder.
if grep -q " /media_data " /proc/mounts; then DATA=/media_data; else DATA=/usrdata; fi
export XREAL_BOOKS="$DATA/books"
mkdir -p "$DATA/books" "$DATA/fonts" "$HERE/settings" || true

# Own .ttf/.otf fonts: a link inside KOReader's fonts directory
if [ -d "$HERE/fonts" ]; then
    ln -sfn "$DATA/fonts" "$HERE/fonts/custom" 2>/dev/null || true
fi

if [ ! -f "$HERE/settings.reader.lua" ]; then
    cat > "$HERE/settings.reader.lua" <<EOF
return {
    ["start_with"] = "last",
    ["home_dir"] = "$DATA/books",
    ["language"] = "ru",
    ["quickstart_shown_version"] = 9999999999,
    ["color_rendering"] = true,
    ["auto_save_settings_interval_minutes"] = 1,
    ["copt_h_page_margins"] = { 80, 80 },
    ["copt_t_page_margin"] = 40,
    ["copt_b_page_margin"] = 40,
    ["copt_font_size"] = 16,
    ["copt_line_spacing"] = 135,
    ["copt_font_gamma"] = 22,
    ["copt_font_hinting"] = 2,
    ["copt_render_dpi"] = 160,
    ["kopt_trim_page"] = 1,
    ["xreal_color_filter"] = 0,
    ["xreal_tap_enabled"] = true,
    ["xreal_head_enabled"] = false,
    ["xreal_head_sens"] = 1,
    ["xreal_auto_turn_sec"] = 0,
    ["xreal_wear_pause"] = true,
    ["footer"] = {
        ["all_at_once"] = true,
        ["auto_refresh_time"] = true,
        ["chapter_progress"] = true,
        ["page_progress"] = true,
        ["pages_left"] = true,
        ["percentage"] = true,
        ["time"] = true,
        ["disable_progress_bar"] = false,
        ["height_factor"] = 0.6,
        ["text_font_size"] = 13,
    },
}
EOF
fi

# Exit code 85: restart into the last book (after changing the window size),
# 86: restart into the book list.
while true; do
    set +e
    "$HERE/luajit" "$HERE/reader.lua" "$@"
    rc=$?
    set -e
    case "$rc" in
        85) set -- ;;
        86) set -- "$XREAL_BOOKS" ;;
        *) exit "$rc" ;;
    esac
done
