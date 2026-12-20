/* flowmetal_cli.m — raw RGB flow/interpolation CLI and GPU benchmark.
 * flow: flowmetal flow W H a.rgb b.rgb preset outfx.f32 outfy.f32 [outbfx outbfy]
 * interp: flowmetal interp W H a.rgb b.rgb preset t out.rgb
 * bench: flowmetal bench W H preset [iters]
 */
#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#include "flowmetal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <time.h>

static double now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static int load_raw(const char *path, size_t n, uint8_t **out)
{
    uint8_t *p = malloc(n);
    if (!p) return -1;
    FILE *f = fopen(path, "rb");
    if (!f) { free(p); return -1; }
    size_t got = fread(p, 1, n, f);
    fclose(f);
    if (got != n) { free(p); return -1; }
    *out = p;
    return 0;
}

static int save_raw(const char *path, const void *p, size_t n)
{
    FILE *f = fopen(path, "wb");
    if (!f) return -1;
    size_t w = fwrite(p, 1, n, f);
    fclose(f);
    return w == n ? 0 : -1;
}

static int pb_from_rgb(CVPixelBufferRef pb, const uint8_t *rgb, int w, int h)
{
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *base = CVPixelBufferGetBaseAddress(pb);
    size_t stride = CVPixelBufferGetBytesPerRow(pb);
    if (!base) { CVPixelBufferUnlockBaseAddress(pb, 0); return -1; }
    for (int y = 0; y < h; y++) {
        uint8_t *row = base + (size_t)y * stride;
        const uint8_t *src = rgb + (size_t)y * w * 3;
        for (int x = 0; x < w; x++) {
            row[4*x + 0] = src[3*x + 2];
            row[4*x + 1] = src[3*x + 1];
            row[4*x + 2] = src[3*x + 0];
            row[4*x + 3] = 255;
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    return 0;
}

static int pb_to_rgb(CVPixelBufferRef pb, uint8_t *rgb, int w, int h)
{
    CVPixelBufferLockBaseAddress(pb, 1);
    const uint8_t *base = CVPixelBufferGetBaseAddress(pb);
    size_t stride = CVPixelBufferGetBytesPerRow(pb);
    if (!base) { CVPixelBufferUnlockBaseAddress(pb, 1); return -1; }
    for (int y = 0; y < h; y++) {
        const uint8_t *row = base + (size_t)y * stride;
        uint8_t *dst = rgb + (size_t)y * w * 3;
        for (int x = 0; x < w; x++) {
            dst[3*x + 0] = row[4*x + 2];
            dst[3*x + 1] = row[4*x + 1];
            dst[3*x + 2] = row[4*x + 0];
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 1);
    return 0;
}

static int pm(int x, int y, int c)
{
    double v = 128.0 + 45.0 * sin(x * 0.061 + c * 1.7)
             + 35.0 * sin(y * 0.093 + c * 2.3)
             + 25.0 * sin((x + y) * 0.037 + c * 0.7);
    int ix = (x / 24 + y / 24) & 1;
    v += ix ? 28.0 : -22.0;
    int iv = (int)v;
    return iv < 0 ? 0 : (iv > 255 ? 255 : iv);
}

static int make_synth(int w, int h, int shift_x, int shift_y, uint8_t *rgb)
{
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++)
            for (int c = 0; c < 3; c++) {
                int sx = x - shift_x, sy = y - shift_y;
                if (sx < 0) sx = 0; if (sx >= w) sx = w - 1;
                if (sy < 0) sy = 0; if (sy >= h) sy = h - 1;
                rgb[3 * ((size_t)y * w + x) + c] = (uint8_t)pm(sx, sy, c);
            }
    return 0;
}

static int cmd_flow(int argc, char **argv)
{
    if (argc < 8) {
        fprintf(stderr, "uso: flowmetal flow W H a.rgb b.rgb preset outfx outfy [outbfx outbfy]\n");
        return 2;
    }
    int w = atoi(argv[1]), h = atoi(argv[2]);
    size_t n = (size_t)w * h * 3;
    uint8_t *a = NULL, *b = NULL;
    if (load_raw(argv[3], n, &a) || load_raw(argv[4], n, &b)) {
        fprintf(stderr, "no se pudo leer RGB\n"); return 1;
    }
    ofm_ctx *ctx = ofm_create(argv[5]);
    if (!ctx) { fprintf(stderr, "ofm_create fallo\n"); return 1; }
    CVPixelBufferRef pba = NULL, pbb = NULL;
    if (ofm_create_pb(w, h, &pba) || ofm_create_pb(w, h, &pbb)) return 1;
    pb_from_rgb(pba, a, w, h);
    pb_from_rgb(pbb, b, w, h);
    double t0 = now_ms();
    int rc = ofm_flow(ctx, pba, pbb);
    double t1 = now_ms();
    if (rc != 0) {
        char err[256];
        ofm_error(ctx, err, sizeof err);
        fprintf(stderr, "ofm_flow: %s\n", err);
        return 1;
    }
    size_t np = (size_t)w * h;
    float *fx = malloc(np * 4), *fy = malloc(np * 4), *bfx = malloc(np * 4), *bfy = malloc(np * 4);
    ofm_copy_flow(ctx, fx, fy, bfx, bfy);
    save_raw(argv[6], fx, np * 4);
    save_raw(argv[7], fy, np * 4);
    if (argc > 9) {
        save_raw(argv[8], bfx, np * 4);
        save_raw(argv[9], bfy, np * 4);
    }
    double mx = 0, my = 0;
    for (size_t k = 0; k < np; k++) {
        double ax = fx[k], ay = fy[k];
        mx += ax < 0 ? -ax : ax; my += ay < 0 ? -ay : ay;
    }
    fprintf(stderr, "flowmetal flow %dx%d preset=%s ms=%.2f |f| mean=(%.3f,%.3f)\n",
            w, h, argv[5], t1 - t0, mx / np, my / np);
    CVPixelBufferRelease(pba); CVPixelBufferRelease(pbb);
    ofm_destroy(ctx);
    free(a); free(b); free(fx); free(fy); free(bfx); free(bfy);
    return 0;
}

static int cmd_interp(int argc, char **argv)
{
    if (argc < 8) {
        fprintf(stderr, "uso: flowmetal interp W H a.rgb b.rgb preset t out.rgb\n");
        return 2;
    }
    int w = atoi(argv[1]), h = atoi(argv[2]);
    size_t n = (size_t)w * h * 3;
    uint8_t *a = NULL, *b = NULL, *out = malloc(n);
    if (load_raw(argv[3], n, &a) || load_raw(argv[4], n, &b)) {
        fprintf(stderr, "no se pudo leer RGB\n"); return 1;
    }
    float t = (float)atof(argv[6]);
    ofm_ctx *ctx = ofm_create(argv[5]);
    if (!ctx) return 1;
    CVPixelBufferRef pba = NULL, pbb = NULL, pbo = NULL;
    if (ofm_create_pb(w, h, &pba) || ofm_create_pb(w, h, &pbb) || ofm_create_pb(w, h, &pbo)) return 1;
    pb_from_rgb(pba, a, w, h);
    pb_from_rgb(pbb, b, w, h);
    double t0 = now_ms();
    int rc = ofm_process(ctx, pba, pbb, t, pbo);
    double t1 = now_ms();
    if (rc != 0) {
        char err[256];
        ofm_error(ctx, err, sizeof err);
        fprintf(stderr, "ofm_process: %s\n", err);
        return 1;
    }
    pb_to_rgb(pbo, out, w, h);
    save_raw(argv[7], out, n);
    fprintf(stderr, "flowmetal interp %dx%d preset=%s t=%.3f ms=%.2f\n",
            w, h, argv[5], t, t1 - t0);
    CVPixelBufferRelease(pba); CVPixelBufferRelease(pbb); CVPixelBufferRelease(pbo);
    ofm_destroy(ctx);
    free(a); free(b); free(out);
    return 0;
}

static int cmd_bench(int argc, char **argv)
{
    if (argc < 5) {
        fprintf(stderr, "uso: flowmetal bench W H preset [iters]\n"); return 2;
    }
    int w = atoi(argv[1]), h = atoi(argv[2]);
    const char *preset = argv[3];
    int iters = argc > 4 ? atoi(argv[4]) : 5;
    if (iters < 1) iters = 1;
    size_t n = (size_t)w * h * 3;
    uint8_t *a = malloc(n), *b = malloc(n);
    make_synth(w, h, 0, 0, a);
    make_synth(w, h, 2, 1, b);
    ofm_ctx *ctx = ofm_create(preset);
    if (!ctx) { fprintf(stderr, "ofm_create fallo\n"); return 1; }
    CVPixelBufferRef pba = NULL, pbb = NULL, pbo = NULL;
    if (ofm_create_pb(w, h, &pba) || ofm_create_pb(w, h, &pbb) || ofm_create_pb(w, h, &pbo)) return 1;
    pb_from_rgb(pba, a, w, h);
    pb_from_rgb(pbb, b, w, h);
    /* warmup */
    for (int i = 0; i < 2; i++) {
        if (ofm_process(ctx, pba, pbb, 0.5f, pbo) != 0) {
            char err[256]; ofm_error(ctx, err, sizeof err);
            fprintf(stderr, "warmup: %s\n", err); return 1;
        }
    }
    double t0 = now_ms();
    for (int i = 0; i < iters; i++) {
        if (ofm_process(ctx, pba, pbb, 0.5f, pbo) != 0) {
            char err[256]; ofm_error(ctx, err, sizeof err);
            fprintf(stderr, "bench: %s\n", err); return 1;
        }
    }
    double tot = (now_ms() - t0) / iters;
    ofm_set_profile(ctx, 1);
    if (ofm_process(ctx, pba, pbb, 0.5f, pbo) != 0) {
        char err[256]; ofm_error(ctx, err, sizeof err);
        fprintf(stderr, "profile: %s\n", err); return 1;
    }
    double tm[6];
    ofm_get_profile(ctx, tm);
    ofm_set_profile(ctx, 0);
    printf("bench %dx%d preset=%s iters=%d total=%.2f ms\n", w, h, preset, iters, tot);
    printf("  stages(profile, ms): prep=%.2f search=%.2f densify=%.2f var=%.2f interp=%.2f | sum=%.2f wall=%.2f\n",
           tm[0], tm[1], tm[2], tm[3], tm[4],
           tm[0] + tm[1] + tm[2] + tm[3] + tm[4], tm[5]);
    CVPixelBufferRelease(pba); CVPixelBufferRelease(pbb); CVPixelBufferRelease(pbo);
    ofm_destroy(ctx);
    free(a); free(b);
    return 0;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "uso: flowmetal flow|interp|bench ...\n");
            return 2;
        }
        if (!strcmp(argv[1], "flow")) return cmd_flow(argc - 1, argv + 1);
        if (!strcmp(argv[1], "interp")) return cmd_interp(argc - 1, argv + 1);
        if (!strcmp(argv[1], "bench")) return cmd_bench(argc - 1, argv + 1);
        fprintf(stderr, "subcomando desconocido\n");
        return 2;
    }
}
