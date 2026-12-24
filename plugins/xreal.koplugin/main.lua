--[[--
XREAL One Pro plugin for KOReader:
  - Eye-comfort OLED color filters (Night OLED, Warm Amber, Day Paper, Comics)
  - Hands-free page turning via phost (/dev/shm/xreal_pose):
      * 2x right temple tap -> Next page
      * 2x left temple tap  -> Previous page
      * 3x right temple tap -> Cycle eye-comfort color filter
      * 3x left temple tap  -> Toggle head-flick page turning
      * Crisp head flick right / left -> Next / Previous page
  - Smart temple button navigation while reading:
      * "+" (Up)   -> Previous page
      * "-" (Down) -> Next page
      * "X" (Press) / "ALT" (Back) -> Open top menu
  - Quick lens-centered margin presets for AR optics
--]]

local Device = require("device")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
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
    { text = "Центр — узкий (поля 320 px, минимум движения глаз)", h = 320, v = 100 },
    { text = "Центр — комфорт (поля 260 px, по умолчанию)",       h = 260, v = 90  },
    { text = "Широкий (поля 160 px)",                             h = 160, v = 60  },
    { text = "Для комиксов / PDF (поля 40 px)",                   h = 40,  v = 20  },
}

local XrealPlugin = WidgetContainer:extend{
    name = "xreal",
    is_doc_only = false,
}

function XrealPlugin:init()
    self.ui.menu:registerToMainMenu(self)

    -- Restore saved settings
    self.filter_mode = G_reader_settings:readSetting("xreal_color_filter") or 0
    self.tap_enabled = G_reader_settings:isTrue("xreal_tap_enabled")
    if G_reader_settings:hasNot("xreal_tap_enabled") then
        self.tap_enabled = true
        G_reader_settings:makeTrue("xreal_tap_enabled")
    end
    self.head_enabled = G_reader_settings:isTrue("xreal_head_enabled")
    if G_reader_settings:hasNot("xreal_head_enabled") then
        self.head_enabled = true
        G_reader_settings:makeTrue("xreal_head_enabled")
    end
    self.head_sens = G_reader_settings:readSetting("xreal_head_sens") or 1

    self:applyGestureConfig()

    -- Bind volume buttons (+) / (-) to Prev / Next page while reading a document
    if self.ui.document then
        self.key_events.XrealVolPrev = { { "Up" }, event = "GotoViewRel", args = -1 }
        self.key_events.XrealVolNext = { { "Down" }, event = "GotoViewRel", args = 1 }
        self.key_events.XrealOpenMenu = { { "Press" }, event = "ShowMenu" }
    end

    self:schedulePoll()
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

function XrealPlugin:applyMarginPreset(h, v)
    G_reader_settings:saveSetting("copt_h_page_margins", { h, h })
    G_reader_settings:saveSetting("copt_t_page_margin", v)
    G_reader_settings:saveSetting("copt_b_page_margin", v)
    if self.ui and self.ui.document and self.ui.configurable then
        self.ui.configurable.h_page_margins = { h, h }
        self.ui.configurable.t_page_margin = v
        self.ui.configurable.b_page_margin = v
        self.ui:handleEvent(Event:new("MarginUpdate", { h, v, h, v }))
    end
    UIManager:show(InfoMessage:new{
        text = string.format("Поля обновлены: %d×%d px", h, v),
        timeout = 1.5,
    })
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
        -- 2x right temple tap OR right head flick -> Next page
        if self.ui and self.ui.document then
            UIManager:sendEvent(Event:new("GotoViewRel", 1))
        end
    elseif g == 2 or g == 6 then
        -- 2x left temple tap OR left head flick -> Previous page
        if self.ui and self.ui.document then
            UIManager:sendEvent(Event:new("GotoViewRel", -1))
        end
    elseif g == 3 then
        -- 3x right temple tap -> Cycle color filter
        self:setFilter(self.filter_mode + 1, true)
    elseif g == 4 then
        -- 3x left temple tap -> Toggle head-flick page turn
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
    local filter_sub = {}
    for mode = 0, 3 do
        table.insert(filter_sub, {
            text = FILTER_NAMES[mode],
            checked_func = function() return self.filter_mode == mode end,
            callback = function() self:setFilter(mode, true) end,
        })
    end

    local margin_sub = {}
    for _, p in ipairs(MARGIN_PRESETS) do
        table.insert(margin_sub, {
            text = p.text,
            callback = function() self:applyMarginPreset(p.h, p.v) end,
        })
    end

    menu_items.xreal_glasses = {
        text = "XREAL One Pro (экран и жесты)",
        sorting_hint = "more_tools",
        sub_item_table = {
            {
                text = "Цветовой фильтр для глаз",
                sub_item_table = filter_sub,
            },
            {
                text = "Центровка / поля под линзы",
                sub_item_table = margin_sub,
            },
            {
                text = "Двойной стук по дужкам (R вперёд / L назад)",
                checked_func = function() return self.tap_enabled end,
                callback = function()
                    self.tap_enabled = not self.tap_enabled
                    G_reader_settings:saveSetting("xreal_tap_enabled", self.tap_enabled)
                    self:applyGestureConfig()
                end,
            },
            {
                text = "Листание кивком головы (вправо / влево)",
                checked_func = function() return self.head_enabled end,
                callback = function()
                    self.head_enabled = not self.head_enabled
                    G_reader_settings:saveSetting("xreal_head_enabled", self.head_enabled)
                    self:applyGestureConfig()
                end,
            },
            {
                text = "Чувствительность кивка головы",
                sub_item_table = {
                    {
                        text = "Низкая (меньше случайных срабатываний)",
                        checked_func = function() return self.head_sens == 0 end,
                        callback = function()
                            self.head_sens = 0
                            G_reader_settings:saveSetting("xreal_head_sens", 0)
                            self:applyGestureConfig()
                        end,
                    },
                    {
                        text = "Средняя (по умолчанию)",
                        checked_func = function() return self.head_sens == 1 end,
                        callback = function()
                            self.head_sens = 1
                            G_reader_settings:saveSetting("xreal_head_sens", 1)
                            self:applyGestureConfig()
                        end,
                    },
                    {
                        text = "Высокая (лёгкий кивок)",
                        checked_func = function() return self.head_sens == 2 end,
                        callback = function()
                            self.head_sens = 2
                            G_reader_settings:saveSetting("xreal_head_sens", 2)
                            self:applyGestureConfig()
                        end,
                    },
                },
            },
        },
    }
end

return XrealPlugin
