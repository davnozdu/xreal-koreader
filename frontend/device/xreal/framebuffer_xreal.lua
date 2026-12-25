local ffi = require("ffi")
local BB = require("ffi/blitbuffer")

ffi.cdef[[
int xreal_fb_open(int *out_w, int *out_h, int *out_stride);
void *xreal_fb_data(void);
int xreal_fb_present(void);
void xreal_fb_close(void);
void xreal_fb_set_filter(int mode);
int xreal_fb_get_filter(void);
int xreal_fb_get_view_mode(void);
int xreal_fb_set_view_mode(int mode);
int xreal_is_worn(void);
int xreal_fb_set_panel(int on);
void xreal_pose_config(int tap_enabled, int head_enabled, int head_sensitivity);
int xreal_pose_poll(void);
int xreal_scroll_open(int top, int h);
int xreal_scroll_put(int n, const void *rgba, int stride, int first, int rows);
int xreal_scroll_start(int pos, int end, int px_per_s);
int xreal_scroll_stop(void);
int xreal_scroll_pos(void);
int xreal_scroll_late(void);
int xreal_scroll_need(void);
]]

local xreal_fb = ffi.load("libs/libxreal_ko_fb.so")

local framebuffer = {
    -- Called instead of presenting; returns true to keep the current picture
    -- (the smooth scroll uses it when something opens on top of the book).
    before_present = nil,
    painting = false,
    pending = false,
}

function framebuffer:init()
    local w, h, stride = ffi.new("int[1]"), ffi.new("int[1]"), ffi.new("int[1]")
    if xreal_fb.xreal_fb_open(w, h, stride) ~= 0 then
        error("Failed to open XREAL One Pro display")
    end
    -- The filter decides (see setColorFilter): a saved night mode would be applied on top of it
    if G_reader_settings then G_reader_settings:delSetting("night_mode") end
    self:setColorFilter(G_reader_settings and G_reader_settings:readSetting("xreal_color_filter") or 0)
    -- RGB32 is what CRengine and MuPDF render, so page blits are plain copies.
    self.bb = BB.new(w[0], h[0], BB.TYPE_BBRGB32, xreal_fb.xreal_fb_data(), stride[0], w[0])
    self.bb:fill(BB.COLOR_WHITE)
    framebuffer.parent.init(self)
    self:present()
end

function framebuffer:present()
    self.pending = false
    if self.before_present and self.before_present() then return end
    xreal_fb.xreal_fb_present()
end

-- UIManager issues several refreshes per repaint; they become a single picture.
function framebuffer:beforePaint()
    self.painting = true
end

function framebuffer:afterPaint()
    self.painting = false
    if self.pending then self:present() end
end

function framebuffer:refreshFullImp()
    if self.painting then
        self.pending = true
    else
        self:present()
    end
end

--- Changes the filter only: the caller has to redraw.
function framebuffer:setColorFilter(mode)
    xreal_fb.xreal_fb_set_filter(mode)
    -- For KOReader an inverting filter is a night mode done by the hardware: pictures,
    -- covers and highlight colours are inverted beforehand and come out as they should.
    self.night_mode = mode == 0 or mode == 1
end

function framebuffer:getHWNightmode()
    return self.night_mode
end

--- KOReader's own night mode switch
function framebuffer:setHWNightmode(toggle)
    self:setColorFilter(toggle and 0 or 2)
end

function framebuffer:getColorFilter()
    return tonumber(xreal_fb.xreal_fb_get_filter())
end

function framebuffer:getViewMode()
    return tonumber(xreal_fb.xreal_fb_get_view_mode())
end

function framebuffer:setViewMode(mode)
    return xreal_fb.xreal_fb_set_view_mode(mode) == 0
end

--- 1 = worn, 0 = removed, -1 = unknown
function framebuffer:isWorn()
    return tonumber(xreal_fb.xreal_is_worn())
end

--- OLED power
function framebuffer:setPanel(on)
    return xreal_fb.xreal_fb_set_panel(on and 1 or 0) == 0
end

function framebuffer:configGestures(tap_enabled, head_enabled, head_sensitivity)
    xreal_fb.xreal_pose_config(tap_enabled and 1 or 0, head_enabled and 1 or 0, head_sensitivity or 1)
end

function framebuffer:pollGesture()
    return tonumber(xreal_fb.xreal_pose_poll())
end

function framebuffer:scrollOpen(top, h)
    return xreal_fb.xreal_scroll_open(top, h) == 0
end

--- bb: RGB32 picture of chunk n, of which the first rows are skipped
function framebuffer:scrollPut(n, bb, first)
    return xreal_fb.xreal_scroll_put(n, bb.data, bb.stride, first or 0, bb:getHeight()) == 0
end

function framebuffer:scrollStart(pos, end_pos, px_per_s)
    return xreal_fb.xreal_scroll_start(pos, end_pos, px_per_s) == 0
end

function framebuffer:scrollStop()
    return tonumber(xreal_fb.xreal_scroll_stop())
end

function framebuffer:scrollPos()
    return tonumber(xreal_fb.xreal_scroll_pos())
end

function framebuffer:scrollLate()
    return tonumber(xreal_fb.xreal_scroll_late())
end

function framebuffer:scrollNeed()
    return tonumber(xreal_fb.xreal_scroll_need())
end

function framebuffer:close()
    if self.bb then
        self.bb:free()
        self.bb = nil
    end
    xreal_fb.xreal_fb_close()
end

return require("ffi/framebuffer"):extend(framebuffer)
