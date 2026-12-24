-- XREAL One Pro temple buttons (/dev/input/event0) + standard USB/BT keyboards & clickers.
return {
    -- XREAL One Pro temple buttons
    [103] = "Up",       -- "+" button (Up / Previous page)
    [108] = "Down",     -- "-" button (Down / Next page)
    [373] = "Press",    -- Center "X" / Mode button (OK / Select)
    [431] = "Back",     -- "ALT" button (Back / Menu)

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
