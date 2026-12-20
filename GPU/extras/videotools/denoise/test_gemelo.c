/*
 * test_gemelo.c — el gemelo C de los kernels MSL (mctf_run_gemelo) tiene
 * que dar EXACTAMENTE lo mismo que la referencia escalar (mctf_filter)
 * para los mismos frames: mismos píxeles de salida, misma estimación de
 * ruido. Prueba tamaños múltiplos y no múltiplos de 16 (bordes), con
 * ruido y con movimiento, con 1 y 2 referencias, σ fijo y auto.
 */
#include "mctf.h"
#include "mctf_gemelo.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint32_t xs(uint32_t *s)
{
    uint32_t x = *s;
    x ^= x << 13; x ^= x >> 17; x ^= x << 5;
    return *s = x;
}

static void gen_frame(uint8_t *y, uint8_t *u, uint8_t *v, int W, int H,
                      int t, uint32_t *seed, int noise)
{
    /* contenido en movimiento (cuadrados que se desplazan) + ruido */
    for (int j = 0; j < H; j++) {
        for (int i = 0; i < W; i++) {
            int base = ((i / 32 + t) % 2) ? 90 : 160;
            int sq = ((i - 8 * t) / 24 + (j + 5 * t) / 24) % 2 ? 60 : 0;
            int val = base + sq;
            int n = noise ? (int)(xs(seed) % (2 * noise + 1)) - noise : 0;
            int x = val + n;
            if (x < 0) x = 0;
            if (x > 255) x = 255;
            y[j * W + i] = (uint8_t)x;
        }
    }
    for (int j = 0; j < H / 2; j++)
        for (int i = 0; i < W / 2; i++) {
            u[j * (W / 2) + i] = (uint8_t)(110 + (noise ? (int)(xs(seed) % (2 * noise + 1)) - noise : 0));
            v[j * (W / 2) + i] = (uint8_t)(140 + (noise ? (int)(xs(seed) % (2 * noise + 1)) - noise : 0));
        }
}

static int run_case(int W, int H, int frames, int range, int refs,
                    int sigma, int noise)
{
    mctf_ctx *a = mctf_init(W, H, range, refs, sigma, sigma);
    mctf_ctx *b = mctf_init(W, H, range, refs, sigma, sigma);
    size_t py = (size_t)W * H, pc = py / 4;
    uint8_t *y = malloc(py), *u = malloc(pc), *v = malloc(pc);
    uint8_t *y1 = malloc(py), *u1 = malloc(pc), *v1 = malloc(pc);
    uint8_t *y2 = malloc(py), *u2 = malloc(pc), *v2 = malloc(pc);
    uint32_t seed = W * 131071u + H * 31u + frames;
    int ok = 1;
    for (int f = 0; f < frames; f++) {
        gen_frame(y, u, v, W, H, f, &seed, noise);
        mctf_filter(a, y, u, v, y1, u1, v1);
        mctf_run_gemelo(b, y, u, v, y2, u2, v2);
        if (memcmp(y1, y2, py) || memcmp(u1, u2, pc) || memcmp(v1, v2, pc)) {
            printf("FALLO %dx%d r%d s%d: frame %d distinto\n",
                   W, H, refs, sigma, f);
            ok = 0;
            break;
        }
    }
    if (a->noise_est != b->noise_est) {
        printf("FALLO %dx%d: noise_est %d != %d\n", W, H,
               a->noise_est, b->noise_est);
        ok = 0;
    }
    printf("%s %dx%d refs=%d sigma=%d ruido=%d: noise_est=%d "
           "(%d frames iguales)\n", ok ? "OK  " : "FALLA", W, H, refs,
           sigma, noise, a->noise_est, frames);
    mctf_free(a); mctf_free(b);
    free(y); free(u); free(v); free(y1); free(u1); free(v1);
    free(y2); free(u2); free(v2);
    return ok;
}

int main(void)
{
    int ok = 1;
    ok &= run_case(64, 64, 8, 8, 2, 10, 8);
    ok &= run_case(1920, 1080, 6, 24, 2, 0, 12);   /* σ auto */
    ok &= run_case(328, 178, 10, 16, 1, 6, 5);      /* bordes, 1 ref */
    ok &= run_case(48, 32, 5, 4, 2, 20, 15);
    printf(ok ? "TODOS LOS TESTS OK\n" : "HAY FALLLOS\n");
    return ok ? 0 : 1;
}
