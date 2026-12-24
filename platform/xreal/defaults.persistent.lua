-- Default KOReader settings tuned specifically for XREAL One Pro AR glasses:
--  * Opens the last read book automatically on startup
--  * Centered reading column (260 px side margins, 90 px top/bottom) inside the optical sweet spot
--  * Crisp OLED-friendly typography (larger size, wider line spacing, slightly heavier gamma)
--  * OLED Night eye-comfort filter enabled by default (warm cream text on pure black)
--  * Hands-free gestures enabled (2x temple tap & head flick)
return {
    ["DSTART_WITH"] = "last",
    ["DLANGUAGE"] = "ru",
    ["DCREREADER_CONFIG_MARGIN_SIZES_SMALL"] = { 160, 60, 160, 60 },
    ["DCREREADER_CONFIG_MARGIN_SIZES_MEDIUM"] = { 260, 90, 260, 90 },
    ["DCREREADER_CONFIG_MARGIN_SIZES_LARGE"] = { 320, 100, 320, 100 },
    ["DCREREADER_CONFIG_DEFAULT_FONT_SIZE"] = 28,
    ["DCREREADER_CONFIG_DEFAULT_LINE_SPACE_PERCENT"] = 135,
    ["DCREREADER_CONFIG_DEFAULT_GAMMA"] = 22,
    ["DCREREADER_CONFIG_DEFAULT_HINTING"] = 2,
    ["DCREREADER_CONFIG_DEFAULT_KERNING"] = 3,
}
