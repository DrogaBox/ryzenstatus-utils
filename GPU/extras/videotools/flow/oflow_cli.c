/* oflow_cli.c — calcula el flujo A->B de dos raw RGB24 y lo escribe como
 * dos planos int16 Q8 (x, y). Uso: oflow W H rgb0.raw rgb1.raw out_x.raw out_y.raw */
#include "oflow.h"
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    if (argc < 7) { fprintf(stderr, "uso: %s W H rgb0.raw rgb1.raw outx outy\n", argv[0]); return 2; }
    int W = atoi(argv[1]), H = atoi(argv[2]);
    size_t n = (size_t)W * H * 3;
    uint8_t *a = malloc(n), *b = malloc(n);
    FILE *f = fopen(argv[3], "rb"); if (!f || fread(a, 1, n, f) != n) return 1; fclose(f);
    f = fopen(argv[4], "rb"); if (!f || fread(b, 1, n, f) != n) return 1; fclose(f);
    oflow_ctx *ctx = of_init(a, b, W, H);
    of_compute(ctx);
    int16_t *ox = malloc((size_t)W * H * 2), *oy = malloc((size_t)W * H * 2);
    for (size_t i = 0; i < (size_t)W * H; i++) { ox[i] = (int16_t)(ctx->fx[0][i] >> 8); oy[i] = (int16_t)(ctx->fy[0][i] >> 8); }
    f = fopen(argv[5], "wb"); fwrite(ox, 2, (size_t)W * H, f); fclose(f);
    f = fopen(argv[6], "wb"); fwrite(oy, 2, (size_t)W * H, f); fclose(f);
    fprintf(stderr, "oflow %dx%d listo\n", W, H);
    return 0;
}
