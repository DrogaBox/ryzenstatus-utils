/* interp_cli.c — interpolación de fase t (float) desde flujos float.
 * uso: oflow_interp W H a.raw b.raw fx.f32 fy.f32 bfx.f32 bfy.f32 t out.raw */
#include "oflow.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int main(int argc, char **argv) {
    if (argc < 11) { fprintf(stderr, "uso: %s W H a b fx fy bfx bfy t out\n", argv[0]); return 2; }
    int W = atoi(argv[1]), H = atoi(argv[2]);
    size_t n = (size_t)W * H * 3, np = (size_t)W * H;
    uint8_t *a = malloc(n), *b = malloc(n);
    float *fx = malloc(4*np), *fy = malloc(4*np), *bfx = malloc(4*np), *bfy = malloc(4*np);
    FILE *f;
    f = fopen(argv[3], "rb"); if (!f || fread(a, 1, n, f) != n) return 1; fclose(f);
    f = fopen(argv[4], "rb"); if (!f || fread(b, 1, n, f) != n) return 1; fclose(f);
    f = fopen(argv[5], "rb"); if (!f || fread(fx, 4, np, f) != np) return 1; fclose(f);
    f = fopen(argv[6], "rb"); if (!f || fread(fy, 4, np, f) != np) return 1; fclose(f);
    f = fopen(argv[7], "rb"); if (!f || fread(bfx, 4, np, f) != np) return 1; fclose(f);
    f = fopen(argv[8], "rb"); if (!f || fread(bfy, 4, np, f) != np) return 1; fclose(f);
    oflow_ctx ctx;
    memset(&ctx, 0, sizeof ctx);
    ctx.w = W; ctx.h = H; ctx.rgb[0] = a; ctx.rgb[1] = b;
    ctx.fx = fx; ctx.fy = fy; ctx.bfx = bfx; ctx.bfy = bfy;
    ctx.levels = 1;
    uint8_t *out = malloc(n);
    of_interpolate(&ctx, (float)atof(argv[9]), out);
    f = fopen(argv[10], "wb"); fwrite(out, 1, n, f); fclose(f);
    return 0;
}
