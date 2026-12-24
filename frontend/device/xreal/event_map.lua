-- XREAL One Pro temple buttons (/dev/input/event0) + standard USB/BT keyboards & clickers.
-- Volume buttons (+) / (-) act as Up/Down in menus AND Prev/Next page while reading
-- (via plugins/xreal.koplugin/main.lua).
return {
    -- XREAL One Pro temple buttons
    [103] = "Up",       -- "+" button (Menu: Up / Book: Previous page)
    [108] = "Down",     -- "-" button (Menu: Down / Book: Next page)
    [373] = "Press",    -- Center "X" / Mode button (OK / Select / Open menu in book)
    [431] = "Back",     -- "ALT" button (Back / Close / Main menu)

    -- Standard keyboards / Bluetooth page-turners / AirMouse keys
    [1]   = "Back",     -- KEY_ESC
    [28]  = "Press",    -- KEY_ENTER
    [57]  = "RPgFwd",   -- KEY_SPACE
    [104] = "LPgBack",  -- KEY_PAGEUP
    [105] = "Left",     -- KEY_LEFT
    [106] = "Right",    -- KEY_RIGHT
    [109] = "RPgFwd",   -- KEY_PAGEDOWN
    [114] = "RPgFwd",   -- KEY_VOLUMEDOWN
    [115] = "LPgBack",  -- KEY_VOLUMEUP
    [139] = "Menu",     -- KEY_MENU
    [158] = "Back",     -- KEY_BACK
}
