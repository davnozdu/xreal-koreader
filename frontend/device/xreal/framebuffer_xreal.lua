local ffi = require("ffi")
local BB = require("ffi/blitbuffer")

ffi.cdef[[
int xreal_fb_open(int *out_w, int *out_h, int *out_stride, int *out_bpp);
void *xreal_fb_data(void);
int xreal_fb_present(void);
void xreal_fb_close(void);
void xreal_fb_set_filter(int mode);
int xreal_fb_get_filter(void);
int xreal_fb_get_view_mode(void);
void xreal_fb_set_view_mode(int mode);
int xreal_is_worn(void);
void xreal_pose_config(int tap_enabled, int head_enabled, int head_sensitivity);
int xreal_pose_poll(void);
]]

local xreal_fb = ffi.load("libs/libxreal_ko_fb.so")

local framebuffer = {}

function framebuffer:init()
    local w = ffi.new("int[1]")
    local h = ffi.new("int[1]")
    local stride = ffi.new("int[1]")
    local bpp = ffi.new("int[1]")

    local rc = xreal_fb.xreal_fb_open(w, h, stride, bpp)
    if rc ~= 0 then
        error("Failed to open XREAL One Pro OSD framebuffer")
    end

    local width = tonumber(w[0])
    local height = tonumber(h[0])
    local pitch = tonumber(stride[0])
    local data = xreal_fb.xreal_fb_data()
    if data == nil then
        xreal_fb.xreal_fb_close()
        error("xreal_fb_data returned NULL")
    end

    -- Apply saved eye-comfort filter before first present
    local saved_filter = G_reader_settings and G_reader_settings:readSetting("xreal_color_filter") or 0
    xreal_fb.xreal_fb_set_filter(saved_filter)

    self.bb = BB.new(width, height, BB.TYPE_BBRGB16, data, pitch, width)
    self.bb:fill(BB.COLOR_WHITE)

    framebuffer.parent.init(self)
    xreal_fb.xreal_fb_present()
end

function framebuffer:setColorFilter(mode)
    xreal_fb.xreal_fb_set_filter(mode)
    xreal_fb.xreal_fb_present()
end

function framebuffer:getColorFilter()
    return tonumber(xreal_fb.xreal_fb_get_filter())
end

function framebuffer:getViewMode()
    return tonumber(xreal_fb.xreal_fb_get_view_mode())
end

function framebuffer:setViewMode(mode)
    xreal_fb.xreal_fb_set_view_mode(mode)
end

function framebuffer:isWorn()
    return tonumber(xreal_fb.xreal_is_worn())
end

function framebuffer:configGestures(tap_enabled, head_enabled, head_sensitivity)
    xreal_fb.xreal_pose_config(tap_enabled and 1 or 0, head_enabled and 1 or 0, head_sensitivity or 1)
end

function framebuffer:pollGesture()
    return tonumber(xreal_fb.xreal_pose_poll())
end

function framebuffer:refreshFullImp(x, y, w, h)
    xreal_fb.xreal_fb_present()
end

function framebuffer:refreshPartialImp(x, y, w, h)
    xreal_fb.xreal_fb_present()
end

function framebuffer:refreshUIImp(x, y, w, h)
    xreal_fb.xreal_fb_present()
end

function framebuffer:refreshFastImp(x, y, w, h)
    xreal_fb.xreal_fb_present()
end

function framebuffer:refreshA2Imp(x, y, w, h)
    xreal_fb.xreal_fb_present()
end

function framebuffer:close()
    if self.bb then
        self.bb:free()
        self.bb = nil
    end
    xreal_fb.xreal_fb_close()
end

return require("ffi/framebuffer"):extend(framebuffer)
