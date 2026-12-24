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
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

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

local FONT_SIZES = { 20, 24, 28, 32, 36, 42 }
local LINE_SPACINGS = { 115, 125, 135, 150 }

local XrealPlugin = WidgetContainer:extend{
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

    -- Give this plugin its own key_events table
    self.key_events = {}
    if self.ui.document then
        -- Override default reader Up/Down/Press/Back so 4 temple buttons work cleanly
        if self.ui.rolling and self.ui.rolling.key_events then
            self.ui.rolling.key_events.MoveUp = nil
            self.ui.rolling.key_events.MoveDown = nil
        end
        if self.ui.paging and self.ui.paging.key_events then
            self.ui.paging.key_events.GotoNextPos = nil
            self.ui.paging.key_events.GotoPrevPos = nil
        end
        if self.ui.config and self.ui.config.key_events then
            self.ui.config.key_events.ShowConfigMenu = nil
        end
        if self.ui.link and self.ui.link.key_events then
            self.ui.link.key_events.GotoSelectedPageLink = nil
        end
        if self.ui.back and self.ui.back.key_events then
            self.ui.back.key_events.Back = nil
        end

        self.key_events.XrealVolPrev = { { "Up" }, event = "GotoViewRel", args = -1 }
        self.key_events.XrealVolNext = { { "Down" }, event = "GotoViewRel", args = 1 }
        self.key_events.XrealMenuPress = { { "Press" }, event = "XrealShowMenu" }
        self.key_events.XrealMenuBack = { { "Back" }, event = "XrealShowMenu" }
    else
        -- In FileManager: Up/Down/Press navigate & open books, Back (ALT) opens XREAL Menu
        self.key_events.XrealMenuBack = { { "Back" }, event = "XrealShowMenu" }
    end

    -- Put our plugin first in UI dispatch order so our key bindings always win
    table.insert(self.ui, 1, self)

    self:schedulePoll()

    -- Show a short controls hint once per session when opening the first book
    if self.ui.document and not _G._xreal_hint_shown then
        _G._xreal_hint_shown = true
        UIManager:scheduleIn(0.6, function()
            UIManager:show(InfoMessage:new{
                text = "Управление XREAL:\n− / + : листать страницы\nX или ALT : открыть меню\n2× стук по дужкам / кивок : без рук",
                timeout = 3.5,
            })
        end)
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

function XrealPlugin:setFilter(mode, show_toast)
    mode = mode % 4
    self.filter_mode = mode
    G_reader_settings:saveSetting("xreal_color_filter", mode)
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
    G_reader_settings:saveSetting("copt_font_size", size)
    if self.ui and self.ui.document then
        self.ui:handleEvent(Event:new("SetFontSize", size))
    end
    UIManager:show(InfoMessage:new{
        text = string.format("Размер шрифта: %d", size),
        timeout = 1.2,
    })
end

function XrealPlugin:applyLineSpacing(pct)
    G_reader_settings:saveSetting("copt_line_spacing", pct)
    if self.ui and self.ui.document then
        self.ui:handleEvent(Event:new("SetLineSpace", pct))
    end
    UIManager:show(InfoMessage:new{
        text = string.format("Межстрочный интервал: %d%%", pct),
        timeout = 1.2,
    })
end

function XrealPlugin:applyMarginPreset(h, v)
    G_reader_settings:saveSetting("copt_h_page_margins", { h, h })
    G_reader_settings:saveSetting("copt_t_page_margin", v)
    G_reader_settings:saveSetting("copt_b_page_margin", v)
    if self.ui and self.ui.document then
        self.ui:handleEvent(Event:new("SetPageMargins", { h, v, h, v }))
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
        items_per_page = 8,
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
    local cur_font = G_reader_settings:readSetting("copt_font_size") or 28
    local cur_ls = G_reader_settings:readSetting("copt_line_spacing") or 135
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
                    { text = "Мельче (−2)",  callback = function() self:applyFontSize(math.max(14, cur_font - 2)) end },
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
        text = "Двойной стук по дужкам: " .. (self.tap_enabled and "ВКЛ" or "ВЫКЛ"),
        callback = function()
            self.tap_enabled = not self.tap_enabled
            G_reader_settings:saveSetting("xreal_tap_enabled", self.tap_enabled)
            self:applyGestureConfig()
            UIManager:show(InfoMessage:new{
                text = self.tap_enabled and "Двойной стук: ВКЛ" or "Двойной стук: ВЫКЛ",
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
                        G_reader_settings:saveSetting("xreal_head_enabled", self.head_enabled)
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
                        G_reader_settings:saveSetting("xreal_head_sens", 0)
                        self:applyGestureConfig()
                    end,
                },
                {
                    text = (self.head_sens == 1 and "[x] " or "[ ] ") .. "Чувствительность: Средняя",
                    callback = function()
                        self.head_sens = 1
                        G_reader_settings:saveSetting("xreal_head_sens", 1)
                        self:applyGestureConfig()
                    end,
                },
                {
                    text = (self.head_sens == 2 and "[x] " or "[ ] ") .. "Чувствительность: Высокая",
                    callback = function()
                        self.head_sens = 2
                        G_reader_settings:saveSetting("xreal_head_sens", 2)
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
            if self.ui and self.ui.document and self.ui.onClose then
                pcall(self.ui.onClose, self.ui)
            end
            UIManager:quit(0, true)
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
