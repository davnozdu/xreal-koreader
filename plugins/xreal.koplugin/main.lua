--[[--
XREAL One Pro plugin for KOReader:
  - Dedicated 4-button vertical menu (Up/Down = +/-, Select = X, Back = ALT)
  - Eye-comfort OLED color filters (Night OLED, Warm Amber, Day Paper, Comics)
  - Dynamic centered viewport: Book (1120x920) <-> Wide 2-Page / Comics (1560x980)
  - 1-page / 2-page spread toggle, font family & size picker (+ /media_data/fonts)
  - Auto-turn timer with automatic pause when glasses are removed (/dev/cap_sensor)
  - Minimal bottom status bar (clock, page, %, chapter progress)
  - KOSync progress sync access
  - Instant zero-lag temple tap (R next / L prev) & gentle head-flick page turns
--]]

local Device = require("device")
local Event = require("ui/event")
local FontList = require("fontlist")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local time = require("ui/time")
local ffi = require("ffi")
ffi.cdef[[ void _exit(int status); ]]

if not Device.isXreal or not Device:isXreal() then
    return { disabled = true }
end

local FILTER_NAMES = {
    [0] = "Ночь OLED (кремовый на чёрном)",
    [1] = "Тёплый янтарь (перед сном)",
    [2] = "Дневная бумага (мягкая сепия)",
    [3] = "Комиксы / Оригинал (OLED 85%)",
}

local MARGIN_PRESETS = {
    { text = "Узкая колонка (поля 140×60 px)",         h = 140, v = 60 },
    { text = "Комфорт по центру (поля 80×40 px)",      h = 80,  v = 40 },
    { text = "Широкая колонка (поля 40×25 px)",        h = 40,  v = 25 },
    { text = "Комиксы / PDF (поля 10×10 px)",          h = 10,  v = 10 },
}

local FONT_SIZES = { 12, 14, 16, 18, 20, 22, 24, 28, 32, 36 }
local LINE_SPACINGS = { 115, 125, 135, 150 }
local AUTO_TURN_OPTIONS = {
    { sec = 0,  text = "Постранично: Выключено" },
    { sec = 15, text = "Постранично: каждые 15 сек" },
    { sec = 25, text = "Постранично: каждые 25 сек" },
    { sec = 35, text = "Постранично: каждые 35 сек" },
    { sec = 45, text = "Постранично: каждые 45 сек" },
    { sec = 60, text = "Постранично: каждые 60 сек" },
}
local SCROLL_SPEED_OPTIONS = {
    { pps = 0,  text = "Выключить свиток (постранично)" },
    { pps = 12, text = "Свиток: Очень медленно (12 px/с)" },
    { pps = 18, text = "Свиток: Спокойно (18 px/с)" },
    { pps = 28, text = "Свиток: Комфорт (28 px/с)" },
    { pps = 42, text = "Свиток: Быстро (42 px/с)" },
    { pps = 60, text = "Свиток: Очень быстро (60 px/с)" },
}

local XrealPlugin = InputContainer:extend{
    name = "xreal",
    is_doc_only = false,
}

function XrealPlugin:init()
    self.ui.menu:registerToMainMenu(self)

    -- Restore saved settings
    self.filter_mode = G_reader_settings:readSetting("xreal_color_filter") or 0
    if G_reader_settings:hasNot("xreal_tap_enabled") then
        G_reader_settings:makeTrue("xreal_tap_enabled")
    end
    self.tap_enabled = G_reader_settings:isTrue("xreal_tap_enabled")

    if G_reader_settings:hasNot("xreal_head_enabled") then
        G_reader_settings:makeTrue("xreal_head_enabled")
    end
    self.head_enabled = G_reader_settings:isTrue("xreal_head_enabled")
    self.head_sens = G_reader_settings:readSetting("xreal_head_sens") or 1

    self.auto_turn_sec = G_reader_settings:readSetting("xreal_auto_turn_sec") or 0
    self.scroll_pps = G_reader_settings:readSetting("xreal_scroll_pps") or 0
    self.scroll_paused = false
    self.scroll_frac = 0.0
    self.scroll_wear_tick = 0
    if G_reader_settings:hasNot("xreal_wear_pause") then
        G_reader_settings:makeTrue("xreal_wear_pause")
    end
    self.wear_pause = G_reader_settings:isTrue("xreal_wear_pause")
    self.auto_turn_elapsed = 0
    self.last_worn = 1

    -- Seed minimal status bar (clock, page, %, chapter) if footer not configured yet
    if G_reader_settings:hasNot("footer") then
        G_reader_settings:saveSetting("footer", {
            all_at_once = true,
            auto_refresh_time = true,
            chapter_progress = true,
            page_progress = true,
            pages_left = true,
            percentage = true,
            time = true,
            disable_progress_bar = false,
            height_factor = 0.6,
            text_font_size = 13,
        })
    end

    -- Disable KOReader's touch-oriented exit confirmation popup
    G_reader_settings:saveSetting("back_to_exit", "disable")

    self:applyGestureConfig()

    -- Intercept the 4 XREAL temple keys at self.ui.handleEvent BEFORE propagateEvent()
    if not self.ui._xreal_wrapped then
        self.ui._xreal_wrapped = true
        local plugin = self
        local orig_handle = self.ui.handleEvent
        self.ui.handleEvent = function(ui, event)
            if event and (event.handler == "onKeyPress" or event.handler == "onKeyRepeat") and event.args and event.args[1] then
                local k = event.args[1].key
                if ui.document then
                    if plugin.scroll_pps > 0 and ui.rolling and ui.view and ui.view.view_mode == "scroll" then
                        if k == "Up" then
                            -- Scroll forward ~120 px
                            ui.rolling:_gotoPos((ui.rolling.current_pos or 0) + 120)
                            return true
                        elseif k == "Down" then
                            -- Rewind backward ~120 px
                            ui.rolling:_gotoPos(math.max(0, (ui.rolling.current_pos or 0) - 120))
                            return true
                        elseif event.handler == "onKeyPress" and k == "Back" then
                            -- ALT toggles scroll pause/resume cleanly!
                            plugin:toggleScrollPause()
                            return true
                        elseif event.handler == "onKeyPress" and k == "Press" then
                            plugin:showXrealMenu()
                            return true
                        end
                    end
                    if k == "Up" then
                        plugin.auto_turn_elapsed = 0
                        return orig_handle(ui, Event:new("GotoViewRel", 1))
                    elseif k == "Down" then
                        plugin.auto_turn_elapsed = 0
                        return orig_handle(ui, Event:new("GotoViewRel", -1))
                    elseif event.handler == "onKeyPress" and (k == "Press" or k == "Back") then
                        plugin:showXrealMenu()
                        return true
                    end
                else
                    if event.handler == "onKeyPress" and k == "Back" then
                        plugin:showXrealMenu()
                        return true
                    end
                end
            end
            return orig_handle(ui, event)
        end
    end

    self:schedulePoll()
    self:scheduleAutoTurn()
    if self.scroll_pps > 0 and self.ui.document then
        UIManager:scheduleIn(0.4, function()
            if self.ui and self.ui.view and self.ui.view.view_mode ~= "scroll" then
                self.ui:handleEvent(Event:new("SetViewMode", "scroll"))
            end
            self:scheduleScroll()
        end)
    end

    local th = os.getenv("XREAL_TEST_HOOK")
    if th and not _G._xreal_test_started then
        _G._xreal_test_started = true
        dofile(th)
    end
end

function XrealPlugin:applyGestureConfig()
    if Device.screen and Device.screen.configGestures then
        Device.screen:configGestures(self.tap_enabled, self.head_enabled, self.head_sens)
    end
end

function XrealPlugin:persistSetting(key, value)
    G_reader_settings:saveSetting(key, value)
    pcall(function() G_reader_settings:flush() end)
    if self.ui and self.ui.doc_settings then
        self.ui.doc_settings:saveSetting(key, value)
        pcall(function() self.ui.doc_settings:flush() end)
    end
end

function XrealPlugin:cleanExit(code)
    if self.ui and self.ui.document then
        if self.ui.saveSettings then pcall(self.ui.saveSettings, self.ui) end
        if self.ui.onClose then pcall(self.ui.onClose, self.ui) end
    end
    pcall(function() G_reader_settings:flush() end)
    if Device.screen and Device.screen.close then
        pcall(Device.screen.close, Device.screen)
    end
    ffi.C._exit(code or 0)
end

function XrealPlugin:setFilter(mode, show_toast)
    mode = mode % 4
    self.filter_mode = mode
    self:persistSetting("xreal_color_filter", mode)
    if Device.screen and Device.screen.setColorFilter then
        Device.screen:setColorFilter(mode)
    end
    if show_toast then
        UIManager:show(InfoMessage:new{
            text = "Фильтр: " .. (FILTER_NAMES[mode] or tostring(mode)),
            timeout = 1.5,
        })
    end
end

function XrealPlugin:applyFontSize(size)
    self:persistSetting("copt_font_size", size)
    if self.ui and self.ui.document then
        self.ui:handleEvent(Event:new("SetFontSize", size))
        if self.ui.saveSettings then pcall(self.ui.saveSettings, self.ui) end
    end
    UIManager:show(InfoMessage:new{
        text = string.format("Размер шрифта: %d (сохранено)", size),
        timeout = 1.2,
    })
end

function XrealPlugin:applyFontFamily(font_name)
    self:persistSetting("font", font_name)
    if self.ui and self.ui.document then
        self.ui:handleEvent(Event:new("SetFont", font_name))
        if self.ui.saveSettings then pcall(self.ui.saveSettings, self.ui) end
    end
    UIManager:show(InfoMessage:new{
        text = "Шрифт: " .. font_name,
        timeout = 1.3,
    })
end

function XrealPlugin:applyVisiblePages(pages)
    pages = (pages == 2) and 2 or 1
    self:persistSetting("copt_visible_pages", pages)
    if self.ui and self.ui.document then
        self.ui:handleEvent(Event:new("SetVisiblePages", pages))
        if self.ui.saveSettings then pcall(self.ui.saveSettings, self.ui) end
    end
    UIManager:show(InfoMessage:new{
        text = (pages == 2) and "Режим: 2 страницы (разворот)" or "Режим: 1 страница",
        timeout = 1.3,
    })
end

function XrealPlugin:applyLineSpacing(pct)
    self:persistSetting("copt_line_spacing", pct)
    if self.ui and self.ui.document then
        self.ui:handleEvent(Event:new("SetLineSpace", pct))
        if self.ui.saveSettings then pcall(self.ui.saveSettings, self.ui) end
    end
    UIManager:show(InfoMessage:new{
        text = string.format("Межстрочный интервал: %d%%", pct),
        timeout = 1.2,
    })
end

function XrealPlugin:applyMarginPreset(h, v)
    self:persistSetting("copt_h_page_margins", { h, h })
    self:persistSetting("copt_t_page_margin", v)
    self:persistSetting("copt_b_page_margin", v)
    if self.ui and self.ui.document then
        self.ui:handleEvent(Event:new("SetPageMargins", { h, v, h, v }))
        if self.ui.saveSettings then pcall(self.ui.saveSettings, self.ui) end
    end
    UIManager:show(InfoMessage:new{
        text = string.format("Поля обновлены: %d×%d px", h, v),
        timeout = 1.5,
    })
end

function XrealPlugin:setAutoTurn(sec)
    self.auto_turn_sec = sec
    self.auto_turn_elapsed = 0
    if sec > 0 and self.scroll_pps > 0 then
        self:setScrollSpeed(0, true)
    end
    self:persistSetting("xreal_auto_turn_sec", sec)
    UIManager:show(InfoMessage:new{
        text = (sec > 0) and string.format("Автолистание: каждые %d сек (пауза при снятии очков)", sec)
                         or "Автолистание: ВЫКЛ",
        timeout = 1.8,
    })
end

function XrealPlugin:setScrollSpeed(pps, silent)
    self.scroll_pps = pps
    self.scroll_paused = false
    self.scroll_frac = 0.0
    self:persistSetting("xreal_scroll_pps", pps)
    if pps > 0 then
        self.auto_turn_sec = 0
        self:persistSetting("xreal_auto_turn_sec", 0)
        if self.ui and self.ui.document and self.ui.view and self.ui.view.view_mode ~= "scroll" then
            self.ui:handleEvent(Event:new("SetViewMode", "scroll"))
        end
        self:scheduleScroll()
        if not silent then
            UIManager:show(InfoMessage:new{
                text = string.format("Свиток: %d px/с\nALT / стук слева — пауза | −/+ — отмотка", pps),
                timeout = 2.0,
            })
        end
    else
        if self.scroll_task then
            UIManager:unschedule(self.scroll_task)
            self.scroll_task = nil
        end
        if self.ui and self.ui.document and self.ui.view and self.ui.view.view_mode == "scroll" then
            self.ui:handleEvent(Event:new("SetViewMode", "page"))
        end
        if not silent then
            UIManager:show(InfoMessage:new{
                text = "Свиток выключен (постраничный режим)",
                timeout = 1.5,
            })
        end
    end
end

function XrealPlugin:toggleScrollPause()
    if self.scroll_pps <= 0 then return end
    self.scroll_paused = not self.scroll_paused
    UIManager:show(InfoMessage:new{
        text = self.scroll_paused and "Свиток: ПАУЗА" or "Свиток: ПРОДОЛЖИТЬ",
        timeout = 1.0,
    })
end

function XrealPlugin:toggleStatusBar()
    if self.ui then
        self.ui:handleEvent(Event:new("ToggleFooterMode"))
        pcall(function() G_reader_settings:flush() end)
    end
end

function XrealPlugin:openSubMenu(title, items)
    local sw = Device.screen:getWidth()
    local sh = Device.screen:getHeight()
    local m
    m = Menu:new{
        title = title,
        item_table = items,
        is_borderless = false,
        is_popout = true,
        width = math.min(sw - 60, 1100),
        height = math.min(sh - 60, 860),
        single_line = true,
        items_per_page = 12,
        onMenuSelect = function(_, item)
            if item and item.callback then
                UIManager:close(m)
                item.callback()
            end
        end,
    }
    UIManager:show(m)
end

function XrealPlugin:openFontMenu()
    local cur_font = (self.ui and self.ui.doc_settings and self.ui.doc_settings:readSetting("font"))
        or G_reader_settings:readSetting("font") or "Noto Serif"
    local sub = {}
    local fonts = FontList:getFontList() or {}
    for _, name in ipairs(fonts) do
        local mark = (name == cur_font) and "[x] " or "[ ] "
        table.insert(sub, {
            text = mark .. name,
            callback = function() self:applyFontFamily(name) end,
        })
    end
    if #sub == 0 then
        table.insert(sub, { text = "Шрифты не найдены (кладите .ttf в /media_data/fonts)" })
    end
    self:openSubMenu("Шрифт книги (+ /media_data/fonts)", sub)
end

function XrealPlugin:openKosyncMenu()
    local kosync = self.ui and self.ui.kosync
    if not kosync then
        UIManager:show(InfoMessage:new{
            text = "Плагин KOSync недоступен в этом экране (откройте книгу)",
            timeout = 2,
        })
        return
    end
    local items = {}
    kosync:addToMainMenu(items)
    local entry = items.progress_sync
    local function buildSub(src)
        local out = {}
        for _, it in ipairs(src or {}) do
            local label = type(it.text_func) == "function" and it.text_func() or it.text
            if label then
                if it.callback then
                    table.insert(out, { text = label, callback = it.callback })
                elseif it.sub_item_table then
                    table.insert(out, {
                        text = label .. "...",
                        callback = function()
                            self:openSubMenu(label, buildSub(it.sub_item_table))
                        end,
                    })
                end
            end
        end
        return out
    end
    if entry and entry.sub_item_table then
        self:openSubMenu("Синхронизация прогресса (KOSync)", buildSub(entry.sub_item_table))
    else
        UIManager:show(InfoMessage:new{ text = "KOSync не инициализирован", timeout = 2 })
    end
end

function XrealPlugin:showXrealMenu()
    local cur_font_size = (self.ui and self.ui.doc_settings and self.ui.doc_settings:readSetting("copt_font_size"))
        or G_reader_settings:readSetting("copt_font_size") or 16
    local cur_font_name = (self.ui and self.ui.doc_settings and self.ui.doc_settings:readSetting("font"))
        or G_reader_settings:readSetting("font") or "Noto Serif"
    local cur_ls = (self.ui and self.ui.doc_settings and self.ui.doc_settings:readSetting("copt_line_spacing"))
        or G_reader_settings:readSetting("copt_line_spacing") or 135
    local cur_pages = (self.ui and self.ui.doc_settings and self.ui.doc_settings:readSetting("copt_visible_pages"))
        or G_reader_settings:readSetting("copt_visible_pages") or 1
    local view_mode = (Device.screen and Device.screen.getViewMode) and Device.screen:getViewMode() or 0
    local sens_names = { [0] = "Низкая", [1] = "Средняя", [2] = "Высокая" }

    local items = {}

    if self.ui.document then
        table.insert(items, {
            text = "Книги и комиксы (/media_data/books)",
            callback = function()
                local FileManager = require("apps/filemanager/filemanager")
                self.ui:onClose()
                FileManager:showFiles("/media_data/books")
            end,
        })
    else
        table.insert(items, {
            text = "На уровень выше (папка ..)",
            callback = function()
                if self.ui.file_chooser and self.ui.file_chooser.onFolderUp then
                    self.ui.file_chooser:onFolderUp()
                end
            end,
        })
    end

    table.insert(items, {
        text = "Фильтр: " .. (FILTER_NAMES[self.filter_mode] or ""),
        callback = function()
            local sub = {}
            for mode = 0, 3 do
                local mark = (self.filter_mode == mode) and "[x] " or "[ ] "
                table.insert(sub, {
                    text = mark .. FILTER_NAMES[mode],
                    callback = function() self:setFilter(mode, true) end,
                })
            end
            self:openSubMenu("Цветовой фильтр для глаз", sub)
        end,
    })

    if self.ui.document then
        table.insert(items, {
            text = string.format("Шрифт: %s (%d)", cur_font_name, cur_font_size),
            callback = function()
                local sub = {
                    { text = "Выбрать гарнитуру шрифта...", callback = function() self:openFontMenu() end },
                    { text = "Крупнее (+2)", callback = function() self:applyFontSize(cur_font_size + 2) end },
                    { text = "Мельче (−2)",  callback = function() self:applyFontSize(math.max(10, cur_font_size - 2)) end },
                }
                for _, sz in ipairs(FONT_SIZES) do
                    local mark = (cur_font_size == sz) and "[x] " or "[ ] "
                    table.insert(sub, {
                        text = mark .. "Размер " .. tostring(sz),
                        callback = function() self:applyFontSize(sz) end,
                    })
                end
                self:openSubMenu("Шрифт и размер", sub)
            end,
        })

        table.insert(items, {
            text = (cur_pages == 2) and "Страниц на экране: 2 (разворот)" or "Страниц на экране: 1",
            callback = function()
                self:applyVisiblePages((cur_pages == 2) and 1 or 2)
            end,
        })
    end

    table.insert(items, {
        text = (view_mode == 1) and "Ширина окна: Широкий 1560×980 (Комиксы / 2 стр.)"
                                 or "Ширина окна: Книга 1120×920 (по центру)",
        callback = function()
            local next_mode = (view_mode == 1) and 0 or 1
            if Device.screen and Device.screen.setViewMode then
                Device.screen:setViewMode(next_mode)
            end
            -- Exit with 85 so koreader.sh immediately restarts right back into the same book
            self:cleanExit(85)
        end,
    })

    if self.ui.document then
        local auto_label
        if self.scroll_pps > 0 then
            auto_label = string.format("Свиток: %d px/с%s", self.scroll_pps, self.scroll_paused and " (ПАУЗА)" or "")
        elseif self.auto_turn_sec > 0 then
            auto_label = string.format("Автолистание: %d с", self.auto_turn_sec)
        else
            auto_label = "Свиток / Автолистание: ВЫКЛ"
        end
        table.insert(items, {
            text = auto_label,
            callback = function()
                local sub = {}
                if self.scroll_pps > 0 then
                    table.insert(sub, {
                        text = self.scroll_paused and "Продолжить свиток" or "Пауза свитка",
                        callback = function() self:toggleScrollPause() end,
                    })
                end
                for _, opt in ipairs(SCROLL_SPEED_OPTIONS) do
                    local mark = (self.scroll_pps == opt.pps) and "[x] " or "[ ] "
                    table.insert(sub, {
                        text = mark .. opt.text,
                        callback = function() self:setScrollSpeed(opt.pps) end,
                    })
                end
                for _, opt in ipairs(AUTO_TURN_OPTIONS) do
                    if opt.sec > 0 then
                        local mark = (self.auto_turn_sec == opt.sec and self.scroll_pps == 0) and "[x] " or "[ ] "
                        table.insert(sub, {
                            text = mark .. opt.text,
                            callback = function() self:setAutoTurn(opt.sec) end,
                        })
                    end
                end
                table.insert(sub, {
                    text = "Пауза при снятии очков: " .. (self.wear_pause and "ВКЛ" or "ВЫКЛ"),
                    callback = function()
                        self.wear_pause = not self.wear_pause
                        self:persistSetting("xreal_wear_pause", self.wear_pause)
                        UIManager:show(InfoMessage:new{
                            text = self.wear_pause and "Пауза при снятии очков: ВКЛ" or "Пауза при снятии очков: ВЫКЛ",
                            timeout = 1.5,
                        })
                    end,
                })
                self:openSubMenu("Плавный свиток и автолистание", sub)
            end,
        })

        table.insert(items, {
            text = "Поля, интервал, строка статуса и оглавление...",
            callback = function()
                local sub = {
                    {
                        text = "Центровка / поля под линзы...",
                        callback = function()
                            local msub = {}
                            for _, p in ipairs(MARGIN_PRESETS) do
                                table.insert(msub, {
                                    text = p.text,
                                    callback = function() self:applyMarginPreset(p.h, p.v) end,
                                })
                            end
                            self:openSubMenu("Поля под линзы", msub)
                        end,
                    },
                    {
                        text = string.format("Межстрочный интервал: %d%%...", cur_ls),
                        callback = function()
                            local lsub = {}
                            for _, pct in ipairs(LINE_SPACINGS) do
                                local mark = (cur_ls == pct) and "[x] " or "[ ] "
                                table.insert(lsub, {
                                    text = mark .. tostring(pct) .. "%",
                                    callback = function() self:applyLineSpacing(pct) end,
                                })
                            end
                            self:openSubMenu("Межстрочный интервал", lsub)
                        end,
                    },
                    {
                        text = "Переключить строку статуса (часы / % / глава)",
                        callback = function() self:toggleStatusBar() end,
                    },
                    {
                        text = "Оглавление книги",
                        callback = function() self.ui:handleEvent(Event:new("ShowToc")) end,
                    },
                    {
                        text = "Синхронизация прогресса (KOSync)...",
                        callback = function() self:openKosyncMenu() end,
                    },
                }
                self:openSubMenu("Оформление, оглавление и синхронизация", sub)
            end,
        })
    end

    table.insert(items, {
        text = "Жесты: стук " .. (self.tap_enabled and "ВКЛ" or "ВЫКЛ")
            .. " | кивок " .. (self.head_enabled and (sens_names[self.head_sens] or "Ср.") or "ВЫКЛ"),
        callback = function()
            local sub = {
                {
                    text = "Мгновенный стук по дужкам (R вперёд / L назад): " .. (self.tap_enabled and "ВКЛ" or "ВЫКЛ"),
                    callback = function()
                        self.tap_enabled = not self.tap_enabled
                        self:persistSetting("xreal_tap_enabled", self.tap_enabled)
                        self:applyGestureConfig()
                    end,
                },
                {
                    text = "Кивок головой (вправо / влево): " .. (self.head_enabled and "ВКЛ" or "ВЫКЛ"),
                    callback = function()
                        self.head_enabled = not self.head_enabled
                        self:persistSetting("xreal_head_enabled", self.head_enabled)
                        self:applyGestureConfig()
                    end,
                },
                {
                    text = (self.head_sens == 0 and "[x] " or "[ ] ") .. "Чувствительность кивка: Низкая",
                    callback = function()
                        self.head_sens = 0
                        self:persistSetting("xreal_head_sens", 0)
                        self:applyGestureConfig()
                    end,
                },
                {
                    text = (self.head_sens == 1 and "[x] " or "[ ] ") .. "Чувствительность кивка: Средняя",
                    callback = function()
                        self.head_sens = 1
                        self:persistSetting("xreal_head_sens", 1)
                        self:applyGestureConfig()
                    end,
                },
                {
                    text = (self.head_sens == 2 and "[x] " or "[ ] ") .. "Чувствительность кивка: Высокая",
                    callback = function()
                        self.head_sens = 2
                        self:persistSetting("xreal_head_sens", 2)
                        self:applyGestureConfig()
                    end,
                },
            }
            self:openSubMenu("Управление жестами без рук", sub)
        end,
    })

    table.insert(items, {
        text = "Выйти в лаунчер",
        callback = function() self:cleanExit(0) end,
    })

    self:openSubMenu("XREAL KOReader  (+/− выбор, X ок, ALT назад)", items)
end

function XrealPlugin:schedulePoll()
    if self.poll_task then
        UIManager:unschedule(self.poll_task)
    end
    self.poll_task = function()
        self:pollGestures()
        UIManager:scheduleIn(0.05, self.poll_task)
    end
    UIManager:scheduleIn(0.05, self.poll_task)
end

function XrealPlugin:scheduleAutoTurn()
    if self.auto_task then
        UIManager:unschedule(self.auto_task)
    end
    self.auto_task = function()
        self:tickAutoTurn()
        UIManager:scheduleIn(1.0, self.auto_task)
    end
    UIManager:scheduleIn(1.0, self.auto_task)
end

function XrealPlugin:hasBlockingOverlay()
    local stack = UIManager._window_stack
    if not stack or #stack == 0 then return true end
    local ui_idx
    for i = #stack, 1, -1 do
        if stack[i].widget == self.ui then
            ui_idx = i
            break
        end
    end
    if not ui_idx then return true end
    for i = ui_idx + 1, #stack do
        local w = stack[i].widget
        if w and not w.timeout and not w.toast then
            return true
        end
    end
    return false
end

function XrealPlugin:tickAutoTurn()
    if not self.auto_turn_sec or self.auto_turn_sec <= 0 then return end
    if not self.ui or not self.ui.document then return end
    -- Pause while a menu/dialog is open on top of the book (allow brief timed toasts)
    if self:hasBlockingOverlay() then return end

    -- Pause automatically when glasses are removed (/dev/cap_sensor)
    if self.wear_pause and Device.screen and Device.screen.isWorn then
        local worn = Device.screen:isWorn()
        if worn == 0 then
            self.last_worn = 0
            return
        elseif worn == 1 and self.last_worn == 0 then
            self.last_worn = 1
            -- Gently reset half the timer so user has time to refocus after putting glasses back on
            if self.auto_turn_elapsed > math.floor(self.auto_turn_sec / 2) then
                self.auto_turn_elapsed = math.floor(self.auto_turn_sec / 2)
            end
        end
    end

    self.auto_turn_elapsed = self.auto_turn_elapsed + 1
    if self.auto_turn_elapsed >= self.auto_turn_sec then
        self.auto_turn_elapsed = 0
        UIManager:sendEvent(Event:new("GotoViewRel", 1))
    end
end

function XrealPlugin:scheduleScroll()
    if self.scroll_task then
        UIManager:unschedule(self.scroll_task)
    end
    self.scroll_last_t = time.now()
    local interval = 0.055 -- target ~18 fps, paced by real wall-clock dt
    self.scroll_task = function()
        if self.scroll_pps > 0 then
            self:tickScroll()
            UIManager:scheduleIn(interval, self.scroll_task)
        else
            self.scroll_task = nil
            self.scroll_last_t = nil
        end
    end
    UIManager:scheduleIn(interval, self.scroll_task)
end

function XrealPlugin:tickScroll()
    if self.scroll_pps <= 0 or self.scroll_paused then
        self.scroll_last_t = nil
        return
    end
    if not self.ui or not self.ui.document or not self.ui.rolling then
        self.scroll_last_t = nil
        return
    end
    if not self.ui.view or self.ui.view.view_mode ~= "scroll" then
        self.scroll_last_t = nil
        return
    end
    -- Auto-pause while any menu or dialog is open on top of the book (allow brief timed toasts)
    if self:hasBlockingOverlay() then
        self.scroll_last_t = nil
        return
    end

    -- Poll wear sensor once per second (~every 16 ticks)
    if self.wear_pause and Device.screen and Device.screen.isWorn then
        self.scroll_wear_tick = (self.scroll_wear_tick + 1) % 16
        if self.scroll_wear_tick == 0 then
            local worn = Device.screen:isWorn()
            if worn == 0 or worn == 1 then
                self.last_worn = worn
            end
        end
        if self.last_worn == 0 then
            self.scroll_last_t = nil
            return
        end
    end

    local now = time.now()
    local dt = self.scroll_last_t and time.to_s(time.since(self.scroll_last_t)) or 0.055
    self.scroll_last_t = now
    if dt < 0.01 then dt = 0.01 elseif dt > 0.25 then dt = 0.25 end

    self.scroll_frac = self.scroll_frac + self.scroll_pps * dt
    local step = math.floor(self.scroll_frac)
    if step >= 1 then
        self.scroll_frac = self.scroll_frac - step
        self.ui.rolling:_gotoPos((self.ui.rolling.current_pos or 0) + step)
    end
end

function XrealPlugin:onCloseWidget()
    if self.poll_task then
        UIManager:unschedule(self.poll_task)
        self.poll_task = nil
    end
    if self.auto_task then
        UIManager:unschedule(self.auto_task)
        self.auto_task = nil
    end
    if self.scroll_task then
        UIManager:unschedule(self.scroll_task)
        self.scroll_task = nil
    end
end

function XrealPlugin:pollGestures()
    if not Device.screen or not Device.screen.pollGesture then return end
    local g = Device.screen:pollGesture()
    if g == 0 then return end

    if g == 1 or g == 5 then
        if self.ui and self.ui.document then
            if self.scroll_pps > 0 and self.ui.rolling and self.ui.view and self.ui.view.view_mode == "scroll" then
                self.ui.rolling:_gotoPos((self.ui.rolling.current_pos or 0) + 120)
            else
                self.auto_turn_elapsed = 0
                UIManager:sendEvent(Event:new("GotoViewRel", 1))
            end
        end
    elseif g == 2 or g == 6 then
        if self.ui and self.ui.document then
            if self.scroll_pps > 0 and self.ui.rolling and self.ui.view and self.ui.view.view_mode == "scroll" then
                if g == 2 then
                    -- Left temple tap toggles scroll pause/resume!
                    self:toggleScrollPause()
                else
                    -- Left head flick rewinds ~120 px
                    self.ui.rolling:_gotoPos(math.max(0, (self.ui.rolling.current_pos or 0) - 120))
                end
            else
                self.auto_turn_elapsed = 0
                UIManager:sendEvent(Event:new("GotoViewRel", -1))
            end
        end
    elseif g == 3 then
        self:setFilter(self.filter_mode + 1, true)
    elseif g == 4 then
        self.head_enabled = not self.head_enabled
        self:persistSetting("xreal_head_enabled", self.head_enabled)
        self:applyGestureConfig()
        UIManager:show(InfoMessage:new{
            text = self.head_enabled and "Листание кивком головы: ВКЛ" or "Листание кивком головы: ВЫКЛ",
            timeout = 1.5,
        })
    end
end

function XrealPlugin:addToMainMenu(menu_items)
    menu_items.xreal_glasses = {
        text = "XREAL One Pro (экран и жесты)",
        sorting_hint = "more_tools",
        callback = function() self:showXrealMenu() end,
    }
end

return XrealPlugin
