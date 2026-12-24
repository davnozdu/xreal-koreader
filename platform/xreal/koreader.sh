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

mkdir -p /media_data/books /media_data/fonts "$HERE/settings"

# Expose /media_data/fonts inside KOReader's fonts directory so custom .ttf/.otf work automatically
if [ -d "$HERE/resources/fonts" ] && [ ! -e "$HERE/resources/fonts/custom" ]; then
    ln -s /media_data/fonts "$HERE/resources/fonts/custom" 2>/dev/null || true
fi

if [ ! -f "$HERE/settings.reader.lua" ]; then
    cat > "$HERE/settings.reader.lua" <<'EOF'
return {
    ["start_with"] = "last",
    ["home_dir"] = "/media_data/books",
    ["language"] = "ru",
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
    ["xreal_head_enabled"] = true,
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

# Exit code 85 requests a clean in-place restart (e.g., after switching 1120x920 <-> 1560x980)
while true; do
    set +e
    "$HERE/luajit" "$HERE/reader.lua" "$@"
    rc=$?
    set -e
    if [ "$rc" -ne 85 ]; then
        exit "$rc"
    fi
    # On restart, reopen the last book automatically (drop initial CLI args)
    set --
done
