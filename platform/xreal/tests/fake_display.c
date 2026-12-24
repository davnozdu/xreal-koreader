/* LD_PRELOAD stand-in for libxrealcomp.so: keeps the last picture, for tests off the glasses. */
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { W = 1920, H = 1080, SIZE = W * H * 3 / 2 };
static uint8_t *buf[3], *kept;
static int next_buf, last_buf, frames;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

int xreal_comp_active(void) { return 1; }
int xreal_comp_render_i420(int (*render)(void *, uint8_t *), void *ctx) {
    pthread_mutex_lock(&lock);
    for (int i = 0; i < 3; i++)
        if (!buf[i]) { buf[i] = malloc(SIZE); memset(buf[i], 0, W * H); memset(buf[i] + W * H, 128, W * H / 2); }
    int rc = render(ctx, buf[next_buf]);
    last_buf = next_buf;
    next_buf = (next_buf + 1) % 3;
    frames++;
    pthread_mutex_unlock(&lock);
    return rc;
}
int xreal_test_frames(void) { return frames; }
void xreal_test_keep(void) {
    pthread_mutex_lock(&lock);
    if (!kept) kept = malloc(SIZE);
    memcpy(kept, buf[last_buf], SIZE);
    pthread_mutex_unlock(&lock);
}
/* Luma pixels in rows [y0,y1) that differ from the kept picture by more than 2 */
int xreal_test_diff(int y0, int y1) {
    int n = 0;
    pthread_mutex_lock(&lock);
    for (int i = y0 * W; i < y1 * W; i++) n += abs(kept[i] - buf[last_buf][i]) > 2;
    pthread_mutex_unlock(&lock);
    return n;
}
static int c8(int v) { return v < 0 ? 0 : v > 255 ? 255 : v; }
void xreal_test_save(const char *path) {
    FILE *f = fopen(path, "wb");
    if (!f) return;
    pthread_mutex_lock(&lock);
    const uint8_t *y = buf[last_buf], *u = y + W * H, *v = u + W * H / 4;
    fprintf(f, "P6\n%d %d\n255\n", W, H);
    for (int j = 0; j < H; j++)
        for (int i = 0; i < W; i++) {
            int l = y[j * W + i], cu = u[j / 2 * (W / 2) + i / 2] - 128, cv = v[j / 2 * (W / 2) + i / 2] - 128;
            uint8_t p[3] = {(uint8_t)c8(l + 359 * cv / 256), (uint8_t)c8(l - (88 * cu + 183 * cv) / 256), (uint8_t)c8(l + 454 * cu / 256)};
            fwrite(p, 1, 3, f);
        }
    pthread_mutex_unlock(&lock);
    fclose(f);
}
