/*
 * xreal_fb.c - display bridge for KOReader on XREAL One Pro.
 *
 * KOReader draws into an RGBA8888 "shadow" of the reading window. Presenting it:
 *   shadow --(eye-comfort filter + colour conversion, one NEON pass)--> I420 "base"
 *   base   --> compositor buffer (libxrealcomp.so, xreal_comp_render_i420), or
 *          --> RGB565 OSD frames through libdisplayservice.so when it is not loaded.
 * Text keeps all 256 luma levels: nothing goes through RGB565 on the compositor path.
 *
 * Smooth scroll: Lua renders the document in window-high chunks ahead of time
 * (xreal_scroll_put), a thread here moves the picture by exactly one pixel at even
 * intervals. Pages are therefore laid out once per screen, not once per frame.
 *
 * Gestures: /dev/shm/xreal_pose (written by phost, seqlock)
 *   - every temple tap: right = next, left = previous; with a phost that does not report
 *     single taps, a double tap (it is known half a second later)
 *   - optional head flick: a quick turn AND return, so looking aside does nothing
 */

#ifndef _GNU_SOURCE
#define _GNU_SOURCE /* RTLD_DEFAULT */
#endif
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#ifdef __aarch64__
#include <arm_neon.h>
#endif

#define CAP_GET_STATE 0x80014901UL /* cached state: 1 = near/worn, 2 = far/removed */
#ifndef VIEW_CONF_PATH
#define VIEW_CONF_PATH "/usrdata/opt/packages/koreader/xreal_view.conf"
#endif
#ifndef LENS_KICK_PATH
#define LENS_KICK_PATH "/tmp/xreal_lens_kick"
#endif
#define POSE_SHM_PATH "/dev/shm/xreal_pose"

enum {
    OSD_WIDTH = 1920,
    OSD_HEIGHT = 1080,
    OSD_FORMAT_RGB565 = 2,
    OSD_MAX_BUFFERS = 3,
    VIEW_COUNT = 3,
    SCROLL_CHUNKS = 3,
};

/* Reading windows, centred on the 1920x1080 panel. All sizes are even. */
static const struct { int w, h; } k_views[VIEW_COUNT] = {
    {1120, 920},   /* 0: book, the sharpest middle of the lenses */
    {1560, 980},   /* 1: wide, two pages side by side */
    {1920, 1080},  /* 2: whole panel, comics */
};

enum {
    FILTER_OLED_NIGHT = 0,  /* inverted: soft cream text on pure black */
    FILTER_AMBER_NIGHT = 1, /* inverted: amber on pure black, little blue */
    FILTER_DAY_PAPER = 2,   /* soft paper, dark ink */
    FILTER_COMICS = 3,      /* natural colours at 85 % peak */
    FILTER_COUNT = 4,
};

enum { GESTURE_NONE = 0, GESTURE_TAP_NEXT = 1, GESTURE_TAP_PREV = 2,
       GESTURE_HEAD_NEXT = 5, GESTURE_HEAD_PREV = 6 };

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

#ifdef __LP64__
_Static_assert(offsetof(struct display_frame, plane_stride) == 0x5c, "display stride ABI");
_Static_assert(offsetof(struct display_frame, phys_addr) == 0xf0, "display phys ABI");
_Static_assert(offsetof(struct display_frame, pixels) == 0x120, "display buffer ABI");
_Static_assert(sizeof(struct display_frame) == 0x2a8, "display frame ABI");
_Static_assert(sizeof(struct display_pool_config) == 40, "display pool ABI");
#endif

static const int layer_ids[2] = {1, 17};

/* An I420 picture of the reading window; chroma is half size both ways. */
struct yuv { uint8_t *y, *u, *v; };

static struct {
    int opened, view_mode, view_w, view_h, view_x, view_y;
    int filter_mode;
    uint8_t *shadow;          /* RGBA8888, view_w * 4 bytes per row */
    struct yuv base;          /* filtered shadow */
    int32_t m[3][4];          /* RGB -> filtered Y,U,V; Q14, [3] = constant */
    /* compositor path */
    int (*comp_render)(int (*)(void *, uint8_t *), void *);
    /* stock OSD path */
    struct display_frame frames[OSD_MAX_BUFFERS];
    uint32_t *cached_pixels[OSD_MAX_BUFFERS];
    uint32_t frame_bytes;
    int pool, num_buffers, allocated, enabled, current;
    int (*destroy_pool)(int);
    int (*free_frame)(struct display_frame *);
    int (*disable_channel)(int, int);
    int (*disable_layer)(int);
    int (*set_screen)(int);   /* OLED power */
    int panel_off;
    int (*send)(int, struct display_frame *);
    void *(*mmap_cache)(uint64_t, uint32_t);
    int (*munmap_cache)(void *, uint32_t);
    int (*flush_cache)(uint64_t, void *, uint32_t);
    int (*flush_cache_pa)(uint64_t, uint32_t);
} g_fb = { .pool = -1 };

/* Guards everything a push reads: base, the scroll state and the output ring. */
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

/* Chunk n holds document rows [n*h, (n+1)*h), in slot n % SCROLL_CHUNKS.
 * Chroma is kept at full height (row y = average of rows y and y+1), so that every
 * one-pixel step has correctly placed colour and nothing shimmers. */
static struct {
    struct yuv slot[SCROLL_CHUNKS];
    int have[SCROLL_CHUNKS];  /* chunk number in the slot, -1 = none */
    int top, h;               /* text rows inside the window */
    int pos, end;
    int running, thread_up, quit;
    int64_t period_ns, next_ns;
    unsigned late;            /* steps that waited for a chunk */
    pthread_t thread;
    pthread_cond_t cond;
} g_sc = { .cond = PTHREAD_COND_INITIALIZER };

static struct {
    struct xreal_pose_shm *shm;
    uint64_t retry_ms;
    int tap_inited;
    uint32_t last_hit_seq, last_tap_seq;
    int tap_enabled, head_enabled;
    float head_rate_thresh;   /* deg/s that starts a flick */
    float head_angle_thresh;  /* deg it has to reach */
    int have_yaw;
    double prev_yaw;
    uint64_t prev_ms;
    int flick;                /* 0 = idle, +1 / -1 = turned that way, 2 = wait for rest */
    double flick_base, flick_peak;
    uint64_t flick_ms;
} g_pose = {
    .tap_enabled = 1,
    .head_rate_thresh = 26.0f,
    .head_angle_thresh = 4.2f,
};

static int64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000ll + ts.tv_nsec;
}
static uint64_t now_ms(void) { return (uint64_t)(now_ns() / 1000000ll); }

/* ---- colour ------------------------------------------------------------- */

/* Every filter is affine in R,G,B, so filter and YUV conversion fold into one matrix. */
static void build_matrix(int mode) {
    if (mode < 0 || mode >= FILTER_COUNT) mode = FILTER_OLED_NIGHT;
    g_fb.filter_mode = mode;
    double f[3][4] = {{0}}; /* filtered R,G,B from r,g,b,1 */
    static const double cream[3] = {198, 190, 174}, amber[3] = {214, 158, 92};
    static const double paper[3] = {190, 178, 152}, ink[3] = {24, 22, 18};
    static const double luma[3] = {77 / 256.0, 150 / 256.0, 29 / 256.0};
    for (int c = 0; c < 3; c++) {
        switch (mode) {
        case FILTER_OLED_NIGHT:
            f[c][c] = -cream[c] / 255; f[c][3] = cream[c];
            break;
        case FILTER_AMBER_NIGHT:
            for (int k = 0; k < 3; k++) f[c][k] = -amber[c] / 255 * luma[k];
            f[c][3] = amber[c];
            break;
        case FILTER_DAY_PAPER:
            f[c][c] = paper[c] / 255; f[c][3] = ink[c];
            break;
        default:
            f[c][c] = 218.0 / 255;
        }
    }
    /* BT.601 full range, what the compositor and the launcher use */
    static const double yuv[3][3] = {
        {77 / 256.0, 150 / 256.0, 29 / 256.0},
        {-43 / 256.0, -85 / 256.0, 128 / 256.0},
        {128 / 256.0, -107 / 256.0, -21 / 256.0},
    };
    for (int o = 0; o < 3; o++)
        for (int k = 0; k < 4; k++) {
            double v = 0;
            for (int c = 0; c < 3; c++) v += yuv[o][c] * f[c][k];
            if (k == 3) v += o ? 128.5 : 0.5; /* 0.5 rounds the final shift */
            g_fb.m[o][k] = (int32_t)lrint(v * 16384.0);
        }
}

static inline uint8_t apply1(const int32_t *m, int r, int g, int b) {
    int v = (m[0] * r + m[1] * g + m[2] * b + m[3]) >> 14;
    return (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v);
}

#ifdef __aarch64__
static inline uint8x8_t apply8(const int32_t *m, uint8x8_t r8, uint8x8_t g8, uint8x8_t b8) {
    int16x8_t r = vreinterpretq_s16_u16(vmovl_u8(r8));
    int16x8_t g = vreinterpretq_s16_u16(vmovl_u8(g8));
    int16x8_t b = vreinterpretq_s16_u16(vmovl_u8(b8));
    int32x4_t lo = vdupq_n_s32(m[3]), hi = lo;
    lo = vmlal_n_s16(lo, vget_low_s16(r), (int16_t)m[0]);
    hi = vmlal_n_s16(hi, vget_high_s16(r), (int16_t)m[0]);
    lo = vmlal_n_s16(lo, vget_low_s16(g), (int16_t)m[1]);
    hi = vmlal_n_s16(hi, vget_high_s16(g), (int16_t)m[1]);
    lo = vmlal_n_s16(lo, vget_low_s16(b), (int16_t)m[2]);
    hi = vmlal_n_s16(hi, vget_high_s16(b), (int16_t)m[2]);
    return vqmovun_s16(vcombine_s16(vqshrn_n_s32(lo, 14), vqshrn_n_s32(hi, 14)));
}
#endif

static void row_luma(const uint8_t *src, int w, uint8_t *y) {
    int x = 0;
#ifdef __aarch64__
    for (; x + 8 <= w; x += 8) {
        __builtin_prefetch(src + x * 4 + 256);
        uint8x8x4_t p = vld4_u8(src + x * 4);
        vst1_u8(y + x, apply8(g_fb.m[0], p.val[0], p.val[1], p.val[2]));
    }
#endif
    for (; x < w; x++) y[x] = apply1(g_fb.m[0], src[x * 4], src[x * 4 + 1], src[x * 4 + 2]);
}

/* One chroma row from the average of 2x2 pixels of rows a and b */
static void row_chroma(const uint8_t *a, const uint8_t *b, int w, uint8_t *u, uint8_t *v) {
    int x = 0;
#ifdef __aarch64__
    for (; x + 16 <= w; x += 16) {
        uint8x16x4_t p = vld4q_u8(a + x * 4), q = vld4q_u8(b + x * 4);
        uint8x8_t c[3];
        for (int k = 0; k < 3; k++)
            c[k] = vrshrn_n_u16(vaddq_u16(vpaddlq_u8(p.val[k]), vpaddlq_u8(q.val[k])), 2);
        vst1_u8(u + x / 2, apply8(g_fb.m[1], c[0], c[1], c[2]));
        vst1_u8(v + x / 2, apply8(g_fb.m[2], c[0], c[1], c[2]));
    }
#endif
    for (; x + 1 < w; x += 2) {
        int c[3];
        for (int k = 0; k < 3; k++)
            c[k] = (a[x * 4 + k] + a[x * 4 + 4 + k] + b[x * 4 + k] + b[x * 4 + 4 + k] + 2) >> 2;
        u[x / 2] = apply1(g_fb.m[1], c[0], c[1], c[2]);
        v[x / 2] = apply1(g_fb.m[2], c[0], c[1], c[2]);
    }
}

static void convert_shadow(void) {
    const int w = g_fb.view_w, h = g_fb.view_h;
    const size_t st = (size_t)w * 4;
    for (int y = 0; y < h; y++) {
        const uint8_t *row = g_fb.shadow + y * st;
        row_luma(row, w, g_fb.base.y + (size_t)y * w);
        if (!(y & 1))
            row_chroma(row, row + st, w, g_fb.base.u + (size_t)(y / 2) * (w / 2),
                       g_fb.base.v + (size_t)(y / 2) * (w / 2));
    }
}

/* ---- output ------------------------------------------------------------- */

static int in_scroll(int y) { return g_sc.running && y >= g_sc.top && y < g_sc.top + g_sc.h; }

static const uint8_t *luma_row(int y) {
    const int w = g_fb.view_w;
    if (in_scroll(y)) {
        int d = g_sc.pos + y - g_sc.top;
        return g_sc.slot[d / g_sc.h % SCROLL_CHUNKS].y + (size_t)(d % g_sc.h) * w;
    }
    return g_fb.base.y + (size_t)y * w;
}
static void chroma_rows(int cy, const uint8_t **u, const uint8_t **v) {
    const int cw = g_fb.view_w / 2;
    if (in_scroll(cy * 2)) {
        int d = g_sc.pos + cy * 2 - g_sc.top;
        const struct yuv *s = &g_sc.slot[d / g_sc.h % SCROLL_CHUNKS];
        *u = s->u + (size_t)(d % g_sc.h) * cw;
        *v = s->v + (size_t)(d % g_sc.h) * cw;
    } else {
        *u = g_fb.base.u + (size_t)cy * cw;
        *v = g_fb.base.v + (size_t)cy * cw;
    }
}

/* The compositor clears its buffers to black when it creates them and hands them out
 * round robin, so the border around the window never has to be written again. */
static int render_i420(void *ctx, uint8_t *dst) {
    (void)ctx;
    const int w = g_fb.view_w, h = g_fb.view_h, cw = w / 2;
    uint8_t *dy = dst + (size_t)g_fb.view_y * OSD_WIDTH + g_fb.view_x;
    uint8_t *du = dst + OSD_WIDTH * OSD_HEIGHT + (size_t)(g_fb.view_y / 2) * (OSD_WIDTH / 2) + g_fb.view_x / 2;
    uint8_t *dv = du + OSD_WIDTH * OSD_HEIGHT / 4;
    for (int y = 0; y < h; y++) memcpy(dy + (size_t)y * OSD_WIDTH, luma_row(y), (size_t)w);
    for (int y = 0; y < h / 2; y++) {
        const uint8_t *u, *v;
        chroma_rows(y, &u, &v);
        memcpy(du + (size_t)y * (OSD_WIDTH / 2), u, (size_t)cw);
        memcpy(dv + (size_t)y * (OSD_WIDTH / 2), v, (size_t)cw);
    }
    return 0;
}

static inline int clamp8(int v) { return v < 0 ? 0 : v > 255 ? 255 : v; }

static int push_stock(void) {
    const int w = g_fb.view_w, h = g_fb.view_h, idx = g_fb.current;
    struct display_frame *frame = &g_fb.frames[idx];
    uint16_t *out = (uint16_t *)(g_fb.cached_pixels[idx] ? g_fb.cached_pixels[idx] : frame->pixels);
    for (int y = 0; y < h; y++) {
        const uint8_t *ly = luma_row(y), *lu, *lv;
        chroma_rows(y / 2, &lu, &lv);
        uint16_t *d = out + (size_t)(y + g_fb.view_y) * OSD_WIDTH + g_fb.view_x;
        for (int x = 0; x < w; x++) {
            int l = ly[x], u = lu[x / 2] - 128, v = lv[x / 2] - 128;
            int r = clamp8(l + ((359 * v) >> 8));
            int g = clamp8(l - ((88 * u + 183 * v) >> 8));
            int b = clamp8(l + ((454 * u) >> 8));
            d[x] = (uint16_t)(((r & 0xf8) << 8) | ((g & 0xfc) << 3) | (b >> 3));
        }
    }
    if (g_fb.cached_pixels[idx]) {
        if (g_fb.flush_cache) g_fb.flush_cache(frame->phys_addr, g_fb.cached_pixels[idx], g_fb.frame_bytes);
        else if (g_fb.flush_cache_pa) g_fb.flush_cache_pa(frame->phys_addr, g_fb.frame_bytes);
    }
    int rc = g_fb.send(0, frame);
    rc |= g_fb.send(1, frame);
    g_fb.current = (idx + 1) % g_fb.num_buffers;
    return rc ? -1 : 0;
}

static int push_locked(void) {
    return g_fb.comp_render ? g_fb.comp_render(render_i420, NULL) : push_stock();
}

static void yuv_free(struct yuv *p) { free(p->y); memset(p, 0, sizeof(*p)); }
static int yuv_alloc(struct yuv *p, size_t luma, size_t chroma) {
    p->y = calloc(1, luma + 2 * chroma);
    if (!p->y) return -1;
    p->u = p->y + luma;
    p->v = p->u + chroma;
    return 0;
}

/* ---- open / close ------------------------------------------------------- */

static int load_view_mode(void) {
    const char *env = getenv("XREAL_VIEW_MODE");
    int m = 0;
    if (env && env[0]) {
        m = atoi(env);
    } else {
        FILE *f = fopen(VIEW_CONF_PATH, "r");
        if (!f) return 0;
        if (fscanf(f, "%d", &m) != 1) m = 0;
        fclose(f);
    }
    return m >= 0 && m < VIEW_COUNT ? m : 0;
}

int xreal_fb_get_view_mode(void) { return g_fb.opened ? g_fb.view_mode : load_view_mode(); }

/* Takes effect at the next start. 0 = saved. */
int xreal_fb_set_view_mode(int mode) {
    if (mode < 0 || mode >= VIEW_COUNT) return -1;
    FILE *f = fopen(VIEW_CONF_PATH, "w");
    if (!f) return -1;
    int ok = fprintf(f, "%d\n", mode) > 0;
    return fclose(f) == 0 && ok ? 0 : -1;
}

/* 1 = worn, 0 = removed, -1 = unknown. Reads only the driver's cached state byte: the raw
 * channel ioctls wait for the chip without a timeout and can hang the launcher. */
int xreal_is_worn(void) {
    int fd = open("/dev/cap_sensor", O_RDWR | O_CLOEXEC);
    if (fd < 0) return -1;
    uint8_t state = 0;
    int rc = ioctl(fd, CAP_GET_STATE, &state);
    close(fd);
    if (rc != 0) return -1;
    return state == 1 ? 1 : state == 2 ? 0 : -1;
}

static void stock_close(void) {
    for (int i = 0; i < g_fb.enabled; i++) {
        if (g_fb.disable_channel) g_fb.disable_channel(layer_ids[i], 0);
        if (g_fb.disable_layer) g_fb.disable_layer(layer_ids[i]);
    }
    for (int i = 0; i < g_fb.allocated; i++) {
        if (g_fb.cached_pixels[i] && g_fb.munmap_cache)
            g_fb.munmap_cache(g_fb.cached_pixels[i], g_fb.frame_bytes);
        if (g_fb.free_frame) g_fb.free_frame(&g_fb.frames[i]);
    }
    if (g_fb.pool >= 0 && g_fb.destroy_pool) g_fb.destroy_pool(g_fb.pool);
}

static int stock_open(void *lib) {
    int (*init)(void) = dlsym(lib, "AR_MPI_SYS_Init");
    int (*create_pool)(struct display_pool_config *) = dlsym(lib, "AR_MPI_VB_CreatePool");
    int (*allocate)(struct display_frame *) = dlsym(lib, "get_osd_vb_frame");
    int (*set_layer_attr)(int, const void *) = dlsym(lib, "AR_MPI_VO_SetVideoLayerAttr");
    int (*set_layer_pos)(int, const void *) = dlsym(lib, "AR_MPI_VO_SetVideoLayerPos");
    int (*set_buf_len)(int, uint32_t) = dlsym(lib, "AR_MPI_VO_SetDisplayBufLen");
    int (*enable_layer)(int) = dlsym(lib, "AR_MPI_VO_EnableVideoLayer");
    int (*set_chn_attr)(int, int, const void *) = dlsym(lib, "AR_MPI_VO_SetChnAttr");
    int (*enable_chn)(int, int) = dlsym(lib, "AR_MPI_VO_EnableChn");
    g_fb.destroy_pool = dlsym(lib, "AR_MPI_VB_DestroyPool");
    g_fb.free_frame = dlsym(lib, "put_osd_vb_frame");
    g_fb.disable_channel = dlsym(lib, "AR_MPI_VO_DisableChn");
    g_fb.send = dlsym(lib, "send_frame_to_osd");
    if (!init || !create_pool || !allocate || !set_layer_attr || !set_layer_pos || !enable_layer ||
        !set_chn_attr || !enable_chn || !g_fb.destroy_pool || !g_fb.free_frame ||
        !g_fb.disable_channel || !g_fb.disable_layer || !g_fb.send || init() != 0) {
        fprintf(stderr, "xreal_fb: display API unavailable\n");
        return -1;
    }

    const uint32_t stride = (OSD_WIDTH * 2u + 127u) & ~127u;
    g_fb.frame_bytes = stride * OSD_HEIGHT;
    struct display_pool_config cfg = { .block_size = g_fb.frame_bytes };
    for (g_fb.num_buffers = OSD_MAX_BUFFERS; g_fb.num_buffers >= 2; g_fb.num_buffers--) {
        cfg.block_count = (uint32_t)g_fb.num_buffers;
        if ((g_fb.pool = create_pool(&cfg)) >= 0) break;
    }
    if (g_fb.pool < 0) {
        fprintf(stderr, "xreal_fb: cannot create VB pool\n");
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
            .width = OSD_WIDTH, .height = OSD_HEIGHT, .format = OSD_FORMAT_RGB565,
            .stride = OSD_WIDTH, .size = g_fb.frame_bytes, .pool = (uint32_t)g_fb.pool,
        };
        if (allocate(frame) != 0 || !frame->pixels || frame->pixels == (void *)-1) {
            fprintf(stderr, "xreal_fb: cannot allocate frame %d\n", i);
            return -1;
        }
        g_fb.allocated++;
        frame->plane_stride = stride;
        if (g_fb.mmap_cache && g_fb.munmap_cache && (g_fb.flush_cache || g_fb.flush_cache_pa) &&
            frame->phys_addr >= 0x33000000ULL && frame->phys_addr < 0x40000000ULL) {
            void *c = g_fb.mmap_cache(frame->phys_addr, g_fb.frame_bytes);
            if (c && c != (void *)-1) g_fb.cached_pixels[i] = c;
        }
        memset(g_fb.cached_pixels[i] ? g_fb.cached_pixels[i] : frame->pixels, 0, g_fb.frame_bytes);
    }

    for (int eye = 0; eye < 2; eye++) {
        const int layer = layer_ids[eye];
        uint8_t attr[0x68] = {0};
        uint32_t w = OSD_WIDTH, h = OSD_HEIGHT, format = OSD_FORMAT_RGB565, one = 1;
        float fps = 120.0f;
        int32_t pos[2] = {0, 0};
        uint32_t chn[5] = {0, 0, 0, w, h};
        memcpy(attr + 0x08, &w, 4);
        memcpy(attr + 0x0c, &h, 4);
        memcpy(attr + 0x10, &w, 4);
        memcpy(attr + 0x14, &h, 4);
        memcpy(attr + 0x18, &fps, 4);
        memcpy(attr + 0x1c, &format, 4);
        memcpy(attr + 0x34, &stride, 4);
        memcpy(attr + 0x64, &one, 4);
        g_fb.enabled++;
        g_fb.disable_channel(layer, 0);
        g_fb.disable_layer(layer);
        if (set_buf_len && g_fb.num_buffers >= 3) set_buf_len(layer, 2);
        if (set_layer_attr(layer, attr) || set_layer_pos(layer, pos) || enable_layer(layer) ||
            set_chn_attr(layer, 0, chn) || enable_chn(layer, 0)) {
            fprintf(stderr, "xreal_fb: cannot enable layer %d\n", layer);
            return -1;
        }
    }
    return 0;
}

/* The launcher owns brightness and lenses, but while an app runs the panel is the app's. */
static void panel_power(int on) {
    g_fb.set_screen(on);
    g_fb.panel_off = !on;
    if (on) { /* tells the launcher to set brightness and lenses again */
        int fd = open(LENS_KICK_PATH, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (fd >= 0) close(fd);
    }
}

int xreal_fb_set_panel(int on) {
    if (!g_fb.opened || !g_fb.set_screen) return -1;
    if (g_fb.panel_off == !!on) panel_power(!!on);
    return 0;
}

static void scroll_shutdown(void);

void xreal_fb_close(void) {
    scroll_shutdown();
    pthread_mutex_lock(&g_lock);
    if (g_fb.panel_off) panel_power(1);
    if (g_fb.comp_render) {
        /* KOReader leaves with _exit(), so no destructor runs: give the compositor its
         * buffers back here, before the kernel frees memory that is still being scanned. */
        if (g_fb.disable_layer) g_fb.disable_layer(layer_ids[0]);
    } else {
        stock_close();
    }
    free(g_fb.shadow);
    yuv_free(&g_fb.base);
    if (g_pose.shm) munmap(g_pose.shm, 4096);
    g_pose.shm = NULL;
    memset(&g_fb, 0, sizeof(g_fb));
    g_fb.pool = -1;
    pthread_mutex_unlock(&g_lock);
}

int xreal_fb_open(int *out_w, int *out_h, int *out_stride) {
    if (!g_fb.opened) {
        g_fb.view_mode = load_view_mode();
        const int w = g_fb.view_w = k_views[g_fb.view_mode].w;
        const int h = g_fb.view_h = k_views[g_fb.view_mode].h;
        g_fb.view_x = (OSD_WIDTH - w) / 2;
        g_fb.view_y = (OSD_HEIGHT - h) / 2;
        build_matrix(FILTER_OLED_NIGHT);

        void *lib = dlopen("/lib/libdisplayservice.so", RTLD_NOW | RTLD_GLOBAL);
        if (lib) {
            g_fb.disable_layer = dlsym(lib, "AR_MPI_VO_DisableVideoLayer");
            g_fb.set_screen = dlsym(lib, "NRDisplaySetScreenEnableBsp");
        }
        int (*active)(void) = dlsym(RTLD_DEFAULT, "xreal_comp_active");
        if (active && active()) g_fb.comp_render = dlsym(RTLD_DEFAULT, "xreal_comp_render_i420");
        if (!lib && !g_fb.comp_render) {
            fprintf(stderr, "xreal_fb: %s\n", dlerror());
            return -1;
        }
        g_fb.shadow = calloc(4, (size_t)w * h);
        if (!g_fb.shadow || yuv_alloc(&g_fb.base, (size_t)w * h, (size_t)w * h / 4) ||
            (!g_fb.comp_render && stock_open(lib))) {
            fprintf(stderr, "xreal_fb: open failed\n");
            xreal_fb_close();
            return -1;
        }
        g_fb.opened = 1;
        fprintf(stderr, "xreal_fb: %dx%d window, %s\n", w, h,
                g_fb.comp_render ? "compositor I420" : "stock OSD RGB565");
    }
    *out_w = g_fb.view_w;
    *out_h = g_fb.view_h;
    *out_stride = g_fb.view_w * 4;
    return 0;
}

void *xreal_fb_data(void) { return g_fb.shadow; }
int xreal_fb_get_filter(void) { return g_fb.filter_mode; }

int xreal_fb_present(void) {
    if (!g_fb.opened) return -1;
    pthread_mutex_lock(&g_lock);
    convert_shadow();
    int rc = push_locked();
    pthread_mutex_unlock(&g_lock);
    return rc;
}

/* ---- smooth scroll ------------------------------------------------------ */

static int have_chunk(int n) { return g_sc.have[n % SCROLL_CHUNKS] == n; }
static int have_window(int pos) {
    int n = pos / g_sc.h;
    return have_chunk(n) && (pos % g_sc.h == 0 || have_chunk(n + 1));
}

static void sleep_until(int64_t t) {
#ifdef __linux__
    struct timespec ts = {t / 1000000000ll, t % 1000000000ll};
    while (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &ts, NULL) == EINTR) {}
#else
    int64_t d = t - now_ns();
    if (d > 0) usleep((useconds_t)(d / 1000));
#endif
}

static void *scroll_thread(void *arg) {
    (void)arg;
    pthread_mutex_lock(&g_lock);
    while (!g_sc.quit) {
        if (!g_sc.running) {
            pthread_cond_wait(&g_sc.cond, &g_lock);
            continue;
        }
        int64_t t = g_sc.next_ns;
        pthread_mutex_unlock(&g_lock);
        sleep_until(t);
        pthread_mutex_lock(&g_lock);
        if (!g_sc.running || g_sc.next_ns != t) continue; /* stopped or restarted meanwhile */
        g_sc.next_ns += g_sc.period_ns;
        int64_t now = now_ns();
        if (now - g_sc.next_ns > 2 * g_sc.period_ns) g_sc.next_ns = now + g_sc.period_ns; /* never race to catch up */
        if (g_sc.pos >= g_sc.end) continue;
        if (!have_window(g_sc.pos + 1)) { g_sc.late++; continue; }
        g_sc.pos++;
        push_locked();
    }
    pthread_mutex_unlock(&g_lock);
    return NULL;
}

/* Text rows [top, top + h) of the window. Forgets all chunks. */
int xreal_scroll_open(int top, int h) {
    if (!g_fb.opened || top < 0 || h < 2 || top + h > g_fb.view_h) return -1;
    pthread_mutex_lock(&g_lock);
    int rc = 0;
    g_sc.running = 0;
    if (h != g_sc.h) {
        for (int i = 0; i < SCROLL_CHUNKS; i++) yuv_free(&g_sc.slot[i]);
        g_sc.h = 0;
        for (int i = 0; i < SCROLL_CHUNKS && !rc; i++)
            rc = yuv_alloc(&g_sc.slot[i], (size_t)g_fb.view_w * h, (size_t)(g_fb.view_w / 2) * h);
        if (!rc) g_sc.h = h;
    }
    g_sc.top = top;
    for (int i = 0; i < SCROLL_CHUNKS; i++) g_sc.have[i] = -1;
    if (!rc && !g_sc.thread_up) {
        g_sc.quit = 0;
        rc = pthread_create(&g_sc.thread, NULL, scroll_thread, NULL) ? -1 : 0;
        g_sc.thread_up = !rc;
    }
    pthread_mutex_unlock(&g_lock);
    return rc;
}

/* Chunk n = rows [first, rows) of an RGBA picture; what is missing at the end is paper. */
int xreal_scroll_put(int n, const void *rgba, int stride, int first, int rows) {
    const int h = g_sc.h, w = g_fb.view_w;
    if (n < 0 || !h || !rgba) return -1;
    if (first < 0) first = 0;
    uint8_t *paper = malloc((size_t)w * 4);
    if (!paper) return -1;
    memset(paper, 0xff, (size_t)w * 4);
    struct yuv *s = &g_sc.slot[n % SCROLL_CHUNKS];
    pthread_mutex_lock(&g_lock);
    g_sc.have[n % SCROLL_CHUNKS] = -1;
    pthread_mutex_unlock(&g_lock);
    /* The thread never reads a slot without have[]: convert outside the lock. */
    for (int y = 0; y < h; y++) {
        const uint8_t *a = y + first < rows ? (const uint8_t *)rgba + (size_t)(y + first) * stride : paper;
        const uint8_t *b = y + first + 1 < rows ? (const uint8_t *)rgba + (size_t)(y + first + 1) * stride
                         : y + first < rows ? a : paper;
        row_luma(a, w, s->y + (size_t)y * w);
        row_chroma(a, b, w, s->u + (size_t)y * (w / 2), s->v + (size_t)y * (w / 2));
    }
    free(paper);
    pthread_mutex_lock(&g_lock);
    g_sc.have[n % SCROLL_CHUNKS] = n;
    pthread_mutex_unlock(&g_lock);
    return 0;
}

int xreal_scroll_start(int pos, int end, int px_per_s) {
    if (px_per_s < 1 || px_per_s > 120 || pos < 0) return -1;
    int rc = -1;
    pthread_mutex_lock(&g_lock);
    if (g_sc.thread_up && g_sc.h && have_window(pos)) {
        g_sc.pos = pos;
        g_sc.end = end;
        g_sc.period_ns = 1000000000ll / px_per_s;
        g_sc.next_ns = now_ns() + g_sc.period_ns;
        g_sc.late = 0;
        g_sc.running = 1;
        pthread_cond_signal(&g_sc.cond);
        rc = 0;
    }
    pthread_mutex_unlock(&g_lock);
    return rc;
}

/* Stops and returns the document position on screen. */
int xreal_scroll_stop(void) {
    pthread_mutex_lock(&g_lock);
    g_sc.running = 0;
    int pos = g_sc.pos;
    pthread_mutex_unlock(&g_lock);
    return pos;
}

int xreal_scroll_pos(void) {
    pthread_mutex_lock(&g_lock);
    int pos = g_sc.pos;
    pthread_mutex_unlock(&g_lock);
    return pos;
}

int xreal_scroll_late(void) { return (int)g_sc.late; }

/* Next chunk worth rendering, or -1. */
int xreal_scroll_need(void) {
    int need = -1;
    pthread_mutex_lock(&g_lock);
    if (g_sc.running)
        for (int n = g_sc.pos / g_sc.h; n <= g_sc.pos / g_sc.h + 2 && need < 0; n++)
            if (!have_chunk(n) && (int64_t)n * g_sc.h < (int64_t)g_sc.end + g_sc.h) need = n;
    pthread_mutex_unlock(&g_lock);
    return need;
}

static void scroll_shutdown(void) {
    pthread_mutex_lock(&g_lock);
    g_sc.running = 0;
    g_sc.quit = 1;
    pthread_cond_signal(&g_sc.cond);
    int up = g_sc.thread_up;
    g_sc.thread_up = 0;
    pthread_mutex_unlock(&g_lock);
    if (up) pthread_join(g_sc.thread, NULL);
    for (int i = 0; i < SCROLL_CHUNKS; i++) yuv_free(&g_sc.slot[i]);
    g_sc.h = 0;
}

/* The caller redraws and presents. */
void xreal_fb_set_filter(int mode) {
    pthread_mutex_lock(&g_lock);
    build_matrix(mode);
    pthread_mutex_unlock(&g_lock);
}

/* ---- gestures ----------------------------------------------------------- */

void xreal_pose_config(int tap_enabled, int head_enabled, int head_sensitivity) {
    static const float rate[3] = {42.0f, 26.0f, 16.0f}, angle[3] = {7.0f, 4.2f, 2.8f};
    int s = head_sensitivity < 0 ? 0 : head_sensitivity > 2 ? 2 : head_sensitivity;
    g_pose.tap_enabled = !!tap_enabled;
    g_pose.head_enabled = !!head_enabled;
    g_pose.head_rate_thresh = rate[s];
    g_pose.head_angle_thresh = angle[s];
    g_pose.have_yaw = 0;
}

static double quat_to_yaw_deg(double x, double y, double z, double w) {
    /* Pilot head frame: X right, Y up, Z back -> yaw around Y axis. */
    return atan2(2.0 * (w * y + x * z), 1.0 - 2.0 * (y * y + z * z)) * (180.0 / 3.14159265358979323846);
}
static double wrap_deg(double d) {
    while (d > 180.0) d -= 360.0;
    while (d < -180.0) d += 360.0;
    return d;
}

/* A flick is: fast start, at least the threshold angle, and back again within 0.7 s.
 * Turning the head to look at something has no quick return and is ignored. */
static int flick_step(double yaw, uint64_t t) {
    enum { FLICK_MS = 700, REST_MS = 250 };
    if (!g_pose.have_yaw) {
        g_pose.prev_yaw = yaw; g_pose.prev_ms = t;
        g_pose.have_yaw = 1; g_pose.flick = 0;
        return GESTURE_NONE;
    }
    uint64_t dt = t - g_pose.prev_ms;
    if (dt < 15) return GESTURE_NONE;
    double from = g_pose.prev_yaw, d = wrap_deg(yaw - from), rate = d * 1000.0 / (double)dt;
    g_pose.prev_yaw = yaw; g_pose.prev_ms = t;
    if (dt > 250) { g_pose.flick = 0; return GESTURE_NONE; }

    if (g_pose.flick == 2) { /* after any turn: wait until the head is still */
        if (fabs(rate) >= g_pose.head_rate_thresh * 0.5) g_pose.flick_ms = t;
        else if (t - g_pose.flick_ms >= REST_MS) g_pose.flick = 0;
        return GESTURE_NONE;
    }
    if (g_pose.flick == 0) {
        if (fabs(rate) < g_pose.head_rate_thresh) return GESTURE_NONE;
        g_pose.flick = rate > 0 ? 1 : -1;
        g_pose.flick_base = from;
        g_pose.flick_peak = 0;
        g_pose.flick_ms = t - dt;
    }
    double a = wrap_deg(yaw - g_pose.flick_base) * g_pose.flick;
    if (a > g_pose.flick_peak) g_pose.flick_peak = a;
    if (t - g_pose.flick_ms > FLICK_MS) {
        g_pose.flick = 2; g_pose.flick_ms = t;
        return GESTURE_NONE;
    }
    if (g_pose.flick_peak >= g_pose.head_angle_thresh && a <= g_pose.flick_peak * 0.4) {
        int dir = g_pose.flick;
        g_pose.flick = 2; g_pose.flick_ms = t;
        return dir > 0 ? GESTURE_HEAD_NEXT : GESTURE_HEAD_PREV;
    }
    return GESTURE_NONE;
}

int xreal_pose_poll(void) {
    if (!g_pose.shm) { /* phost may start after us */
        uint64_t t = now_ms();
        if (t < g_pose.retry_ms) return GESTURE_NONE;
        g_pose.retry_ms = t + 2000;
        int fd = open(POSE_SHM_PATH, O_RDONLY | O_CLOEXEC);
        if (fd < 0) return GESTURE_NONE;
        void *m = lseek(fd, 0, SEEK_END) >= (off_t)sizeof(struct xreal_pose_shm)
                      ? mmap(NULL, 4096, PROT_READ, MAP_SHARED, fd, 0) : MAP_FAILED;
        close(fd);
        if (m == MAP_FAILED) return GESTURE_NONE;
        g_pose.shm = m;
        g_pose.tap_inited = 0;
        g_pose.have_yaw = 0;
    }

    uint32_t s1, s2, valid, hseq, hside, tseq, tside;
    float q[4];
    int tries = 0;
    do {
        s1 = g_pose.shm->seq;
        __sync_synchronize();
        valid = g_pose.shm->valid;
        for (int i = 0; i < 4; i++) q[i] = g_pose.shm->q[i];
        hseq = g_pose.shm->hit_seq;
        hside = g_pose.shm->hit_side;
        tseq = g_pose.shm->tap_seq;
        tside = g_pose.shm->tap_side;
        __sync_synchronize();
        s2 = g_pose.shm->seq;
    } while ((s1 != s2 || (s1 & 1u)) && ++tries < 8);
    if (tries >= 8) return GESTURE_NONE;

    if (!g_pose.tap_inited || hseq - g_pose.last_hit_seq > 4) { /* first look, or phost restarted */
        g_pose.last_hit_seq = hseq;
        g_pose.last_tap_seq = tseq;
        g_pose.tap_inited = 1;
    } else if (hseq == 0 && tseq != g_pose.last_tap_seq) { /* older phost: series only */
        g_pose.last_tap_seq = tseq;
        g_pose.have_yaw = 0;
        if (g_pose.tap_enabled) return tside == 'R' ? GESTURE_TAP_NEXT : GESTURE_TAP_PREV;
    } else if (hseq != g_pose.last_hit_seq) {
        g_pose.last_hit_seq++; /* taps made during a slow page are delivered one by one */
        g_pose.have_yaw = 0;   /* the knock itself shakes the head */
        if (g_pose.tap_enabled) return hside == 'R' ? GESTURE_TAP_NEXT : GESTURE_TAP_PREV;
    }
    if (!g_pose.head_enabled || !valid) {
        g_pose.have_yaw = 0;
        return GESTURE_NONE;
    }
    return flick_step(quat_to_yaw_deg(q[0], q[1], q[2], q[3]), now_ms());
}
