/* Host test for xreal_fb.c: colour, scroll engine and gestures, with a fake compositor.
 * cc -O2 -Wall -Wextra -o /tmp/fb_test platform/xreal/tests/fb_test.c -lm -lpthread -ldl && /tmp/fb_test */
#define VIEW_CONF_PATH "/tmp/xreal_fb_test_view.conf"
#define LENS_KICK_PATH "/tmp/xreal_fb_test_kick"
#include "../xreal_fb.c"

static int fails;
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("FAIL %d: ", __LINE__); printf(__VA_ARGS__); puts(""); } } while (0)

static uint8_t out[1920 * 1080 * 3 / 2];
static int frames, torn, stepped_bad, last_top = -1;
static int64_t stamp[4096];
static int check_steps;

/* Test document: the shade of row y encodes y, so any missing or doubled row shows. */
static int shade(int y) { return (y * 7) & 0xff; }

static int fake_render(int (*render)(void *, uint8_t *), void *ctx) {
    int rc = render(ctx, out);
    if (check_steps && frames < 4096) {
        stamp[frames] = now_ns();
        const uint8_t *p = out + (size_t)(g_fb.view_y + g_sc.top) * 1920 + g_fb.view_x;
        for (int y = 0; y < g_sc.h; y++) {
            int s = shade(g_sc.pos + y), want = apply1(g_fb.m[0], s, s, s);
            if (p[(size_t)y * 1920] != want || p[(size_t)y * 1920 + g_fb.view_w - 1] != want) { torn++; break; }
        }
        if (last_top >= 0 && g_sc.pos != last_top + 1) stepped_bad++;
        last_top = g_sc.pos;
    }
    frames++;
    return rc;
}

static void setup(int view) {
    char v[8];
    snprintf(v, sizeof v, "%d", view);
    setenv("XREAL_VIEW_MODE", v, 1);
    memset(&g_fb, 0, sizeof g_fb);
    g_fb.view_mode = load_view_mode();
    g_fb.view_w = k_views[view].w; g_fb.view_h = k_views[view].h;
    g_fb.view_x = (1920 - g_fb.view_w) / 2; g_fb.view_y = (1080 - g_fb.view_h) / 2;
    g_fb.shadow = calloc(4, (size_t)g_fb.view_w * g_fb.view_h);
    yuv_alloc(&g_fb.base, (size_t)g_fb.view_w * g_fb.view_h, (size_t)g_fb.view_w * g_fb.view_h / 4);
    g_fb.comp_render = fake_render;
    g_fb.opened = 1;
    memset(out, 0, 1920 * 1080);
    memset(out + 1920 * 1080, 128, 1920 * 1080 / 2);
}

static void put_chunk(int n, int h) {
    uint8_t *b = malloc((size_t)g_fb.view_w * 4 * h);
    for (int y = 0; y < h; y++) memset(b + (size_t)y * g_fb.view_w * 4, shade(n * h + y), (size_t)g_fb.view_w * 4);
    CHECK(xreal_scroll_put(n, b, g_fb.view_w * 4, 0, h) == 0, "put %d", n);
    free(b);
}

static void test_colour(void) {
    static const int want[4][2][3] = { /* filtered RGB for white and black */
        {{0, 0, 0}, {198, 190, 174}}, {{0, 0, 0}, {214, 158, 92}},
        {{214, 200, 170}, {24, 22, 18}}, {{218, 218, 218}, {0, 0, 0}},
    };
    for (int f = 0; f < 4; f++) {
        build_matrix(f);
        for (int k = 0; k < 2; k++) {
            int s = k ? 0 : 255, r = want[f][k][0], g = want[f][k][1], b = want[f][k][2];
            int y = (77 * r + 150 * g + 29 * b) / 256, u = (-43 * r - 85 * g + 128 * b) / 256 + 128,
                v = (128 * r - 107 * g - 21 * b) / 256 + 128;
            CHECK(abs(apply1(g_fb.m[0], s, s, s) - y) <= 1 && abs(apply1(g_fb.m[1], s, s, s) - u) <= 1 &&
                  abs(apply1(g_fb.m[2], s, s, s) - v) <= 1, "filter %d colour %d", f, k);
        }
        if (f < 2) CHECK(apply1(g_fb.m[0], 255, 255, 255) == 0 && apply1(g_fb.m[1], 255, 255, 255) == 128 &&
                         apply1(g_fb.m[2], 255, 255, 255) == 128, "night background is not pure black");
        /* vector code = scalar code */
        uint8_t src[64 * 4], a[64], u[32], v[32];
        for (int i = 0; i < 256; i++) src[i] = (uint8_t)(i * 73 + 11);
        row_luma(src, 63, a);
        for (int x = 0; x < 63; x++) CHECK(a[x] == apply1(g_fb.m[0], src[x*4], src[x*4+1], src[x*4+2]), "luma %d/%d", f, x);
        row_chroma(src, src, 64, u, v);
        for (int x = 0; x < 64; x += 2) {
            int c[3];
            for (int k = 0; k < 3; k++) c[k] = (2 * src[x*4+k] + 2 * src[x*4+4+k] + 2) >> 2;
            CHECK(u[x/2] == apply1(g_fb.m[1], c[0], c[1], c[2]) && v[x/2] == apply1(g_fb.m[2], c[0], c[1], c[2]), "chroma %d/%d", f, x);
        }
    }
}

static void test_present(int view) {
    setup(view);
    build_matrix(FILTER_COMICS);
    memset(g_fb.shadow, 0xff, (size_t)g_fb.view_w * 4 * g_fb.view_h);
    CHECK(xreal_fb_present() == 0, "present");
    int inside = 0, outside = 0;
    for (int y = 0; y < 1080; y++)
        for (int x = 0; x < 1920; x++) {
            int in = x >= g_fb.view_x && x < g_fb.view_x + g_fb.view_w && y >= g_fb.view_y && y < g_fb.view_y + g_fb.view_h;
            int lit = out[y * 1920 + x] > 200;
            if (in) inside += lit; else outside += lit;
        }
    CHECK(inside == g_fb.view_w * g_fb.view_h && outside == 0, "window %d: %d in, %d out", view, inside, outside);
    int64_t t = now_ns();
    for (int i = 0; i < 50; i++) xreal_fb_present();
    printf("window %d: present %.2f ms\n", view, (now_ns() - t) / 50e6);
    xreal_fb_close();
}

static void test_scroll(void) {
    const int h = 300, pps = 60, start = 250, end = 700;
    setup(0);
    build_matrix(FILTER_OLED_NIGHT);
    CHECK(xreal_scroll_open(10, h) == 0, "open");
    CHECK(xreal_scroll_start(start, end, pps) != 0, "must not start without chunks");
    put_chunk(0, h); put_chunk(1, h);
    frames = 0; last_top = -1; check_steps = 1;
    CHECK(xreal_scroll_start(start, end, pps) == 0, "start");
    for (int i = 0; i < 400 && xreal_scroll_pos() < end; i++) {
        int n = xreal_scroll_need();
        if (n >= 0) put_chunk(n, h);
        usleep(25000);
    }
    CHECK(xreal_scroll_stop() == end, "end %d", g_sc.pos);
    usleep(30000);
    int f = frames;
    usleep(100000);
    CHECK(frames == f, "still drawing after stop");
    CHECK(f == end - start, "%d frames for %d px", f, end - start);
    CHECK(!torn && !stepped_bad, "%d torn, %d uneven steps", torn, stepped_bad);
    double worst = 0;
    for (int i = 1; i < f; i++) { double e = fabs((stamp[i] - stamp[i - 1]) / 1e6 - 1000.0 / pps); if (e > worst) worst = e; }
    printf("scroll: %d one-pixel steps, worst timing error %.2f ms, %u waits\n", f, worst, g_sc.late);
    /* starved: holds the picture, then goes on */
    check_steps = 0;
    xreal_scroll_open(10, h); put_chunk(0, h); xreal_scroll_start(0, end, 120);
    usleep(60000);
    CHECK(xreal_scroll_pos() == 0 && xreal_scroll_late() > 0, "starved scroll moved");
    put_chunk(1, h); usleep(100000);
    CHECK(xreal_scroll_pos() > 0, "did not go on after the chunk came");
    xreal_fb_close();
}

static struct xreal_pose_shm S;
static int flick(double angle, double out_ms, double hold, double back) {
    memset(&S, 0, sizeof S);
    S.valid = 1; g_pose.shm = &S; g_pose.tap_inited = 0;
    xreal_pose_config(1, 1, 1);
    int res = 0;
    for (uint64_t t = 1000; t < 1000 + 300 + out_ms + hold + back + 800; t += 25) {
        double p = (double)t - 1300, y = p < 0 ? 0 : p < out_ms ? angle * p / out_ms : p < out_ms + hold ? angle
                 : p < out_ms + hold + back ? angle * (1 - (p - out_ms - hold) / back) : 0;
        int g = flick_step(y, t);
        if (g) res = res * 10 + g;
    }
    g_pose.shm = NULL;
    return res;
}

static void test_gestures(void) {
    CHECK(flick(10, 150, 50, 150) == GESTURE_HEAD_NEXT, "flick right");
    CHECK(flick(-10, 150, 50, 150) == GESTURE_HEAD_PREV, "flick left");
    CHECK(flick(20, 500, 1500, 500) == 0, "looking aside turned a page");
    CHECK(flick(40, 300, 700, 300) == 0, "quick look aside turned a page");
    CHECK(flick(20, 1500, 500, 1500) == 0, "slow turn turned a page");
    CHECK(flick(2, 60, 0, 60) == 0, "small shake turned a page");
    memset(&S, 0, sizeof S);
    S.valid = 1; S.q[3] = 1; S.hit_seq = 7; g_pose.shm = &S; g_pose.tap_inited = 0;
    CHECK(xreal_pose_poll() == 0, "old tap reported");
    S.hit_seq += 2; S.hit_side = 'R';
    CHECK(xreal_pose_poll() == GESTURE_TAP_NEXT && xreal_pose_poll() == GESTURE_TAP_NEXT && xreal_pose_poll() == 0, "two quick taps");
    S.hit_seq = 1;
    CHECK(xreal_pose_poll() == 0, "phost restart reported a tap");
    S.tap_seq = 5; S.tap_side = 'R';
    CHECK(xreal_pose_poll() == 0, "a series reported next to single taps");
    /* a phost without single taps */
    S.hit_seq = 0; g_pose.tap_inited = 0;
    CHECK(xreal_pose_poll() == 0, "old series reported");
    S.tap_seq++; S.tap_side = 'L';
    CHECK(xreal_pose_poll() == GESTURE_TAP_PREV && xreal_pose_poll() == 0, "double tap with an old phost");
    g_pose.shm = NULL;
}

static int panel = -1;
static int fake_screen(int on) { panel = on; return 0; }
static void test_panel(void) {
    setup(0);
    g_fb.set_screen = fake_screen;
    unlink(LENS_KICK_PATH);
    xreal_fb_set_panel(1);
    CHECK(panel == -1, "switched on twice");
    xreal_fb_set_panel(0);
    CHECK(panel == 0 && access(LENS_KICK_PATH, F_OK), "panel off");
    xreal_fb_close();
    CHECK(panel == 1 && !access(LENS_KICK_PATH, F_OK), "left with a dark panel");
    unlink(LENS_KICK_PATH);
}

int main(void) {
    test_panel();
    test_colour();
    for (int v = 0; v < VIEW_COUNT; v++) test_present(v);
    test_scroll();
    test_gestures();
    printf(fails ? "%d FAILED\n" : "all ok\n", fails);
    return fails != 0;
}
