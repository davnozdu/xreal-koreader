/*
 * xreal_fb.c - OSD framebuffer bridge + OLED eye-comfort LUT filters +
 *              hands-free gesture detector (temple double-tap & head-flick)
 *              for KOReader on XREAL One Pro.
 *
 * Display path: Kuiper-9411 libdisplayservice.so ABI (1920x1080 RGB565),
 * compatible with both stock OSD and LD_PRELOAD=/usrdata/opt/lib/libxrealcomp.so
 * (Pilot-free dpgdc compositor with 120 Hz 3DoF head tracking).
 *
 * Gesture path: reads /dev/shm/xreal_pose (populated at 1 kHz by phost)
 * lock-free via seqlock, detecting:
 *   - 2x right temple tap -> NEXT PAGE
 *   - 2x left temple tap  -> PREV PAGE
 *   - 3x right temple tap -> NEXT COLOR FILTER
 *   - 3x left temple tap  -> TOGGLE HEAD-FLICK
 *   - Crisp head flick right/left (yaw velocity pulse) -> NEXT / PREV PAGE
 */

#include <dlfcn.h>
#include <fcntl.h>
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define CAP_GET_STATE 0x80014901UL /* 1 = near/worn, 2 = far/removed */
#define VIEW_CONF_PATH "/usrdata/opt/packages/koreader/xreal_view.conf"

enum {
    OSD_WIDTH = 1920,
    OSD_HEIGHT = 1080,
    /* Mode 0: Centered book canvas (400 px black border L/R, 80 px T/B) */
    VIEW_BOOK_W = 1120,
    VIEW_BOOK_H = 920,
    /* Mode 1: Wide 2-page spread / comics canvas (180 px L/R, 50 px T/B) */
    VIEW_WIDE_W = 1560,
    VIEW_WIDE_H = 980,
    OSD_FORMAT_ARGB = 11,
    OSD_FORMAT_RGB565 = 2,
    OSD_MAX_BUFFERS = 3,
};

/* Eye-comfort filter modes */
enum {
    FILTER_OLED_NIGHT = 0, /* Inverted: soft warm cream text on pure black */
    FILTER_AMBER_NIGHT = 1,/* Inverted: soft amber text on pure black (low blue) */
    FILTER_DAY_PAPER = 2,  /* Soft warm paper background, muted dark ink */
    FILTER_COMICS = 3,     /* Natural colors at 85% peak brightness for OLED */
    FILTER_COUNT = 4,
};

/* Gesture return codes from xreal_pose_poll() */
enum {
    GESTURE_NONE = 0,
    GESTURE_TAP_NEXT = 1,       /* 2x right temple tap */
    GESTURE_TAP_PREV = 2,       /* 2x left temple tap */
    GESTURE_TAP_FILTER = 3,     /* 3x right temple tap */
    GESTURE_TAP_TOGGLE_HEAD = 4,/* 3x left temple tap */
    GESTURE_HEAD_NEXT = 5,      /* head flick right */
    GESTURE_HEAD_PREV = 6,      /* head flick left */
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

/* Matches phost/xreal_pose.h layout */
struct xreal_pose_shm {
    volatile uint32_t seq;
    volatile uint32_t valid;
    volatile uint64_t t_ns;
    volatile uint64_t mono_ns;
    volatile float q[4]; /* x, y, z, w */
    volatile float pos[3];
    volatile uint64_t packets;
    volatile uint32_t tap_seq;
    volatile uint32_t tap_count;
    volatile uint32_t tap_side; /* 'R' or 'L' */
    volatile float tap_peak;
    volatile float tap_hx;
    volatile uint32_t hit_seq;  /* instant per-tap pulse */
    volatile uint32_t hit_side; /* 'R' or 'L' */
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
    uint16_t lut[65536];
    int filter_mode;
    int view_mode;
    int view_w, view_h, view_x, view_y;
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

static struct {
    struct xreal_pose_shm *shm;
    int opened;
    int tap_inited;
    uint32_t last_hit_seq;
    int tap_enabled;
    int head_enabled;
    float head_rate_thresh;  /* deg/s */
    float head_angle_thresh; /* deg */
    int have_yaw;
    double prev_yaw;
    uint64_t prev_ms;
    double accum_yaw;
    int accum_dir; /* +1 or -1 */
    uint64_t accum_start_ms;
    uint64_t cooldown_until_ms;
} g_pose = {
    .tap_enabled = 1,
    .head_enabled = 1,
    .head_rate_thresh = 26.0f,
    .head_angle_thresh = 4.2f,
};

static uint64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)(ts.tv_nsec / 1000000ull);
}

static inline uint16_t pack_rgb565(int r, int g, int b) {
    if (r < 0) r = 0; else if (r > 255) r = 255;
    if (g < 0) g = 0; else if (g > 255) g = 255;
    if (b < 0) b = 0; else if (b > 255) b = 255;
    return (uint16_t)(((r & 0xf8) << 8) | ((g & 0xfc) << 3) | (b >> 3));
}

static void build_lut(int mode) {
    if (mode < 0 || mode >= FILTER_COUNT) mode = FILTER_OLED_NIGHT;
    g_fb.filter_mode = mode;

    for (uint32_t p = 0; p < 65536u; p++) {
        int r = (int)(((p >> 11) & 0x1fu) * 255u / 31u);
        int g = (int)(((p >> 5) & 0x3fu) * 255u / 63u);
        int b = (int)((p & 0x1fu) * 255u / 31u);
        int nr = r, ng = g, nb = b;

        switch (mode) {
        case FILTER_OLED_NIGHT: {
            /* Invert & attenuate to warm soft cream on pure black (no halation). */
            int ir = 255 - r;
            int ig = 255 - g;
            int ib = 255 - b;
            /* Pure white background (255,255,255) becomes pure black (0,0,0). */
            nr = (ir * 198) / 255;
            ng = (ig * 190) / 255;
            nb = (ib * 174) / 255;
            break;
        }
        case FILTER_AMBER_NIGHT: {
            /* Warm amber on pure black for late-night reading (minimal blue light). */
            int luma = (77 * r + 150 * g + 29 * b) >> 8;
            int inv = 255 - luma;
            nr = (inv * 214) / 255;
            ng = (inv * 158) / 255;
            nb = (inv * 92) / 255;
            break;
        }
        case FILTER_DAY_PAPER: {
            /* Soft warm paper (no harsh 100% white glare on OLED). */
            nr = 24 + (r * 190) / 255;
            ng = 22 + (g * 178) / 255;
            nb = 18 + (b * 152) / 255;
            break;
        }
        case FILTER_COMICS:
        default: {
            /* Natural colors, gently capped at ~85% to reduce OLED eye strain. */
            nr = (r * 218) / 255;
            ng = (g * 218) / 255;
            nb = (b * 218) / 255;
            break;
        }
        }
        g_fb.lut[p] = pack_rgb565(nr, ng, nb);
    }
}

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
    if (g_pose.shm) {
        munmap(g_pose.shm, 4096);
        g_pose.shm = NULL;
        g_pose.opened = 0;
    }
    memset(&g_fb, 0, sizeof(g_fb));
    g_fb.pool = -1;
}

static int load_view_mode(void) {
    const char *env = getenv("XREAL_VIEW_MODE");
    if (env && env[0] == '1') return 1;
    FILE *f = fopen(VIEW_CONF_PATH, "r");
    if (!f) return 0;
    int m = 0;
    if (fscanf(f, "%d", &m) != 1) m = 0;
    fclose(f);
    return (m == 1) ? 1 : 0;
}

int xreal_fb_get_view_mode(void) {
    return g_fb.opened ? g_fb.view_mode : load_view_mode();
}

void xreal_fb_set_view_mode(int mode) {
    mode = (mode == 1) ? 1 : 0;
    FILE *f = fopen(VIEW_CONF_PATH, "w");
    if (f) {
        fprintf(f, "%d\n", mode);
        fclose(f);
    }
}

/* Returns 1 = worn, 0 = removed, -1 = sensor unavailable */
int xreal_is_worn(void) {
    int fd = open("/dev/cap_sensor", O_RDWR);
    if (fd < 0) return -1;
    uint8_t state = 0;
    int rc = ioctl(fd, CAP_GET_STATE, &state);
    close(fd);
    if (rc != 0) return -1;
    if (state == 1) return 1;
    if (state == 2) return 0;
    return -1;
}

int xreal_fb_open(int *out_w, int *out_h, int *out_stride, int *out_bpp) {
    if (g_fb.opened) {
        if (out_w) *out_w = g_fb.view_w;
        if (out_h) *out_h = g_fb.view_h;
        if (out_stride) *out_stride = (int)g_fb.stride_bytes;
        if (out_bpp) *out_bpp = 2;
        return 0;
    }

    memset(&g_fb, 0, sizeof(g_fb));
    g_fb.pool = -1;
    g_fb.view_mode = load_view_mode();
    g_fb.view_w = g_fb.view_mode ? VIEW_WIDE_W : VIEW_BOOK_W;
    g_fb.view_h = g_fb.view_mode ? VIEW_WIDE_H : VIEW_BOOK_H;
    g_fb.view_x = (OSD_WIDTH - g_fb.view_w) / 2;
    g_fb.view_y = (OSD_HEIGHT - g_fb.view_h) / 2;
    build_lut(FILTER_OLED_NIGHT);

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
    g_fb.stride_bytes = (uint32_t)g_fb.view_w * 2u;
    g_fb.frame_bytes = (uint32_t)g_fb.width * (uint32_t)g_fb.height * bpp;
    g_fb.num_buffers = g_fb.rgb565 ? OSD_MAX_BUFFERS : 2;

    g_fb.shadow = (uint8_t *)calloc(1, (size_t)g_fb.stride_bytes * (size_t)g_fb.view_h);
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
        /* Pre-clear full 1920x1080 buffer once so pure-black OLED borders never need per-frame memset */
        uint32_t *init_dst = g_fb.cached_pixels[i] ? g_fb.cached_pixels[i] : frame->pixels;
        if (g_fb.rgb565) {
            memset(init_dst, 0, g_fb.frame_bytes);
        } else {
            size_t total_px = (size_t)g_fb.width * (size_t)g_fb.height;
            for (size_t p = 0; p < total_px; p++) init_dst[p] = 0xff000000u;
        }
        if (g_fb.cached_pixels[i]) {
            if (g_fb.flush_cache) g_fb.flush_cache(frame->phys_addr, g_fb.cached_pixels[i], g_fb.frame_bytes);
            else if (g_fb.flush_cache_pa) g_fb.flush_cache_pa(frame->phys_addr, g_fb.frame_bytes);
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
    if (out_w) *out_w = g_fb.view_w;
    if (out_h) *out_h = g_fb.view_h;
    if (out_stride) *out_stride = (int)g_fb.stride_bytes;
    if (out_bpp) *out_bpp = 2;
    return 0;
}

void *xreal_fb_data(void) {
    return g_fb.shadow;
}

void xreal_fb_set_filter(int mode) {
    build_lut(mode);
}

int xreal_fb_get_filter(void) {
    return g_fb.filter_mode;
}

int xreal_fb_present(void) {
    if (!g_fb.opened || !g_fb.shadow) return -1;
    int idx = g_fb.current;
    struct display_frame *frame = &g_fb.frames[idx];
    uint32_t *dst32 = g_fb.cached_pixels[idx] ? g_fb.cached_pixels[idx] : frame->pixels;
    const uint16_t *src = (const uint16_t *)g_fb.shadow;
    const uint16_t *lut = g_fb.lut;

    const int vw = g_fb.view_w, vh = g_fb.view_h;
    const int vx = g_fb.view_x, vy = g_fb.view_y;

    if (g_fb.rgb565) {
        uint16_t *dst16 = (uint16_t *)dst32;
        uint16_t prev_s = 0xffffu;
        uint16_t prev_d = lut[0xffffu];
        for (int y = 0; y < vh; y++) {
            const uint16_t *srow = src + (size_t)y * vw;
            uint16_t *drow = dst16 + (size_t)(y + vy) * OSD_WIDTH + vx;
            for (int x = 0; x < vw; x++) {
                uint16_t s = srow[x];
                if (s != prev_s) {
                    prev_s = s;
                    prev_d = lut[s];
                }
                drow[x] = prev_d;
            }
        }
    } else {
        for (int y = 0; y < vh; y++) {
            const uint16_t *srow = src + (size_t)y * vw;
            uint32_t *drow = dst32 + (size_t)(y + vy) * OSD_WIDTH + vx;
            for (int x = 0; x < vw; x++) {
                uint16_t p = lut[srow[x]];
                uint32_t r = ((p >> 11) & 0x1fu) * 255u / 31u;
                uint32_t g = ((p >> 5) & 0x3fu) * 255u / 63u;
                uint32_t b = (p & 0x1fu) * 255u / 31u;
                drow[x] = 0xff000000u | (r << 16) | (g << 8) | b;
            }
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

/* --- Hands-free gesture polling (/dev/shm/xreal_pose from phost) --- */

void xreal_pose_config(int tap_enabled, int head_enabled, int head_sensitivity) {
    g_pose.tap_enabled = tap_enabled ? 1 : 0;
    g_pose.head_enabled = head_enabled ? 1 : 0;
    /* sensitivity: 0 = low, 1 = medium (default, gentle nod), 2 = high (subtle flick) */
    if (head_sensitivity <= 0) {
        g_pose.head_rate_thresh = 42.0f;
        g_pose.head_angle_thresh = 7.0f;
    } else if (head_sensitivity >= 2) {
        g_pose.head_rate_thresh = 16.0f;
        g_pose.head_angle_thresh = 2.8f;
    } else {
        g_pose.head_rate_thresh = 26.0f;
        g_pose.head_angle_thresh = 4.2f;
    }
}

static double quat_to_yaw_deg(float x, float y, float z, float w) {
    /* Pilot head frame: X right, Y up, Z back -> yaw around Y axis. */
    double siny = 2.0 * ((double)w * (double)y + (double)x * (double)z);
    double cosy = 1.0 - 2.0 * ((double)y * (double)y + (double)z * (double)z);
    return atan2(siny, cosy) * (180.0 / 3.14159265358979323846);
}

static double wrap_deg(double d) {
    while (d > 180.0) d -= 360.0;
    while (d < -180.0) d += 360.0;
    return d;
}

int xreal_pose_poll(void) {
    if (!g_pose.shm && !g_pose.opened) {
        int fd = open("/dev/shm/xreal_pose", O_RDONLY);
        if (fd >= 0) {
            void *m = mmap(NULL, 4096, PROT_READ, MAP_SHARED, fd, 0);
            close(fd);
            if (m != MAP_FAILED) {
                g_pose.shm = (struct xreal_pose_shm *)m;
            }
        }
        g_pose.opened = 1;
    }
    if (!g_pose.shm) return GESTURE_NONE;

    uint32_t s1, s2, valid, hseq, hside;
    float qx, qy, qz, qw;
    int tries = 0;
    do {
        s1 = g_pose.shm->seq;
        __sync_synchronize();
        valid = g_pose.shm->valid;
        qx = g_pose.shm->q[0];
        qy = g_pose.shm->q[1];
        qz = g_pose.shm->q[2];
        qw = g_pose.shm->q[3];
        hseq = g_pose.shm->hit_seq;
        hside = g_pose.shm->hit_side;
        __sync_synchronize();
        s2 = g_pose.shm->seq;
    } while ((s1 != s2 || (s1 & 1u)) && ++tries < 8);

    if (tries >= 8) return GESTURE_NONE;

    /* 1. Instant per-tap pulse from phost 800 Hz accelerometer (zero lag, supports rapid taps) */
    if (!g_pose.tap_inited) {
        g_pose.last_hit_seq = hseq;
        g_pose.tap_inited = 1;
    } else if (hseq != g_pose.last_hit_seq) {
        g_pose.last_hit_seq = hseq;
        if (g_pose.tap_enabled) {
            if (hside == 'R') return GESTURE_TAP_NEXT;
            if (hside == 'L') return GESTURE_TAP_PREV;
        }
    }

    /* 2. Hands-free head-flick detector (crisp intentional yaw pulse) */
    if (!g_pose.head_enabled || !valid) {
        g_pose.have_yaw = 0;
        return GESTURE_NONE;
    }

    uint64_t t = now_ms();
    double yaw = quat_to_yaw_deg(qx, qy, qz, qw);
    if (!g_pose.have_yaw) {
        g_pose.prev_yaw = yaw;
        g_pose.prev_ms = t;
        g_pose.have_yaw = 1;
        return GESTURE_NONE;
    }

    uint64_t dt_ms = (t > g_pose.prev_ms) ? (t - g_pose.prev_ms) : 0;
    if (dt_ms < 15) return GESTURE_NONE;
    double dyaw = wrap_deg(yaw - g_pose.prev_yaw);
    g_pose.prev_yaw = yaw;
    g_pose.prev_ms = t;

    if (dt_ms > 250 || t < g_pose.cooldown_until_ms) {
        g_pose.accum_dir = 0;
        g_pose.accum_yaw = 0.0;
        return GESTURE_NONE;
    }

    double rate = (dyaw * 1000.0) / (double)dt_ms; /* deg/s */
    /* Head flick right (+yaw rate) -> next page (+1), left (-yaw rate) -> prev page (-1). */
    if (fabs(rate) >= (double)g_pose.head_rate_thresh) {
        int dir = (rate > 0.0) ? +1 : -1; /* +1 = right (next), -1 = left (prev) */
        if (g_pose.accum_dir != dir) {
            g_pose.accum_dir = dir;
            g_pose.accum_yaw = fabs(dyaw);
            g_pose.accum_start_ms = t;
        } else {
            g_pose.accum_yaw += fabs(dyaw);
        }

        if (g_pose.accum_yaw >= (double)g_pose.head_angle_thresh &&
            (t - g_pose.accum_start_ms) <= 420) {
            int fired = g_pose.accum_dir;
            g_pose.accum_dir = 0;
            g_pose.accum_yaw = 0.0;
            g_pose.cooldown_until_ms = t + 650;
            return (fired > 0) ? GESTURE_HEAD_NEXT : GESTURE_HEAD_PREV;
        }
    } else if (g_pose.accum_dir != 0 && (t - g_pose.accum_start_ms) > 420) {
        g_pose.accum_dir = 0;
        g_pose.accum_yaw = 0.0;
    }

    return GESTURE_NONE;
}
