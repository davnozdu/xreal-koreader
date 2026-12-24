--[[--
XREAL One Pro plugin for KOReader:
  - Dedicated 4-button vertical menu (Up/Down = +/-, Select = X, Back = ALT)
    so every setting, book browser, and exit works cleanly without a touchscreen.
  - Eye-comfort OLED color filters (Night OLED, Warm Amber, Day Paper, Comics)
  - Hands-free page turning via phost (/dev/shm/xreal_pose):
      * 2x right temple tap -> Next page
      * 2x left temple tap  -> Previous page
      * 3x right temple tap -> Cycle eye-comfort color filter
      * 3x left temple tap  -> Toggle head-flick page turning
      * Crisp head flick right / left -> Next / Previous page
  - Smart temple button navigation:
      * While reading: "+" Prev page, "-" Next page, "X" or "ALT" -> XREAL Menu
      * In file browser: "+"/"-" move, "X" open book/folder, "ALT" -> XREAL Menu
--]]

local Device = require("device")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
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
    -- Disable KOReader's touch-oriented exit confirmation popup; use our XREAL menu to exit cleanly
    G_reader_settings:saveSetting("back_to_exit", "disable")

    self:applyGestureConfig()

    -- Intercept the 4 XREAL temple keys at self.ui.handleEvent BEFORE propagateEvent(),
    -- because WidgetContainer:handleEvent dispatches to child modules (rolling/paging/
    -- keyselection/config/back) before checking self.ui.key_events.
    -- Popup menus/dialogs are above self.ui in UIManager's window stack, so they receive
    -- Up/Down/Press/Back normally when open.
    if not self.ui._xreal_wrapped then
        self.ui._xreal_wrapped = true
        local plugin = self
        local orig_handle = self.ui.handleEvent
        self.ui.handleEvent = function(ui, event)
            if event and (event.handler == "onKeyPress" or event.handler == "onKeyRepeat") and event.args and event.args[1] then
                local k = event.args[1].key
                if ui.document then
                    if k == "Up" then
                        return orig_handle(ui, Event:new("GotoViewRel", 1))
                    elseif k == "Down" then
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

    local th = os.getenv("XREAL_TEST_HOOK")
    if th and not _G._xreal_test_started then
        _G._xreal_test_started = true
        dofile(th)
    end
end

function XrealPlugin:onXrealShowMenu()
    self:showXrealMenu()
    return true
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

function XrealPlugin:openSubMenu(title, items)
    local m
    m = Menu:new{
        title = title,
        item_table = items,
        is_borderless = false,
        is_popout = true,
        width = 1040,
        height = 840,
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

function XrealPlugin:showXrealMenu()
    local cur_font = (self.ui and self.ui.doc_settings and self.ui.doc_settings:readSetting("copt_font_size"))
        or G_reader_settings:readSetting("copt_font_size") or 16
    local cur_ls = (self.ui and self.ui.doc_settings and self.ui.doc_settings:readSetting("copt_line_spacing"))
        or G_reader_settings:readSetting("copt_line_spacing") or 135
    local cur_pages = (self.ui and self.ui.doc_settings and self.ui.doc_settings:readSetting("copt_visible_pages"))
        or G_reader_settings:readSetting("copt_visible_pages") or 1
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
            text = string.format("Размер шрифта: %d", cur_font),
            callback = function()
                local sub = {
                    { text = "Крупнее (+2)", callback = function() self:applyFontSize(cur_font + 2) end },
                    { text = "Мельче (−2)",  callback = function() self:applyFontSize(math.max(10, cur_font - 2)) end },
                }
                for _, sz in ipairs(FONT_SIZES) do
                    local mark = (cur_font == sz) and "[x] " or "[ ] "
                    table.insert(sub, {
                        text = mark .. tostring(sz),
                        callback = function() self:applyFontSize(sz) end,
                    })
                end
                self:openSubMenu("Размер шрифта", sub)
            end,
        })

        table.insert(items, {
            text = (cur_pages == 2) and "Страниц на экране: 2 (разворот)" or "Страниц на экране: 1",
            callback = function()
                self:applyVisiblePages((cur_pages == 2) and 1 or 2)
            end,
        })

        table.insert(items, {
            text = "Центровка / поля под линзы",
            callback = function()
                local sub = {}
                for _, p in ipairs(MARGIN_PRESETS) do
                    table.insert(sub, {
                        text = p.text,
                        callback = function() self:applyMarginPreset(p.h, p.v) end,
                    })
                end
                self:openSubMenu("Центровка под линзы", sub)
            end,
        })

        table.insert(items, {
            text = string.format("Межстрочный интервал: %d%%", cur_ls),
            callback = function()
                local sub = {}
                for _, pct in ipairs(LINE_SPACINGS) do
                    local mark = (cur_ls == pct) and "[x] " or "[ ] "
                    table.insert(sub, {
                        text = mark .. tostring(pct) .. "%",
                        callback = function() self:applyLineSpacing(pct) end,
                    })
                end
                self:openSubMenu("Межстрочный интервал", sub)
            end,
        })

        table.insert(items, {
            text = "Оглавление книги",
            callback = function()
                self.ui:handleEvent(Event:new("ShowToc"))
            end,
        })
    end

    table.insert(items, {
        text = "Мгновенный стук по дужкам (R вперёд / L назад): " .. (self.tap_enabled and "ВКЛ" or "ВЫКЛ"),
        callback = function()
            self.tap_enabled = not self.tap_enabled
            self:persistSetting("xreal_tap_enabled", self.tap_enabled)
            self:applyGestureConfig()
            UIManager:show(InfoMessage:new{
                text = self.tap_enabled and "Стук по дужкам: ВКЛ" or "Стук по дужкам: ВЫКЛ",
                timeout = 1.3,
            })
        end,
    })

    table.insert(items, {
        text = "Кивок головой (" .. (sens_names[self.head_sens] or "Средняя") .. "): " .. (self.head_enabled and "ВКЛ" or "ВЫКЛ"),
        callback = function()
            local sub = {
                {
                    text = self.head_enabled and "Выключить кивок головой" or "Включить кивок головой",
                    callback = function()
                        self.head_enabled = not self.head_enabled
                        self:persistSetting("xreal_head_enabled", self.head_enabled)
                        self:applyGestureConfig()
                        UIManager:show(InfoMessage:new{
                            text = self.head_enabled and "Кивок головой: ВКЛ" or "Кивок головой: ВЫКЛ",
                            timeout = 1.3,
                        })
                    end,
                },
                {
                    text = (self.head_sens == 0 and "[x] " or "[ ] ") .. "Чувствительность: Низкая",
                    callback = function()
                        self.head_sens = 0
                        self:persistSetting("xreal_head_sens", 0)
                        self:applyGestureConfig()
                    end,
                },
                {
                    text = (self.head_sens == 1 and "[x] " or "[ ] ") .. "Чувствительность: Средняя",
                    callback = function()
                        self.head_sens = 1
                        self:persistSetting("xreal_head_sens", 1)
                        self:applyGestureConfig()
                    end,
                },
                {
                    text = (self.head_sens == 2 and "[x] " or "[ ] ") .. "Чувствительность: Высокая",
                    callback = function()
                        self.head_sens = 2
                        self:persistSetting("xreal_head_sens", 2)
                        self:applyGestureConfig()
                    end,
                },
            }
            self:openSubMenu("Листание кивком головы", sub)
        end,
    })

    table.insert(items, {
        text = "Выйти в лаунчер",
        callback = function()
            if self.ui and self.ui.document then
                if self.ui.saveSettings then pcall(self.ui.saveSettings, self.ui) end
                if self.ui.onClose then pcall(self.ui.onClose, self.ui) end
            end
            pcall(function() G_reader_settings:flush() end)
            if Device.screen and Device.screen.close then
                pcall(Device.screen.close, Device.screen)
            end
            ffi.C._exit(0)
        end,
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

function XrealPlugin:onCloseWidget()
    if self.poll_task then
        UIManager:unschedule(self.poll_task)
        self.poll_task = nil
    end
end

function XrealPlugin:pollGestures()
    if not Device.screen or not Device.screen.pollGesture then return end
    local g = Device.screen:pollGesture()
    if g == 0 then return end

    if g == 1 or g == 5 then
        if self.ui and self.ui.document then
            UIManager:sendEvent(Event:new("GotoViewRel", 1))
        end
    elseif g == 2 or g == 6 then
        if self.ui and self.ui.document then
            UIManager:sendEvent(Event:new("GotoViewRel", -1))
        end
    elseif g == 3 then
        self:setFilter(self.filter_mode + 1, true)
    elseif g == 4 then
        self.head_enabled = not self.head_enabled
        G_reader_settings:saveSetting("xreal_head_enabled", self.head_enabled)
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
