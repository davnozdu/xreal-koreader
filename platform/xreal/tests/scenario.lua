-- Runs inside KOReader (XREAL_TEST_HOOK): presses the four buttons and checks what happens.
local Device = require("device")
local ffi = require("ffi")
local UIManager = require("ui/uimanager")
local time = require("ui/time")
ffi.cdef[[
int xreal_test_frames(void); void xreal_test_keep(void);
int xreal_test_diff(int y0, int y1); void xreal_test_save(const char *path);
]]
local T = ffi.load(os.getenv("FAKE_DISPLAY"))
local out, phase = os.getenv("TEST_OUT"), os.getenv("TEST_PHASE")
local PLUS, MINUS, X, ALT = 103, 108, 373, 431
local co

local function log(...) io.stderr:write("TEST ", phase, ": ", string.format(...), "\n") end
local function finish(code) log(code == 0 and "ok" or "FAILED"); ffi.C._exit(code) end
local function resume()
    local ok, err = coroutine.resume(co)
    if not ok then log("%s", debug.traceback(co, err)); T.xreal_test_save(out .. "/" .. phase .. "-FAILED.ppm"); finish(1) end
end
local function sleep(s) UIManager:scheduleIn(s, resume); coroutine.yield() end
local function key(code, wait)
    for _, value in ipairs{ 1, 0 } do
        local ev = Device.input:handleKeyBoardEv{ type = 1, code = code, value = value, time = { sec = 0, usec = 0 } }
        if ev then UIManager:sendEvent(ev) end
    end
    sleep(wait or 0.25)
end
local function shot(name) sleep(0.1); T.xreal_test_save(out .. "/" .. phase .. "-" .. name .. ".ppm") end
local function top() return UIManager._window_stack[#UIManager._window_stack].widget end
local function ui() return require("apps/reader/readerui").instance or require("apps/filemanager/filemanager").instance end
local function reading() return ui().xreal:isReading() end
local function eq(a, b, what) if a ~= b then error(string.format("%s: %s, expected %s", what, tostring(a), tostring(b)), 2) end end
local function yes(v, what) if not v then error(what, 2) end end

-- Moves to the item of the open menu that starts with text, by buttons only, and presses X
local function open_menu() -- the contents are a menu inside a container
    local m = top()
    return m.item_table and m or m[1] and m[1].item_table and m[1]
end
local function row(m) -- number of the selected item, title bar buttons do not count
    local last = m.page < m.page_num and m.perpage or #m.item_table - (m.page - 1) * m.perpage
    return (m.page - 1) * m.perpage + m.selected.y - (#m.layout - last)
end
local function choose(text, wait)
    local m = open_menu()
    yes(m, "no menu open for: " .. text)
    local want
    for i, it in ipairs(m.item_table) do
        if it.text:gsub("^● ", ""):gsub("^○ ", ""):sub(1, #text) == text then want = i; break end
    end
    yes(want, "no item: " .. text)
    for _ = 1, #m.item_table + 9 do
        if row(m) == want then
            key(X, wait)
            return
        end
        key(MINUS, 0.06)
    end
    error("cannot reach with buttons: " .. text)
end
local function menu(...)
    key(X)
    yes(top().item_table, "X did not open the menu")
    for _, t in ipairs{...} do choose(t) end
end
local function leave() -- ALT until the book or the file list is back
    for _ = 1, 8 do if top() == ui() then return end; key(ALT) end
    error("ALT does not lead back, top: " .. tostring(top().name or top().title))
end

local P = {}

function P.book()
    local u = ui()
    yes(u.rolling, "not a book")
    shot("page")
    local p = u.view.state.page
    key(PLUS); eq(u.view.state.page, p + 1, "+")
    key(MINUS); eq(u.view.state.page, p, "-")
    key(PLUS, 0.6)
    local hits = u.document._callCacheGet("spare_buffer_tag")
    yes(hits, "next page was not drawn ahead")
    -- a page drawn ahead must equal the same page drawn normally
    key(PLUS, 0.6); T.xreal_test_keep()
    u.document:resetBufferCache(); UIManager:setDirty("all", "full"); sleep(0.3)
    eq(T.xreal_test_diff(0, 1080), 0, "page drawn ahead differs, pixels")

    -- every item of the menu can be reached, every submenu opens and ALT returns one level
    key(X); shot("menu")
    local main = top()
    local n = #main.item_table
    for i = 1, n do
        eq(row(main), i, "position in the menu")
        key(MINUS, 0.06)
    end
    eq(main.selected.y, 1, "menu does not wrap around")
    key(PLUS, 0.06); eq(main.selected.y, n, "menu does not wrap back")
    leave()
    for i = 1, n do
        local it = u.xreal:mainItems()[i]
        if it.sub then
            key(X); choose(it.text)
            yes(top() ~= main and top().item_table and #top().item_table > 0, "empty submenu: " .. it.text)
            shot("menu" .. i)
            key(ALT); eq(#top().item_table, n, "ALT from a submenu")
            key(ALT); yes(top() == u, "ALT from the menu")
        end
    end

    menu("Оглавление", "Оглавление", "Глава 3"); sleep(0.3); leave()
    yes(u.view.state.page > p + 2, "contents did not move")
    menu("Оглавление", "Закладка"); sleep(0.3); leave(); eq(#u.annotation.annotations, 1, "bookmark")
    menu("Оглавление", "Все закладки"); shot("bookmarks"); leave()

    menu("Текст", "Поля", "Узкая"); sleep(0.5); leave()
    menu("Текст", "Крупнее"); sleep(0.5); leave()
    menu("Текст", "Интервал", "150"); sleep(0.5); leave()
    local face = u.font.font_face
    menu("Текст", "Шрифт", "FreeSans"); sleep(0.5); leave()
    yes(u.font.font_face ~= face, "font did not change")
    shot("restyled")
    local s = require("docsettings"):open(u.document.file)
    eq(s:readSetting("copt_h_page_margins")[1], 130, "saved margin")
    eq(s:readSetting("copt_font_size"), 17, "saved size")
    eq(s:readSetting("copt_line_spacing"), 150, "saved spacing")
    eq(s:readSetting("font_face"), "FreeSans", "saved font")
    eq(G_reader_settings:readSetting("cre_font"), "FreeSans", "default font")

    menu("Листание", "Страница каждые 15"); sleep(0.2); leave(); eq(u.xreal.auto_turn_sec, 15, "auto turn on")
    menu("Листание", "Листать самому"); leave(); eq(u.xreal.auto_turn_sec, 0, "auto turn off")
    for i = 0, 3 do u.xreal:setFilter(i); sleep(0.4); shot("filter" .. i) end
    u.xreal:setFilter(0); u.rolling:onGotoPage(2); sleep(0.4); shot("picture-night"); u.rolling:onGotoPage(3); sleep(0.4); shot("picture-night2")

    for _ = 1, 20 do key(PLUS, 0.02) end
    sleep(0.5); yes(reading(), "lost the book after quick presses")
end

function P.scroll()
    local u = ui()
    local pl = u.xreal
    u.rolling:onGotoPage(4); sleep(0.3)
    menu("Листание", "Свиток: очень быстро"); sleep(3.5)
    eq(u.view.view_mode, "scroll", "mode")
    yes(pl.scrolling, "does not move")
    local Screen = Device.screen
    local pos, f, t, cpu = Screen:scrollPos(), T.xreal_test_frames(), time.now(), os.clock()
    sleep(8)
    local dpos, df, dt = Screen:scrollPos() - pos, T.xreal_test_frames() - f, time.to_s(time.now() - t)
    log("%.1f px/s, %d frames for %d px, late %d, cpu %.1f %% of one core", dpos / dt, df, dpos, Screen:scrollLate(), (os.clock() - cpu) / dt * 100)
    yes(math.abs(dpos / dt - 60) < 3, "speed " .. dpos / dt)
    shot("moving")
    -- the moving picture must be the very page KOReader draws at that place
    for i = 1, 3 do
        Screen:scrollStop(); T.xreal_test_keep()
        local h = pl.scroll_h
        local at = Screen:scrollPos()
        pl:suspendScroll(); pl.scroll_paused = true; sleep(0.4)
        eq(u.rolling.current_pos, at, "position after stop")
        local d = T.xreal_test_diff(80 + u.view.state.offset.y, 80 + u.view.state.offset.y + h)
        log("stop %d at %d: %d pixels differ", i, at, d)
        if d > 0 then shot("diff" .. i) end
        eq(d, 0, "jump when stopping, pixels")
        pl.scroll_paused = false; sleep(5)
    end
    key(ALT); yes(pl.scroll_paused and not pl.scrolling, "ALT does not pause"); shot("pause"); sleep(2)
    f = T.xreal_test_frames(); sleep(1); yes(T.xreal_test_frames() - f <= 1, "draws while paused")
    key(ALT, 1.5); yes(pl.scrolling, "ALT does not resume")
    pos = Screen:scrollPos(); key(PLUS, 0.2); yes(u.rolling.current_pos >= pos + 120, "+ does not jump")
    pos = u.rolling.current_pos; key(MINUS, 0.1); eq(u.rolling.current_pos, pos - 120, "- jump")
    sleep(1.2); yes(pl.scrolling, "does not go on after a jump")
    key(X); yes(not pl.scrolling, "moves under the menu"); shot("menu"); leave(); sleep(0.8); yes(pl.scrolling, "does not go on after the menu")
    u:handleEvent(require("ui/event"):new("GotoPercent", 100)); pl:jump(-200)
    sleep(6); yes(not reading(), "no end of book dialog"); shot("end")
    for _ = 1, 6 do key(MINUS, 0.05) end
    leave()
    f = T.xreal_test_frames(); sleep(1); yes(T.xreal_test_frames() - f <= 1, "draws at the end of the book")
    menu("Листание", "Листать самому"); leave(); sleep(0.4)
    eq(u.view.view_mode, "page", "mode after the scroll")
end

function P.wide()
    local u = ui()
    u.rolling:onGotoPage(5); sleep(0.4)
    u.xreal:setVisiblePages(2); sleep(0.5); shot("columns")
    u.xreal:setScrollSpeed(30); sleep(3); yes(u.xreal.scrolling, "does not move"); shot("scroll")
    eq(u.document.configurable.h_page_margins[1], 80, "own margins")
    u.xreal:setScrollSpeed(0); sleep(0.5); shot("columns-again")
end

function P.comic() -- started with the scroll switched on: used to crash here
    local u = ui()
    yes(u.paging, "not a comic"); sleep(1)
    eq(Device.screen:getColorFilter(), 3, "comics filter")
    shot("default")
    local p = u.paging.current_page
    for _ = 1, 4 do key(PLUS, 0.4) end
    yes(u.paging.current_page > p, "+ in a comic")
    for i = 1, 5 do
        key(X); choose("Как показывать"); for _ = 2, i do key(MINUS, 0.06) end; key(X, 0.8); leave()
        shot("zoom" .. i)
        key(PLUS, 0.3); key(MINUS, 0.3); yes(reading(), "page turning in zoom " .. i)
    end
    menu("Строка внизу"); sleep(0.3); leave(); shot("footer"); menu("Строка внизу"); sleep(0.3); leave(); shot("no-footer")
    menu("Листание", "Страница каждые 15"); leave()
    menu("Цвета", "Дневная"); leave(); eq(G_reader_settings:readSetting("xreal_color_filter_comics"), 2, "own filter")
    eq(G_reader_settings:readSetting("xreal_color_filter") or 0, 0, "book filter touched")
    menu("Как показывать", "Страница целиком"); sleep(0.5); leave(); shot("whole-paper")
end

function P.files()
    local u = ui()
    yes(u.file_chooser, "not the file list"); shot("list")
    key(ALT); yes(top().item_table and top() ~= u, "ALT does not open the menu"); shot("menu"); leave()
    for _ = 1, 10 do
        local it = u.file_chooser.item_table[row(u.file_chooser)]
        if it and it.path and it.path:match("book%.epub$") then
            key(X, 3); yes(ui().rolling, "X does not open the book")
            return
        end
        key(MINUS, 0.1)
    end
    error("cannot reach the book in the list")
end

function P.keyboard()
    local u = ui()
    key(X); choose("Синхронизация"); shot("sync")
    local _ = require("gettext")
    choose(_("Register"), 0.8); shot("login")
    local dialog
    for _, w in ipairs(UIManager._window_stack) do if w.widget.input_fields then dialog = w.widget end end
    yes(dialog, "no login dialog")
    key(MINUS, 0.1); key(X, 0.3); shot("login-key") -- one letter
    yes(#dialog:getFields()[1] > 0, "the keyboard does not type")
    key(ALT, 0.5); shot("login-alt"); leave()
    key(X); choose("Синхронизация")
    key(X, 0.8) -- first item: server address, with the keyboard on screen
    shot("keyboard")
    for _ = 1, 12 do key(MINUS, 0.05) end
    key(X); shot("typed")
    leave()
end

function P.wear() -- in the scroll, with a sensor that the test controls
    local u, Screen = ui(), Device.screen
    local pl, state, panel = u.xreal, 1, true
    Screen.isWorn = function() return state end
    Screen.setPanel = function(_, on) panel = on; return true end
    u.rolling:onGotoPage(4)
    pl:setScrollSpeed(30); sleep(2.5); yes(pl.scrolling, "does not move")
    state = 0; sleep(1.5); state = 1; sleep(0.5)
    yes(pl.scrolling, "a short drop-out of the sensor stops the scroll")
    state = 0; sleep(4); yes(not pl.scrolling and panel, "taken off: must stop, not go dark yet")
    sleep(12.5); yes(not panel, "the panel stays lit")
    local p = u.rolling.current_pos
    key(PLUS); yes(panel, "a button does not wake the panel"); eq(u.rolling.current_pos, p, "the waking press moved the book")
    sleep(1.5); yes(pl.scrolling, "does not go on after waking")
    state = 1; sleep(1.5); key(X); yes(top().item_table, "no menu"); state = 0; sleep(17); yes(not panel, "does not go dark the second time")
    key(MINUS); eq(row(open_menu()), 1, "the waking press went to the menu"); yes(panel, "dark over a menu"); leave()
    state = 1; sleep(2.5); yes(panel and pl.scrolling, "does not go on when put on")
end

function P.window() menu("Окно", "Широкое"); sleep(3); error("did not restart") end
function P.filewindow() key(ALT); choose("Окно"); choose("Весь"); sleep(3); error("did not restart") end
function P.exit() menu("Выйти"); sleep(3); error("did not exit") end

co = coroutine.create(function()
    sleep(2.5)
    P[phase]()
    finish(0)
end)
UIManager:nextTick(resume)
