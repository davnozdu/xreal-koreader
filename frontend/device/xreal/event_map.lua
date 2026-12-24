-- XREAL One Pro temple buttons (/dev/input/event0) + standard USB/BT keyboards & clickers.
-- (+) / (-) are Up / Down in menus and next / previous page in a book
-- (see plugins/xreal.koplugin/main.lua).
return {
    -- XREAL One Pro temple buttons
    [103] = "Up",       -- "+" button (Menu: Up / Book: Next page)
    [108] = "Down",     -- "-" button (Menu: Down / Book: Previous page)
    [373] = "Press",    -- Center "X" / Mode button (OK / Book: open the menu)
    [431] = "Back",     -- "ALT" button (Back / Book: open the menu, scroll: pause)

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
