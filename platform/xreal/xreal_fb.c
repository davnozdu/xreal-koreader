/*
 * xreal_fb.c - Minimal OSD framebuffer bridge for KOReader on XREAL One Pro.
 *
 * Uses the Kuiper-9411 libdisplayservice.so ABI (1920x1080 RGB565), which works
 * both with stock OSD and under LD_PRELOAD=/usrdata/opt/lib/libxrealcomp.so
 * (Pilot-free dpgdc compositor with 120 Hz 3DoF head tracking).
 *
 * KOReader draws incrementally into a persistent RGB565 shadow buffer in RAM;
 * xreal_fb_present() copies it into the current OSD frame buffer and submits it.
 */

#include <dlfcn.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum {
    OSD_WIDTH = 1920,
    OSD_HEIGHT = 1080,
    OSD_FORMAT_ARGB = 11,
    OSD_FORMAT_RGB565 = 2,
    OSD_MAX_BUFFERS = 3,
};

struct display_frame {
    uint32_t width, height, format, stride, size, block, pool;
    uint8_t driver_data0[0x5c - 0x1c];
    uint32_t plane_stride;
    uint8_t driver_data0b[0xf0 - 0x60];
    uint64_t phys_addr;
    uint8_t driver_data1[0x120 - 0xf8];
    uint32_t *pixels;
    uint8_t tail[0x2a8 - 0x128];
};

struct display_pool_config {
    uint64_t block_size;
    uint32_t block_count, remap_mode;
    char memory_zone[24];
};

_Static_assert(offsetof(struct display_frame, plane_stride) == 0x5c, "display stride ABI");
_Static_assert(offsetof(struct display_frame, phys_addr) == 0xf0, "display phys ABI");
_Static_assert(offsetof(struct display_frame, pixels) == 0x120, "display buffer ABI");
_Static_assert(sizeof(struct display_frame) == 0x2a8, "display frame ABI");
_Static_assert(sizeof(struct display_pool_config) == 40, "display pool ABI");

static const int layer_ids[2] = {1, 17};

static struct {
    struct display_frame frames[OSD_MAX_BUFFERS];
    uint32_t *cached_pixels[OSD_MAX_BUFFERS];
    uint8_t *shadow;
    int width, height;
    int rgb565;
    uint32_t stride_bytes;
    uint32_t frame_bytes;
    int pool, num_buffers, allocated, enabled, current;
    int opened;
    int (*destroy_pool)(int);
    int (*free_frame)(struct display_frame *);
    int (*disable_channel)(int, int);
    int (*disable_layer)(int);
    int (*send)(int, struct display_frame *);
    void *(*mmap_cache)(uint64_t, uint32_t);
    int (*munmap_cache)(void *, uint32_t);
    int (*flush_cache)(uint64_t, void *, uint32_t);
    int (*flush_cache_pa)(uint64_t, uint32_t);
} g_fb;

static void xreal_fb_cleanup(void) {
    if (g_fb.shadow) {
        free(g_fb.shadow);
        g_fb.shadow = NULL;
    }
    for (int i = 0; i < g_fb.enabled; i++) {
        if (g_fb.disable_channel) g_fb.disable_channel(layer_ids[i], 0);
        if (g_fb.disable_layer) g_fb.disable_layer(layer_ids[i]);
    }
    for (int i = 0; i < g_fb.allocated; i++) {
        if (g_fb.cached_pixels[i] && g_fb.munmap_cache) {
            g_fb.munmap_cache(g_fb.cached_pixels[i], g_fb.frame_bytes);
            g_fb.cached_pixels[i] = NULL;
        }
        if (g_fb.free_frame) g_fb.free_frame(&g_fb.frames[i]);
    }
    if (g_fb.pool >= 0 && g_fb.destroy_pool) {
        g_fb.destroy_pool(g_fb.pool);
    }
    memset(&g_fb, 0, sizeof(g_fb));
    g_fb.pool = -1;
}

int xreal_fb_open(int *out_w, int *out_h, int *out_stride, int *out_bpp) {
    if (g_fb.opened) {
        if (out_w) *out_w = g_fb.width;
        if (out_h) *out_h = g_fb.height;
        if (out_stride) *out_stride = (int)g_fb.stride_bytes;
        if (out_bpp) *out_bpp = 2;
        return 0;
    }

    memset(&g_fb, 0, sizeof(g_fb));
    g_fb.pool = -1;

    void *lib = dlopen("/lib/libdisplayservice.so", RTLD_NOW | RTLD_GLOBAL);
    if (!lib) {
        fprintf(stderr, "xreal_fb: cannot load /lib/libdisplayservice.so: %s\n", dlerror());
        return -1;
    }

    int (*init)(void) = dlsym(lib, "AR_MPI_SYS_Init");
    int (*create_pool)(struct display_pool_config *) = dlsym(lib, "AR_MPI_VB_CreatePool");
    int (*allocate)(struct display_frame *) = dlsym(lib, "get_osd_vb_frame");
    int (*enable)(int, int, int, int, int, int) = dlsym(lib, "enable_osd_vo_layer");
    int (*set_layer_attr)(int, const void *) = dlsym(lib, "AR_MPI_VO_SetVideoLayerAttr");
    int (*set_layer_pos)(int, const void *) = dlsym(lib, "AR_MPI_VO_SetVideoLayerPos");
    int (*set_buf_len)(int, uint32_t) = dlsym(lib, "AR_MPI_VO_SetDisplayBufLen");
    int (*enable_layer)(int) = dlsym(lib, "AR_MPI_VO_EnableVideoLayer");
    int (*set_chn_attr)(int, int, const void *) = dlsym(lib, "AR_MPI_VO_SetChnAttr");
    int (*enable_chn)(int, int) = dlsym(lib, "AR_MPI_VO_EnableChn");
    g_fb.destroy_pool = dlsym(lib, "AR_MPI_VB_DestroyPool");
    g_fb.free_frame = dlsym(lib, "put_osd_vb_frame");
    g_fb.disable_channel = dlsym(lib, "AR_MPI_VO_DisableChn");
    g_fb.disable_layer = dlsym(lib, "AR_MPI_VO_DisableVideoLayer");
    g_fb.send = dlsym(lib, "send_frame_to_osd");

    if (!init || !create_pool || !allocate || !enable || !g_fb.destroy_pool || !g_fb.free_frame ||
        !g_fb.disable_channel || !g_fb.disable_layer || !g_fb.send || init() != 0) {
        fprintf(stderr, "xreal_fb: display API unavailable\n");
        return -1;
    }

    int can_vo_scale = (set_layer_attr && set_layer_pos && enable_layer && set_chn_attr && enable_chn);
    g_fb.width = OSD_WIDTH;
    g_fb.height = OSD_HEIGHT;
    g_fb.rgb565 = can_vo_scale ? 1 : 0;
    uint32_t format = g_fb.rgb565 ? OSD_FORMAT_RGB565 : OSD_FORMAT_ARGB;
    uint32_t bpp = g_fb.rgb565 ? 2u : 4u;
    g_fb.stride_bytes = (uint32_t)g_fb.width * 2u; /* shadow is always RGB565 */
    g_fb.frame_bytes = (uint32_t)g_fb.width * (uint32_t)g_fb.height * bpp;
    g_fb.num_buffers = g_fb.rgb565 ? OSD_MAX_BUFFERS : 2;

    g_fb.shadow = (uint8_t *)calloc(1, (size_t)g_fb.stride_bytes * (size_t)g_fb.height);
    if (!g_fb.shadow) {
        fprintf(stderr, "xreal_fb: out of memory for shadow buffer\n");
        return -1;
    }

    struct display_pool_config cfg = {
        .block_size = g_fb.frame_bytes,
        .block_count = (uint32_t)g_fb.num_buffers,
    };
    g_fb.pool = create_pool(&cfg);
    while (g_fb.pool < 0 && g_fb.num_buffers > 2) {
        g_fb.num_buffers--;
        cfg.block_count = (uint32_t)g_fb.num_buffers;
        g_fb.pool = create_pool(&cfg);
    }
    if (g_fb.pool < 0) {
        fprintf(stderr, "xreal_fb: cannot create VB pool\n");
        xreal_fb_cleanup();
        return -1;
    }

    void *hal = dlopen("/usr/lib/libhal_sys.so", RTLD_LAZY | RTLD_GLOBAL);
    if (hal) {
        g_fb.mmap_cache = dlsym(hal, "ar_hal_sys_mmap_cache");
        g_fb.munmap_cache = dlsym(hal, "ar_hal_sys_munmap");
        g_fb.flush_cache = dlsym(hal, "ar_hal_sys_mmz_flush_cache");
        g_fb.flush_cache_pa = dlsym(hal, "ar_hal_sys_mmz_flush_cache_pa");
    }

    for (int i = 0; i < g_fb.num_buffers; i++) {
        struct display_frame *frame = &g_fb.frames[i];
        *frame = (struct display_frame){
            .width = (uint32_t)g_fb.width,
            .height = (uint32_t)g_fb.height,
            .format = format,
            .stride = (uint32_t)g_fb.width,
            .size = g_fb.frame_bytes,
            .pool = (uint32_t)g_fb.pool,
        };
        if (allocate(frame) != 0 || !frame->pixels || frame->pixels == (void *)-1) {
            fprintf(stderr, "xreal_fb: cannot allocate/map frame %d\n", i);
            xreal_fb_cleanup();
            return -1;
        }
        g_fb.allocated++;
        if (g_fb.rgb565) {
            frame->plane_stride = (((uint32_t)g_fb.width * 2u) + 127u) & ~127u;
        }
        if (g_fb.mmap_cache && g_fb.munmap_cache && (g_fb.flush_cache || g_fb.flush_cache_pa) &&
            frame->phys_addr >= 0x33000000ULL && frame->phys_addr < 0x40000000ULL) {
            void *cached = g_fb.mmap_cache(frame->phys_addr, g_fb.frame_bytes);
            if (cached && cached != (void *)-1) {
                g_fb.cached_pixels[i] = (uint32_t *)cached;
            }
        }
    }

    for (int eye = 0; eye < 2; eye++) {
        g_fb.enabled++;
        int ok = 0;
        if (can_vo_scale) {
            uint8_t attr[0x68] = {0};
            uint32_t w = OSD_WIDTH, h = OSD_HEIGHT;
            float fps = 120.0f;
            uint32_t stride = ((w * bpp) + 127u) & ~127u;
            uint32_t one = 1;
            int32_t pos[2] = {0, 0};
            uint32_t chn[5] = {0, 0, 0, w, h};
            int layer = layer_ids[eye];
            memcpy(attr + 0x08, &w, 4);
            memcpy(attr + 0x0c, &h, 4);
            memcpy(attr + 0x10, &w, 4);
            memcpy(attr + 0x14, &h, 4);
            memcpy(attr + 0x18, &fps, 4);
            memcpy(attr + 0x1c, &format, 4);
            memcpy(attr + 0x34, &stride, 4);
            memcpy(attr + 0x64, &one, 4);
            g_fb.disable_channel(layer, 0);
            g_fb.disable_layer(layer);
            if (set_buf_len && g_fb.num_buffers >= 3) set_buf_len(layer, 2);
            if (set_layer_attr(layer, attr) == 0 &&
                set_layer_pos(layer, pos) == 0 &&
                enable_layer(layer) == 0 &&
                set_chn_attr(layer, 0, chn) == 0 &&
                enable_chn(layer, 0) == 0) {
                ok = 1;
            }
        }
        if (!ok && enable(eye, 0, 0, g_fb.width, g_fb.height, OSD_FORMAT_ARGB) != 0) {
            fprintf(stderr, "xreal_fb: cannot enable layer %d\n", eye);
            xreal_fb_cleanup();
            return -1;
        }
    }

    g_fb.opened = 1;
    if (out_w) *out_w = g_fb.width;
    if (out_h) *out_h = g_fb.height;
    if (out_stride) *out_stride = (int)g_fb.stride_bytes;
    if (out_bpp) *out_bpp = 2;
    return 0;
}

void *xreal_fb_data(void) {
    return g_fb.shadow;
}

int xreal_fb_present(void) {
    if (!g_fb.opened || !g_fb.shadow) return -1;
    int idx = g_fb.current;
    struct display_frame *frame = &g_fb.frames[idx];
    uint32_t *dst = g_fb.cached_pixels[idx] ? g_fb.cached_pixels[idx] : frame->pixels;

    if (g_fb.rgb565) {
        memcpy(dst, g_fb.shadow, g_fb.frame_bytes);
    } else {
        /* Fallback RGB565 -> ARGB8888 conversion if VO scaler path unavailable. */
        const uint16_t *src = (const uint16_t *)g_fb.shadow;
        size_t n = (size_t)g_fb.width * (size_t)g_fb.height;
        for (size_t i = 0; i < n; i++) {
            uint16_t p = src[i];
            uint32_t r = ((p >> 11) & 0x1fu) * 255u / 31u;
            uint32_t g = ((p >> 5) & 0x3fu) * 255u / 63u;
            uint32_t b = (p & 0x1fu) * 255u / 31u;
            dst[i] = 0xff000000u | (r << 16) | (g << 8) | b;
        }
    }

    if (g_fb.cached_pixels[idx]) {
        if (g_fb.flush_cache) {
            g_fb.flush_cache(frame->phys_addr, g_fb.cached_pixels[idx], g_fb.frame_bytes);
        } else if (g_fb.flush_cache_pa) {
            g_fb.flush_cache_pa(frame->phys_addr, g_fb.frame_bytes);
        }
    }

    g_fb.send(0, frame);
    g_fb.send(1, frame);
    g_fb.current = (idx + 1) % g_fb.num_buffers;
    return 0;
}

void xreal_fb_close(void) {
    if (!g_fb.opened) return;
    xreal_fb_cleanup();
}
