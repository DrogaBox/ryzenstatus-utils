/* oflow_cli.c — CLI del flujo DIS float.
 * uso: oflow W H rgb0.raw rgb1.raw preset outfx.f32 outfy.f32 [outbfx outbfy]
 * presets: ultrafast|fast|medium. Escribe planos float32 (px). */
#include "oflow.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

int main(int argc, char **argv)
{
    if (argc < 8) {
        fprintf(stderr, "uso: %s W H rgb0.raw rgb1.raw preset outfx outfy [outbfx outbfy]\n",
                argv[0]);
        return 2;
    }
    int W = atoi(argv[1]), H = atoi(argv[2]);
    size_t n = (size_t)W * H * 3;
    uint8_t *a = malloc(n), *b = malloc(n);
    FILE *f = fopen(argv[3], "rb");
    if (!f || fread(a, 1, n, f) != n) return 1;
    fclose(f);
    f = fopen(argv[4], "rb");
    if (!f || fread(b, 1, n, f) != n) return 1;
    fclose(f);

    const oflow_preset *p = &OF_PRESET_MEDIUM;
    if (!strcmp(argv[5], "ultrafast")) p = &OF_PRESET_ULTRAFAST;
    else if (!strcmp(argv[5], "fast")) p = &OF_PRESET_FAST;
    else if (!strcmp(argv[5], "medium")) p = &OF_PRESET_MEDIUM;
    else if (!strcmp(argv[5], "novar")) p = &OF_PRESET_NOVAR;

    double t0 = now_ms();
    oflow_ctx *ctx = of_init(a, b, W, H, p);
    of_compute(ctx);
    /* a resolución completa: nivel 0 ya es w x h */
    memcpy(ctx->fx, ctx->U0x[0], sizeof(float) * (size_t)W * H);
    memcpy(ctx->fy, ctx->U0y[0], sizeof(float) * (size_t)W * H);
    memcpy(ctx->bfx, ctx->U1x[0], sizeof(float) * (size_t)W * H);
    memcpy(ctx->bfy, ctx->U1y[0], sizeof(float) * (size_t)W * H);
    double t1 = now_ms();

    size_t np = (size_t)W * H;
    f = fopen(argv[6], "wb"); fwrite(ctx->fx, 4, np, f); fclose(f);
    f = fopen(argv[7], "wb"); fwrite(ctx->fy, 4, np, f); fclose(f);
    if (argc > 8) {
        f = fopen(argv[8], "wb"); fwrite(ctx->bfx, 4, np, f); fclose(f);
        f = fopen(argv[9], "wb"); fwrite(ctx->bfy, 4, np, f); fclose(f);
    }
    fprintf(stderr, "oflow %dx%d preset=%s flujo_ms=%.1f\n", W, H, argv[5],
            t1 - t0);
    of_free(ctx);
    free(a); free(b);
    return 0;
}
