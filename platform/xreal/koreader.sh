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

mkdir -p /usrdata/books "$HERE/settings"

# Seed first-run settings tuned for XREAL One Pro optics (open last book,
# centered margins, OLED night filter, hands-free gestures) without overwriting
# user preferences on subsequent launches.
if [ ! -f "$HERE/settings.reader.lua" ]; then
    cat > "$HERE/settings.reader.lua" <<'EOF'
return {
    ["start_with"] = "last",
    ["home_dir"] = "/usrdata/books",
    ["language"] = "ru",
    ["copt_h_page_margins"] = { 260, 260 },
    ["copt_t_page_margin"] = 90,
    ["copt_b_page_margin"] = 90,
    ["copt_font_size"] = 28,
    ["copt_line_spacing"] = 135,
    ["copt_font_gamma"] = 22,
    ["copt_font_hinting"] = 2,
    ["copt_render_dpi"] = 160,
    ["kopt_trim_page"] = 1,
    ["xreal_color_filter"] = 0,
    ["xreal_tap_enabled"] = true,
    ["xreal_head_enabled"] = true,
    ["xreal_head_sens"] = 1,
}
EOF
fi

exec "$HERE/luajit" "$HERE/reader.lua" "$@"
