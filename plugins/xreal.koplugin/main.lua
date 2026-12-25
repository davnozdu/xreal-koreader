--[[--
KOReader on XREAL One Pro: reading with four buttons.

In a book:   (+) next page, (-) previous page, X menu, ALT menu.
Smooth scroll: (+) / (-) jump forward / back, ALT pause, X menu.
In menus:    (+) / (-) up / down, X select, ALT back.
Temple taps: right next, left previous (smooth scroll: left = pause).

The smooth scroll itself runs in platform/xreal/xreal_fb.c: this file renders the document
in window-high chunks ahead of it and keeps KOReader's own position in step.
--]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local InputContainer = require("ui/widget/container/inputcontainer")
local Menu = require("ui/widget/menu")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local Widget = require("ui/widget/widget")
local time = require("ui/time")

if not Device.isXreal or not Device:isXreal() then
    return { disabled = true }
end

local Screen = Device.screen

local EXIT_RESTART_BOOK, EXIT_RESTART_FILES = 85, 86 -- see platform/xreal/koreader.sh
local JUMP_PX = 120
local TICK_S = 0.25
local REMOVED_S, DARK_S = 3, 15

local FILTER_NAMES = {
    [0] = "Ночь (кремовый на чёрном)",
    [1] = "Янтарь (перед сном)",
    [2] = "Дневная бумага",
    [3] = "Натуральные цвета (комиксы)",
}
local WINDOWS = {
    [0] = { name = "Книга 1120×920",       hint = "центр линз, самый чёткий" },
    [1] = { name = "Широкое 1560×980",     hint = "книга в две колонки" },
    [2] = { name = "Весь экран 1920×1080", hint = "комиксы крупно" },
}
-- In KOReader units (scaled with the window), left/right and top/bottom
local MARGIN_PRESETS = {
    { text = "Узкая колонка",   h = 130, v = 50 },
    { text = "Комфорт",         h = 80,  v = 40 },
    { text = "Широкая колонка", h = 40,  v = 25 },
    { text = "Почти без полей", h = 10,  v = 10 },
}
local FONT_SIZES = { 12, 14, 16, 18, 20, 22, 24, 28, 32, 36 }
local LINE_SPACINGS = { 100, 115, 125, 135, 150 }
local AUTO_TURN = { 15, 25, 35, 45, 60, 90 }
-- Pixels per second. Each lasts a whole number of 120 Hz refreshes per pixel: even motion.
local SCROLL_SPEEDS = {
    { pps = 12, text = "очень медленно" },
    { pps = 15, text = "медленно" },
    { pps = 20, text = "спокойно" },
    { pps = 24, text = "обычно" },
    { pps = 30, text = "живо" },
    { pps = 40, text = "быстро" },
    { pps = 60, text = "очень быстро" },
}
local ZOOM_MODES = {
    { mode = "pagewidth",    scroll = false, text = "По ширине, листать вниз" },
    { mode = "contentwidth", scroll = false, text = "По ширине без белых полей" },
    { mode = "page",         scroll = false, text = "Страница целиком" },
    { mode = "content",      scroll = false, text = "Целиком без белых полей" },
    { mode = "pagewidth",    scroll = true,  text = "Непрерывная лента (вебтун)" },
}
local COMICS_EXT = { cbz = true, cbr = true, cbt = true, cb7 = true, zip = true, rar = true,
                     jpg = true, jpeg = true, png = true, webp = true, gif = true, bmp = true, tif = true, tiff = true }

local XrealPlugin = InputContainer:extend{
    name = "xreal",
    is_doc_only = false,
}

local function mark(on, text) return (on and "● " or "○ ") .. text end

local function setting(key, default)
    local v = G_reader_settings:readSetting(key)
    if v == nil then return default end
    return v
end

function XrealPlugin:init()
    self.ui.menu:registerToMainMenu(self)

    self.tap_enabled = setting("xreal_tap_enabled", true)
    self.head_enabled = setting("xreal_head_enabled", false)
    self.head_sens = setting("xreal_head_sens", 1)
    self.wear_pause = setting("xreal_wear_pause", true)
    self.auto_turn_sec = setting("xreal_auto_turn_sec", 0)
    self.scroll_pps = 0
    local pps = setting("xreal_scroll_pps", 0)
    if pps > 0 then -- older versions had other speeds: take the nearest
        self.scroll_pps = SCROLL_SPEEDS[1].pps
        for _, s in ipairs(SCROLL_SPEEDS) do
            if math.abs(s.pps - pps) < math.abs(self.scroll_pps - pps) then self.scroll_pps = s.pps end
        end
    end
    self.scroll_paused = false
    self.auto_turn_at = nil
    self.worn = true
    self.worn_since = time.now()

    -- ALT must not ask questions or leave the program
    G_reader_settings:saveSetting("back_to_exit", "disable")
    -- Unplugging the cable is how the glasses are switched off: save the place while reading
    if G_reader_settings:hasNot("auto_save_settings_interval_minutes") then
        G_reader_settings:saveSetting("auto_save_settings_interval_minutes", 1)
    end

    self.is_comics = false
    if self.ui.document then
        local ext = (self.ui.document.file or ""):lower():match("%.([^.]+)$")
        self.is_comics = self.ui.paging ~= nil and COMICS_EXT[ext] == true
    end
    -- Tasks as fields: UIManager finds them by identity
    self.poll_task = function() self:pollGestures() end
    self.tick_task = function() self:tick() end
    self.prerender_task = function() self:prerenderNext() end

    self:loadFilter()
    self:applyGestureConfig()
    self:wrapKeys()

    Screen.before_present = function() return self:onBeforePresent() end
    UIManager:scheduleIn(TICK_S, self.tick_task)
    if self.ui.document then UIManager:scheduleIn(0.3, self.poll_task) end

    local th = os.getenv("XREAL_TEST_HOOK")
    if th and not _G._xreal_test_started then
        _G._xreal_test_started = true
        dofile(th)
    end
end

function XrealPlugin:onCloseWidget()
    self.closed = true
    if self.dark then self:wake() end
    Screen:scrollStop()
    self.scrolling = false
    Screen.before_present = nil
    for _, task in ipairs{ self.poll_task, self.tick_task, self.prerender_task } do
        UIManager:unschedule(task)
    end
    if self.chunk_bb then
        self.chunk_bb:free()
        self.chunk_bb = nil
    end
end

-- ---- helpers --------------------------------------------------------------

function XrealPlugin:persist(key, value)
    G_reader_settings:saveSetting(key, value)
    G_reader_settings:flush()
end

function XrealPlugin:saveBook()
    if self.ui.document then self.ui:saveSettings() end
end

-- Toasts let button presses through to the book, unlike InfoMessage.
function XrealPlugin:toast(text, timeout)
    UIManager:show(Notification:new{ text = text, timeout = timeout or 1.5 })
end

--- The book is what the user sees; brief toasts do not count unless strict.
function XrealPlugin:isReading(strict)
    local stack = UIManager._window_stack
    for i = #stack, 1, -1 do
        local w = stack[i].widget
        if w == self.ui then return true end
        if strict or not w.toast then return false end
    end
    return false
end

--- Follows the wear sensor. Its state drops out for a few seconds when the contact weakens,
-- so one "removed" reading means little: the book stops after REMOVED_S and the panel goes
-- dark after DARK_S (the launcher's own delay; it leaves the panel to the running app).
function XrealPlugin:checkWear()
    local now = time.now()
    local state = Screen:isWorn()
    if state == 0 then
        self.worn_since = nil
        if self.wear_override then return end
        self.removed_at = self.removed_at or now
        local away = now - self.removed_at
        if self.worn and away >= time.s(REMOVED_S) then
            self.worn = false
            if self.ui.document then -- likely the end of reading: keep the place
                self:suspendScroll()
                self:saveBook()
            end
        end
        if not self.dark and away >= time.s(DARK_S) then
            self:goDark()
        end
    else
        self.worn_since = self.worn_since or now
        self.removed_at = nil
        self.wear_override = false
        if not self.worn and now - self.worn_since >= time.s(0.5) then self:wake() end
    end
end

--- Panel off. The first button then only switches it on again, whatever is open: the sensor
-- may be wrong, or someone wants to look.
function XrealPlugin:goDark()
    if not Screen:setPanel(false) then return end
    self.dark = Widget:new{
        name = "xreal_dark",
        dimen = Geom:new{ x = 0, y = 0, w = 0, h = 0 },
        paintTo = function() end,
        handleEvent = function(_, event)
            if event.handler == "onKeyPress" then
                self.wear_override = true
                self:wake()
            end
            return event.handler:match("^onKey") ~= nil
        end,
    }
    UIManager:show(self.dark)
end

function XrealPlugin:wake()
    self.worn = true
    self.auto_turn_at = nil
    if self.dark then
        local guard = self.dark
        self.dark = nil
        UIManager:close(guard)
        Screen:setPanel(true)
        UIManager:setDirty("all", "full")
    end
end

--- Gestures count only on the head, and not while the glasses are being put on.
function XrealPlugin:gestureAllowed()
    return Screen:isWorn() ~= 0 and self.worn and self.worn_since ~= nil
        and time.now() - self.worn_since > time.s(1)
end

function XrealPlugin:cleanExit(code)
    if self.ui.document then
        self:suspendScroll()
        pcall(self.ui.onClose, self.ui)
    end
    UIManager:quit(code or 0)
end

-- ---- buttons --------------------------------------------------------------

function XrealPlugin:wrapKeys()
    local ui, plugin = self.ui, self
    local orig_handle = ui.handleEvent
    ui.handleEvent = function(this, event)
        local handler = event and event.handler
        if (handler == "onKeyPress" or handler == "onKeyRepeat") and not plugin.closed
                and event.args and event.args[1] then
            if plugin:onButton(event.args[1].key, handler == "onKeyRepeat") then return true end
        end
        return orig_handle(this, event)
    end
end

function XrealPlugin:onButton(key, is_repeat)
    if not self.ui.document then
        if key == "Back" and not is_repeat then
            self:showXrealMenu()
            return true
        end
        return false
    end
    if key == "Up" or key == "RPgFwd" then
        self:turn(1)
    elseif key == "Down" or key == "LPgBack" then
        self:turn(-1)
    elseif key == "Press" or key == "Menu" then
        if not is_repeat then self:showXrealMenu() end
    elseif key == "Back" then
        if not is_repeat then
            if self:scrollWanted() then self:toggleScrollPause() else self:showXrealMenu() end
        end
    else
        return false
    end
    return true
end

--- One step through the book, whatever asked for it
function XrealPlugin:turn(dir)
    self.auto_turn_at = nil
    if self:scrollWanted() then
        self:jump(dir * JUMP_PX)
    else
        self.ui:handleEvent(Event:new("GotoViewRel", dir))
    end
end

function XrealPlugin:pollGestures()
    if self.closed then return end
    local g = Screen:pollGesture()
    -- Taking the glasses off or putting them on shakes them: not a gesture
    if g ~= 0 and self:isReading() and self:gestureAllowed() then
        if g == 1 or g == 5 then
            self:turn(1)
        elseif g == 2 and self:scrollWanted() then
            self:toggleScrollPause()
        elseif g == 2 or g == 6 then
            self:turn(-1)
        end
    end
    if self.closed then return end
    local active = (self.tap_enabled or self.head_enabled) and self.worn
    UIManager:scheduleIn(active and 0.03 or TICK_S, self.poll_task)
end

function XrealPlugin:applyGestureConfig()
    Screen:configGestures(self.tap_enabled, self.head_enabled, self.head_sens)
end

-- ---- timers: automatic page turning and the scroll ------------------------

function XrealPlugin:tick()
    if self.closed then return end
    self:checkWear()
    local worn = self.worn or not self.wear_pause
    if not self.ui.document then -- the file list only watches the wear sensor
        UIManager:scheduleIn(4 * TICK_S, self.tick_task)
        return
    end
    if self.scroll_pps > 0 and self.ui.rolling then
        self:tickScroll(worn)
    elseif self.auto_turn_sec > 0 then
        self:tickAutoTurn(worn)
    end
    if not self.closed then UIManager:scheduleIn(TICK_S, self.tick_task) end
end

function XrealPlugin:tickAutoTurn(worn)
    local now = time.now()
    if not worn or not self:isReading() then
        self.auto_turn_at = nil -- a full interval after coming back
    elseif not self.auto_turn_at then
        self.auto_turn_at = now + time.s(self.auto_turn_sec)
    elseif now >= self.auto_turn_at then
        self.auto_turn_at = nil
        self.ui:handleEvent(Event:new("GotoViewRel", 1))
    end
end

-- Next page (or the one before, when going back) drawn while this one is being read
function XrealPlugin:onPageUpdate(page)
    if not self.ui.rolling or not page then return end
    self.turn_dir = self.last_page and page < self.last_page and -1 or 1
    self.last_page = page
    UIManager:unschedule(self.prerender_task)
    UIManager:scheduleIn(0.15, self.prerender_task)
end

function XrealPlugin:prerenderNext()
    local view, doc = self.ui.view, self.ui.document
    if self.closed or not doc or not self.ui.rolling or view.view_mode ~= "page"
            or self.ui.rolling.cre_top_bar_enabled or doc:hasHiddenFlows()
            or not self:isReading() then
        return
    end
    doc:prerenderPage(view.state.page + self.turn_dir * doc:getVisiblePageNumberCount(), view.visible_area)
end

-- ---- smooth scroll --------------------------------------------------------

function XrealPlugin:scrollWanted()
    return self.scroll_pps > 0 and self.ui.rolling ~= nil and self.ui.view.view_mode == "scroll"
end

function XrealPlugin:tickScroll(worn)
    local view = self.ui.view
    if view.view_mode ~= "scroll" then
        if self:isReading(true) then
            self.ui:handleEvent(Event:new("SetViewMode", "scroll"))
            self:fitScrollColumn()
        end
        return
    end
    if not worn or self.scroll_paused then
        self:suspendScroll()
        return
    end
    if not self.scrolling then
        if self:isReading(true) and not (self.hold_until and time.now() < self.hold_until) then
            self:startScroll()
        end
        return
    end
    local need = Screen:scrollNeed()
    if need >= 0 and not self:renderChunk(need) then
        self:suspendScroll()
        return
    end
    if Screen:scrollPos() >= self.scroll_end then
        self:suspendScroll()
        self.scroll_paused = true
        self.ui:handleEvent(Event:new("EndOfBook"))
    elseif time.now() - self.synced_at > time.s(3) then
        self:syncScroll()
    end
end

--- Draws document rows [n*h, (n+1)*h) for the scroll engine.
function XrealPlugin:renderChunk(n)
    local ui, h = self.ui, self.scroll_h
    -- A whole view, though a chunk is shorter by the status bar: the engine cannot go below
    -- the last full view, and the end of the book is at the bottom of that
    local view_h = ui.view.visible_area.h
    local doc, w = ui.document, Screen:getWidth()
    local pos = ui.rolling.current_pos or 0
    local count = doc:getPartialRerenderingsCount()
    if self.chunk_bb and self.chunk_bb:getHeight() ~= view_h then
        self.chunk_bb:free()
        self.chunk_bb = nil
    end
    self.chunk_bb = self.chunk_bb or Blitbuffer.new(w, view_h, Blitbuffer.TYPE_BBRGB32)
    doc:drawCurrentViewByPos(self.chunk_bb, 0, 0, Geom:new{ x = 0, y = 0, w = w, h = view_h }, n * h)
    ui.view:drawSavedHighlight(self.chunk_bb, 0, 0)
    local first = math.max(0, n * h - doc:getCurrentPos())
    doc:gotoPos(pos)
    if doc:getPartialRerenderingsCount() ~= count then return false end -- layout has moved
    return Screen:scrollPut(n, self.chunk_bb, first)
end

function XrealPlugin:startScroll()
    local ui = self.ui
    local view, rolling, doc = ui.view, ui.rolling, ui.document
    local pos, top = rolling.current_pos or 0, view.state.offset.y
    -- The status bar lies over the bottom of the text and stays in place
    local h = math.min(view.visible_area.h, ui.dimen.h - view.footer:getHeight() - top)
    self.scroll_h = h
    self.scroll_end = math.max(0, math.min(doc.info.doc_height - h,
        doc.info.doc_height - ui.dimen.h + view.footer:getHeight()))
    if pos >= self.scroll_end then return end
    if not Screen:scrollOpen(top, h) then return end
    local n = math.floor(pos / h)
    if self:renderChunk(n) and self:renderChunk(n + 1)
            and Screen:scrollStart(pos, self.scroll_end, self.scroll_pps) then
        self.scrolling = true
        self.synced_at = time.now()
    end
end

--- Tells KOReader where the scroll is: status bar, statistics, the saved place.
function XrealPlugin:syncScroll()
    if self.scrolling then
        self.synced_at = time.now()
        self.syncing = true
        self.ui.rolling:_gotoPos(Screen:scrollPos())
        self.syncing = false
    end
end

--- Something else moved the book (a synchronised position, a link): go on from there.
function XrealPlugin:onPosUpdate()
    if self.scrolling and not self.syncing then
        self.scrolling = false
        Screen:scrollStop()
    end
end
XrealPlugin.onDocumentRerendered = XrealPlugin.onPosUpdate

--- Stops the motion. Returns true if the page under it has to be redrawn first.
function XrealPlugin:suspendScroll()
    if not self.scrolling then return false end
    self.scrolling = false
    local pos = Screen:scrollStop()
    if pos == self.ui.rolling.current_pos then return false end
    self.ui.rolling:_gotoPos(pos)
    return true
end

--- Something was painted. If it lies on top of the moving text, stop the motion, and show
-- the result only when the page below has been redrawn at the same place.
function XrealPlugin:onBeforePresent()
    if self.closed or not self.scrolling or self:isReading(true) then return false end
    if self:suspendScroll() then
        UIManager:nextTick(function() end) -- have UIManager repaint now
        return true
    end
    return false
end

function XrealPlugin:jump(px)
    local was_paused = self.scroll_paused
    self:suspendScroll()
    self.scroll_paused = was_paused
    self.hold_until = time.now() + time.s(0.4) -- let repeated presses finish
    self.ui.rolling:_gotoPos(math.max(0, (self.ui.rolling.current_pos or 0) + px))
end

function XrealPlugin:toggleScrollPause()
    self.scroll_paused = not self.scroll_paused
    if self.scroll_paused then
        self:suspendScroll()
        self:toast("Пауза")
    else
        self.hold_until = nil
        self:tickScroll(true)
    end
end

--- A line across a wide window is too long to follow: in the scroll there are no columns,
-- so widen the margins. The book's own margins stay in its settings.
function XrealPlugin:fitScrollColumn()
    local ui = self.ui
    if not ui.typeset or Screen:getViewMode() == 0 then return end
    local m = ui.typeset.unscaled_margins
    if self:scrollWanted() then
        local unit = Screen:scaleBySize(1000) / 1000
        local column = 36 * Screen:scaleBySize(ui.document.configurable.font_size)
        local side = math.floor((Screen:getWidth() - column) / 2 / unit)
        if side > m[1] then m = { side, m[2], side, m[4] } end
    end
    ui:handleEvent(Event:new("SetPageMargins", m))
end

function XrealPlugin:setScrollSpeed(pps)
    self:suspendScroll()
    self.scroll_pps = pps
    self.scroll_paused = false
    self.hold_until = nil
    self:persist("xreal_scroll_pps", pps)
    if pps > 0 then
        self.auto_turn_sec = 0
        self:persist("xreal_auto_turn_sec", 0)
        self:toast(string.format("Свиток %d пикс/с. ALT: пауза", pps))
    else
        self:leaveScrollMode()
    end
end

function XrealPlugin:leaveScrollMode()
    if self.ui.rolling and self.ui.view.view_mode == "scroll" then
        self.ui:handleEvent(Event:new("SetViewMode", "page"))
        self:fitScrollColumn()
    end
end

function XrealPlugin:setAutoTurn(sec)
    self:setScrollSpeed(0)
    self.auto_turn_sec = sec
    self.auto_turn_at = nil
    self:persist("xreal_auto_turn_sec", sec)
    self:toast(sec > 0 and string.format("Листать каждые %d с", sec) or "Автолистание выключено")
end

-- ---- look -----------------------------------------------------------------

-- Comics keep their own filter: an inverted drawing is useless.
function XrealPlugin:filterKey()
    return self.is_comics and "xreal_color_filter_comics" or "xreal_color_filter"
end

function XrealPlugin:loadFilter()
    self.filter_mode = setting(self:filterKey(), self.is_comics and 3 or 0)
    Screen:setColorFilter(self.filter_mode)
end

--- Comics: nothing but the drawing. Black around it, no status bar unless asked for.
function XrealPlugin:applyComicsLook()
    if not self.is_comics then return end
    local view = self.ui.view
    local black = Screen.night_mode and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK
    view.outer_page_color, view.page_bgcolor, view.page_gap.color = black, black, black
    local footer = view.footer
    local mode = setting("xreal_comics_footer", false) and footer.mode_list.page_progress or footer.mode_list.off
    if footer.mode ~= mode then
        footer:applyFooterMode(mode)
        footer:refreshFooter(true, true)
    end
end

function XrealPlugin:onReaderReady()
    self:applyComicsLook()
end

function XrealPlugin:toggleFooter()
    if self.is_comics then -- books keep their own choice
        self:persist("xreal_comics_footer", not setting("xreal_comics_footer", false))
        self:applyComicsLook()
        UIManager:setDirty("all", "full")
    else
        self.ui:handleEvent(Event:new("ToggleFooterMode"))
        G_reader_settings:flush()
    end
end

function XrealPlugin:setFilter(mode)
    self.filter_mode = mode
    self:persist(self:filterKey(), mode)
    Screen:setColorFilter(mode)
    self:applyComicsLook()
    if self.ui.rolling then
        self.ui.document:resetBufferCache() -- pictures are drawn differently
    end
    UIManager:setDirty("all", "full")
end

function XrealPlugin:setWindow(mode)
    if not Screen:setViewMode(mode) then
        self:toast("Не удалось сохранить размер окна")
        return
    end
    -- One column does not suit a wide window, and two do not fit the narrow one
    local pages = mode == 0 and 1 or 2
    self:persist("copt_visible_pages", pages)
    if self.ui.rolling then self.ui.document.configurable.visible_pages = pages end
    self:cleanExit(self.ui.document and EXIT_RESTART_BOOK or EXIT_RESTART_FILES)
end

function XrealPlugin:apply(event, ...)
    self.ui:handleEvent(Event:new(event, ...))
    self:saveBook()
end

function XrealPlugin:setFontSize(size)
    size = math.max(12, math.min(size, 60))
    self:persist("copt_font_size", size)
    self:apply("SetFontSize", size)
    if self:scrollWanted() then self:fitScrollColumn() end
end

function XrealPlugin:setFont(face)
    self:persist("cre_font", face)
    self:apply("SetFont", face)
end

function XrealPlugin:setLineSpacing(pct)
    self:persist("copt_line_spacing", pct)
    self:apply("SetLineSpace", pct)
end

function XrealPlugin:setVisiblePages(pages)
    self:persist("copt_visible_pages", pages)
    self:apply("SetVisiblePages", pages)
end

function XrealPlugin:setMargins(h, v)
    self:persist("copt_h_page_margins", { h, h })
    self:persist("copt_t_page_margin", v)
    self:persist("copt_b_page_margin", v)
    -- What SetPageMargins alone would not remember for this book
    local cfg = self.ui.document.configurable
    cfg.h_page_margins, cfg.t_page_margin, cfg.b_page_margin = { h, h }, v, v
    self.ui.typeset.unscaled_margins = { h, v, h, v }
    if self:scrollWanted() and Screen:getViewMode() ~= 0 then
        self:fitScrollColumn()
        self:saveBook()
    else
        self:apply("SetPageMargins", { h, v, h, v })
    end
end

function XrealPlugin:setZoom(z)
    local genus, kind = self.ui.zooming:mode_to_combo(z.mode)
    self:persist("kopt_zoom_mode_genus", genus)
    self:persist("kopt_zoom_mode_type", kind)
    self:persist("kopt_page_scroll", z.scroll and 1 or 0)
    self.ui.document.configurable.page_scroll = z.scroll and 1 or 0
    self.ui:handleEvent(Event:new("SetZoomMode", z.mode))
    self:apply("SetScrollMode", z.scroll)
end

-- ---- menus ----------------------------------------------------------------

--- items: { text, callback } or { text, sub = function returning items }, keep = come back here
function XrealPlugin:openMenu(title, get_items, back)
    local m
    local function reopen() self:openMenu(title, get_items, back) end
    m = Menu:new{
        title = title,
        item_table = get_items(),
        is_borderless = false,
        is_popout = true,
        width = math.min(Screen:getWidth() - 60, 1100),
        height = math.min(Screen:getHeight() - 60, 860),
        single_line = true,
        mergeTitleBarIntoLayout = function() end, -- ALT closes: no need to step over the cross
        items_per_page = 12,
        onMenuSelect = function(_, item)
            if item.sub then
                UIManager:close(m)
                self:openMenu(item.title or item.text, item.sub, reopen)
            elseif item.callback then
                UIManager:close(m)
                item.callback()
                if item.keep and not self.closed then reopen() end
            end
            return true
        end,
        close_callback = back, -- ALT: one level up
    }
    UIManager:show(m, nil, nil, math.floor((Screen:getWidth() - m.width) / 2), math.floor((Screen:getHeight() - m.height) / 2))
end

function XrealPlugin:navigationItems()
    local function send(name, ...)
        local args = { ... }
        return function() self.ui:handleEvent(Event:new(name, unpack(args))) end
    end
    return {
        { text = "Оглавление", callback = send("ShowToc") },
        { text = "Перейти к месту в книге", sub = function()
            local sub = {}
            for pct = 0, 95, 5 do
                table.insert(sub, { text = pct == 0 and "Начало" or pct .. " %", callback = send("GotoPercent", pct) })
            end
            return sub
        end },
        { text = "Закладка на этой странице: поставить / убрать", callback = send("ToggleBookmark") },
        { text = "Все закладки", callback = send("ShowBookmark") },
    }
end

function XrealPlugin:textItems()
    local cfg = self.ui.document.configurable
    local size, spacing, pages = cfg.font_size, cfg.line_spacing, cfg.visible_pages
    local face = self.ui.font.font_face
    return {
        { text = "Крупнее", keep = true, callback = function() self:setFontSize(size + 1) end },
        { text = "Мельче", keep = true, callback = function() self:setFontSize(size - 1) end },
        { text = "Размер: " .. size, title = "Размер текста", sub = function()
            local sub = {}
            for _, s in ipairs(FONT_SIZES) do
                table.insert(sub, { text = mark(s == size, tostring(s)), callback = function() self:setFontSize(s) end })
            end
            return sub
        end },
        { text = "Шрифт: " .. face, title = "Шрифт (свои: папка fonts рядом с books)", sub = function()
            local sub = {}
            local faces = require("document/credocument"):engineInit().getFontFaces()
            for _, name in ipairs(faces) do
                table.insert(sub, { text = mark(name == face, name), callback = function() self:setFont(name) end })
            end
            return sub
        end },
        { text = "Поля", title = "Поля", sub = function()
            local sub = {}
            for _, p in ipairs(MARGIN_PRESETS) do
                local on = cfg.h_page_margins[1] == p.h and cfg.t_page_margin == p.v
                table.insert(sub, {
                    text = mark(on, string.format("%s: по %d точек слева и справа", p.text, Screen:scaleBySize(p.h))),
                    callback = function() self:setMargins(p.h, p.v) end,
                })
            end
            return sub
        end },
        { text = string.format("Интервал между строками: %d %%", spacing), title = "Интервал между строками", sub = function()
            local sub = {}
            for _, pct in ipairs(LINE_SPACINGS) do
                table.insert(sub, { text = mark(pct == spacing, pct .. " %"), callback = function() self:setLineSpacing(pct) end })
            end
            return sub
        end },
        { text = pages == 2 and "Колонок: 2" or "Колонок: 1",
          callback = function() self:setVisiblePages(pages == 2 and 1 or 2) end },
    }
end

function XrealPlugin:zoomItems()
    local sub = {}
    for _, z in ipairs(ZOOM_MODES) do
        local on = self.ui.zooming.zoom_mode == z.mode and (self.ui.view.page_scroll and true or false) == z.scroll
        table.insert(sub, { text = mark(on, z.text), callback = function() self:setZoom(z) end })
    end
    return sub
end

function XrealPlugin:motionItems()
    local sub = {
        { text = mark(self.scroll_pps == 0 and self.auto_turn_sec == 0, "Листать самому"),
          callback = function() self:setAutoTurn(0) end },
    }
    if self.ui.rolling then
        for _, s in ipairs(SCROLL_SPEEDS) do
            table.insert(sub, {
                text = mark(self.scroll_pps == s.pps, string.format("Свиток: %s (%d пикс/с)", s.text, s.pps)),
                callback = function() self:setScrollSpeed(s.pps) end,
            })
        end
    end
    for _, sec in ipairs(AUTO_TURN) do
        table.insert(sub, {
            text = mark(self.scroll_pps == 0 and self.auto_turn_sec == sec, string.format("Страница каждые %d с", sec)),
            callback = function() self:setAutoTurn(sec) end,
        })
    end
    table.insert(sub, {
        text = "Останавливать, когда очки сняты: " .. (self.wear_pause and "да" or "нет"), keep = true,
        callback = function()
            self.wear_pause = not self.wear_pause
            self:persist("xreal_wear_pause", self.wear_pause)
        end,
    })
    return sub
end

function XrealPlugin:gestureItems()
    local function set(field, key, value)
        return function()
            self[field] = value
            self:persist(key, value)
            self:applyGestureConfig()
        end
    end
    local sub = {
        { text = "Стук по дужке (правая вперёд, левая назад): " .. (self.tap_enabled and "да" or "нет"), keep = true,
          callback = set("tap_enabled", "xreal_tap_enabled", not self.tap_enabled) },
        { text = "Быстрый поворот головы и обратно: " .. (self.head_enabled and "да" or "нет"), keep = true,
          callback = set("head_enabled", "xreal_head_enabled", not self.head_enabled) },
    }
    if self.head_enabled then
        for sens, name in ipairs{ "низкая", "средняя", "высокая" } do
            table.insert(sub, { text = mark(self.head_sens == sens - 1, "Чувствительность поворота: " .. name), keep = true,
                callback = set("head_sens", "xreal_head_sens", sens - 1) })
        end
    end
    return sub
end

function XrealPlugin:filterItems()
    local sub = {}
    for mode = 0, 3 do
        table.insert(sub, { text = mark(self.filter_mode == mode, FILTER_NAMES[mode]),
            callback = function() self:setFilter(mode) end })
    end
    return sub
end

function XrealPlugin:windowItems()
    local sub, cur = {}, Screen:getViewMode()
    for mode = 0, 2 do
        table.insert(sub, { text = mark(cur == mode, WINDOWS[mode].name .. ": " .. WINDOWS[mode].hint),
            callback = function() if mode ~= cur then self:setWindow(mode) end end })
    end
    return sub
end

--- KOReader's touch menu items as ours
function XrealPlugin:convertItems(src)
    local out = {}
    for _, it in ipairs(src or {}) do
        local text = it.text_func and it.text_func() or it.text
        if text and (not it.enabled_func or it.enabled_func()) then
            if it.checked_func then text = mark(it.checked_func(), text) end
            local item = { text = text }
            if it.sub_item_table or it.sub_item_table_func then
                item.sub = function()
                    return self:convertItems(it.sub_item_table or it.sub_item_table_func())
                end
            elseif it.tap_input or it.tap_input_func then
                item.callback = function() self:askText(it.tap_input or it.tap_input_func()) end
            else
                item.callback = function()
                    local cb = it.callback_func and it.callback_func() or it.callback
                    if cb then cb() end
                end
                item.keep = it.checked_func ~= nil
            end
            table.insert(out, item)
        end
    end
    return out
end

function XrealPlugin:askText(input)
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = input.title,
        input = input.input,
        input_hint = input.hint,
        buttons = {{
            { text = "Отмена", id = "close", callback = function() UIManager:close(dialog) end },
            { text = "ОК", is_enter_default = true, callback = function()
                local text = dialog:getInputText()
                UIManager:close(dialog)
                input.callback(text)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function XrealPlugin:syncItems()
    local items = {}
    self.ui.kosync:addToMainMenu(items)
    return self:convertItems(items.progress_sync and items.progress_sync.sub_item_table)
end

function XrealPlugin:mainItems()
    local ui, items = self.ui, {}
    local function add(item) table.insert(items, item) end

    if ui.document then
        add{ text = "Оглавление, переход, закладки", sub = function() return self:navigationItems() end }
        if ui.rolling then
            add{ text = "Текст: шрифт, размер, поля", sub = function() return self:textItems() end }
        else
            add{ text = "Как показывать страницу", sub = function() return self:zoomItems() end }
        end
        local motion = "сам"
        if ui.rolling and self.scroll_pps > 0 then
            motion = string.format("свиток %d пикс/с%s", self.scroll_pps, self.scroll_paused and ", пауза" or "")
        elseif self.auto_turn_sec > 0 then
            motion = string.format("каждые %d с", self.auto_turn_sec)
        end
        add{ text = "Листание: " .. motion, title = "Листание", sub = function() return self:motionItems() end }
    elseif ui.file_chooser then
        add{ text = "На папку выше", callback = function() ui.file_chooser:onFolderUp() end }
    end
    add{ text = "Цвета: " .. FILTER_NAMES[self.filter_mode], title = self.is_comics and "Цвета для комиксов" or "Цвета для книг",
         sub = function() return self:filterItems() end }
    add{ text = "Окно: " .. WINDOWS[Screen:getViewMode()].name, title = "Размер окна (книга откроется заново)",
         sub = function() return self:windowItems() end }
    if ui.document then
        add{ text = "Строка внизу (время, страница): показать / убрать", callback = function() self:toggleFooter() end }
    end
    add{ text = "Поставить экран перед глазами", callback = function()
        local f = io.open("/tmp/pose_recenter", "w") -- dpgdc watches for it
        if f then f:close() end
    end }
    add{ text = "Жесты", sub = function() return self:gestureItems() end }
    if ui.document and ui.kosync then
        add{ text = "Синхронизация между устройствами", sub = function() return self:syncItems() end }
    end
    if ui.document then
        add{ text = "Книги и комиксы", callback = function() ui:onHome() end }
    end
    add{ text = "Выйти из читалки", callback = function() self:cleanExit(0) end }
    return items
end

function XrealPlugin:showXrealMenu()
    self:suspendScroll()
    self:openMenu("+ / −  выбор    X  открыть    ALT  назад", function() return self:mainItems() end)
end

function XrealPlugin:addToMainMenu(menu_items)
    menu_items.xreal_glasses = {
        text = "XREAL One Pro",
        sorting_hint = "more_tools",
        callback = function() self:showXrealMenu() end,
    }
end

return XrealPlugin
