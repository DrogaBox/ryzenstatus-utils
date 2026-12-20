/*
 * test_gemelo.c — compara el gemelo C del kernel MSL (h10p_analyze_frame_tile,
 * mismo recorrido de tiles/bordes que metal/maxrgb_hist.metal) contra la
 * referencia escalar (h10p_analyze_frame_scalar).
 *
 * Ambos deben dar exactamente los mismos hist[1024], maxscl, sum, npix y
 * nbright, y por lo tanto los mismos metadatos ST 2094-40.
 * Prueba con tamaños múltiplos y no múltiplos de 64 (bordes) y con LUT
 * PQ real. También valida el escritor de SEI contra un patrón conocido.
 */
#include "hdr10plus.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint32_t xorshift32(uint32_t *s)
{
    uint32_t x = *s;
    x ^= x << 13; x ^= x >> 17; x ^= x << 5;
    return *s = x;
}

static int check_acc(const h10p_accum *a, const h10p_accum *b, const char *what)
{
    int ok = 1;
    if (a->npix != b->npix || a->sum_tenths != b->sum_tenths ||
        a->nbright != b->nbright ||
        a->maxscl_code[0] != b->maxscl_code[0] ||
        a->maxscl_code[1] != b->maxscl_code[1] ||
        a->maxscl_code[2] != b->maxscl_code[2]) {
        printf("FALLO %s: acumuladores distintos\n", what);
        ok = 0;
    }
    for (int i = 0; i < H10P_LUT_SIZE; i++) {
        if (a->hist[i] != b->hist[i]) {
            printf("FALLO %s: hist[%d] %llu != %llu\n", what, i,
                   (unsigned long long)a->hist[i],
                   (unsigned long long)b->hist[i]);
            ok = 0;
            break;
        }
    }
    return ok;
}

static int run_case(int W, int H, uint32_t seed)
{
    h10p_ctx ctx;
    h10p_ctx_init(&ctx, W, H);
    size_t plane = (size_t)W * H;
    uint16_t *g = malloc(plane * 2), *b = malloc(plane * 2),
             *r = malloc(plane * 2);
    for (size_t i = 0; i < plane; i++) {
        g[i] = xorshift32(&seed) & 1023;
        b[i] = xorshift32(&seed) & 1023;
        r[i] = xorshift32(&seed) & 1023;
    }
    h10p_accum a1, a2;
    h10p_analyze_frame_scalar(&ctx, g, b, r, 10000u, &a1);
    h10p_analyze_frame_tile(&ctx, g, b, r, 10000u, &a2);
    int ok = check_acc(&a1, &a2, "tile vs escalar");

    h10p_frame_meta m1, m2;
    h10p_meta_from_accum(&ctx, &a1, 10000u, &m1);
    h10p_meta_from_accum(&ctx, &a2, 10000u, &m2);
    if (memcmp(&m1, &m2, sizeof(m1))) {
        printf("FALLO %dx%d: metadatos distintos\n", W, H);
        ok = 0;
    }
    printf("%s %dx%d: maxscl=%u/%u/%u avg=%u p50=%u p99=%u\n",
           ok ? "OK  " : "FALLA", W, H, m1.maxscl[0], m1.maxscl[1],
           m1.maxscl[2], m1.average_maxrgb, m1.percentile_val[4],
           m1.percentile_val[8]);
    free(g); free(b); free(r);
    return ok;
}

int main(void)
{
    int ok = 1;
    /* múltiplo exacto de 64, impar, y tamaños chicos raros (bordes) */
    ok &= run_case(64, 64, 1);
    ok &= run_case(65, 63, 2);
    ok &= run_case(321, 177, 3);
    ok &= run_case(1920, 1080, 4);
    ok &= run_case(137, 4097, 5);

    /* SEI con la estructura mínima válida (perfil A, 9 percentiles en
       cero). Cabecera T.35 fija de 7 bytes (B5 003C 0001 04 01) + 2 bits
       num_windows + 27 + 1 + 4*17 + 4 + 9*24 + 10 + 1 + 1 + 1 = 331 bits
       => payload de 49 bytes con relleno en cero (387 bits). */
    h10p_frame_meta m;
    memset(&m, 0, sizeof(m));
    m.num_percentiles = 9;
    for (int i = 0; i < 9; i++)
        m.percentile_pct[i] = H10P_DIST_9[i];
    uint8_t sei[64];
    size_t n = h10p_sei_build(&m, sei, sizeof(sei));
    if (n != 49 || sei[0] != 0xB5 || sei[1] != 0x00 || sei[2] != 0x3C ||
        sei[3] != 0x00 || sei[4] != 0x01 || sei[5] != 4 || sei[6] != 1) {
        printf("FALLO SEI vacio: n=%zu\n", n);
        ok = 0;
    } else {
        printf("OK   SEI vacio: %zu bytes, cabecera B5 003C 0001 04 01\n", n);
    }
    /* Payload con datos: 48 bytes con 9 percentiles (verificado byte a byte
       contra x265 en el test del stream codificado, run_tests.sh). */
    printf(ok ? "TODOS LOS TESTS OK\n" : "HAY FALLLOS\n");
    return ok ? 0 : 1;
}
