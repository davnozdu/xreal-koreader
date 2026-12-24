local ffi = require("ffi")
local BB = require("ffi/blitbuffer")

ffi.cdef[[
int xreal_fb_open(int *out_w, int *out_h, int *out_stride, int *out_bpp);
void *xreal_fb_data(void);
int xreal_fb_present(void);
void xreal_fb_close(void);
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

    self.bb = BB.new(width, height, BB.TYPE_BBRGB16, data, pitch, width)
    self.bb:fill(BB.COLOR_BLACK)

    framebuffer.parent.init(self)
    xreal_fb.xreal_fb_present()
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
