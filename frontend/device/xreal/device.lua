local Generic = require("device/generic/device")
local logger = require("logger")

local function yes() return true end
local function no() return false end

local Xreal = Generic:extend{
    isXreal = yes,
    model = "XREAL One Pro",
    ota_model = "xreal-aarch64",
    hasEinkScreen = no,
    hasColorScreen = yes,
    isTouchDevice = no,
    hasKeys = yes,
    hasDPad = yes,
    useDPadAsActionKeys = yes,
    hasKeyboard = no,
    supportsExternalKeyboard = yes,
    hasBattery = no,
    hasFrontlight = no,
    hasWifiToggle = no,
    hasWifiManager = no,
    hasOTAUpdates = no,
    canSuspend = no,
    canPowerOff = no,
    canReboot = no,
    canHWInvert = no,
    hasSystemFonts = yes,
    display_dpi = 240,
    home_dir = "/media_data/books",
}

function Xreal:init()
    self.screen = require("device/xreal/framebuffer_xreal"):new{
        device = self,
        debug = logger.dbg,
    }
    self.powerd = require("device/generic/powerd"):new{
        device = self,
    }

    local event_map = dofile("frontend/device/xreal/event_map.lua")
    self.input = require("device/input"):new{
        device = self,
        event_map = event_map,
    }

    -- Open XREAL temple buttons (/dev/input/event0) and any extra evdev inputs
    -- (external keyboards, Bluetooth clickers, etc.).
    for i = 0, 5 do
        local path = string.format("/dev/input/event%d", i)
        local f = io.open(path, "rb")
        if f then
            f:close()
            local ok, err = pcall(self.input.open, self.input, path)
            if ok then
                logger.info("Xreal: opened input", path)
            else
                logger.warn("Xreal: failed to open input", path, err)
            end
        end
    end

    Generic.init(self)
end

function Xreal:exitOrRestart(callback)
    if callback then
        callback()
    end
end

return Xreal
