/*
 * hdr10plus.c — análisis de frames gbrp10le para HDR10+ (ST 2094-40 v1).
 *
 * Entrada: frames RGB de 10 bits planos (ffmpeg -pix_fmt gbrp10le), tres
 * planos G, B, R, cada muestra en un contenedor de 16 bits little-endian
 * (valores 0..1023). Con RGB directo el maxRGB no necesita conversión de
 * color, y así el gemelo C y el kernel MSL comparan bit a bit.
 *
 * LUT PQ: cada código de 10 bits se convierte una única vez con la EOTF de
 * BT.2100 en doble precisión y se redondea a unidades de 0,1 cd/m²
 * (uint32, máximo 100000). Todos los píxeles usan la misma LUT, por lo que
 * la conversión es exacta y reproducible en GPU.
 */
#include "hdr10plus.h"

#include <math.h>
#include <string.h>

const uint8_t H10P_DIST_9[9]  = {1, 5, 10, 25, 50, 75, 90, 95, 99};
const uint8_t H10P_DIST_10[10] = {1, 5, 10, 25, 50, 75, 90, 95, 98, 99};

int h10p_ctx_init(h10p_ctx *ctx, int width, int height)
{
    if (!ctx || width <= 0 || height <= 0)
        return -1;
    ctx->width = width;
    ctx->height = height;
    /* EOTF PQ de ITU-R BT.2100 Tabla 5. E es la señal normalizada [0,1]
     * (código/1023); la salida es cd/m². L = 10000 * ((E^(1/m2) - c1) /
     * (c2 - c3*E^(1/m2)))^(1/m1). */
    const double m1 = 2610.0 / 16384.0;
    const double m2 = 2523.0 / 32.0;
    const double c1 = 3424.0 / 4096.0;
    const double c2 = 2413.0 / 128.0;
    const double c3 = 2392.0 / 128.0;
    for (int c = 0; c < H10P_LUT_SIZE; c++) {
        double E = (double)c / 1023.0;
        double Ep = pow(E, 1.0 / m2);
        double num = Ep - c1;
        double den = c2 - c3 * Ep;
        double Y = 0.0;
        if (num > 0.0 && den > 0.0)
            Y = pow(num / den, 1.0 / m1);
        double nits = 10000.0 * Y;             /* cd/m² absolutos */
        if (nits > 10000.0) nits = 10000.0;
        ctx->pq_to_tenths[c] = (uint32_t)(nits * 10.0 + 0.5); /* 0..100000 */
    }
    return 0;
}

uint32_t h10p_bright_threshold(uint32_t target_tenths)
{
    /* Supuesto documentado: 10 % de la luminancia de referencia. Con
     * perfil B usamos el target; si no hay target, 10 % del pico PQ
     * (1000 cd/m² = 10000 unidades). */
    if (target_tenths > 0)
        return target_tenths / 10;
    return 10000u; /* 1000 cd/m² */
}

void h10p_analyze_frame_scalar(const h10p_ctx *ctx, const uint16_t *g,
                               const uint16_t *b, const uint16_t *r,
                               uint32_t bright_threshold, h10p_accum *acc)
{
    const int w = ctx->width, h = ctx->height;
    memset(acc, 0, sizeof(*acc));
    uint32_t maxc[3] = {0, 0, 0};
    for (int y = 0; y < h; y++) {
        const uint16_t *pg = g + (size_t)y * w;
        const uint16_t *pb = b + (size_t)y * w;
        const uint16_t *pr = r + (size_t)y * w;
        for (int x = 0; x < w; x++) {
            uint32_t cg = pg[x], cb = pb[x], cr = pr[x];
            uint32_t m = cg > cb ? (cg > cr ? cg : cr) : (cb > cr ? cb : cr);
            uint32_t vm = ctx->pq_to_tenths[m];
            acc->hist[m]++;
            acc->sum_tenths += vm;
            if (vm > bright_threshold)
                acc->nbright++;
            if (cg > maxc[0]) maxc[0] = cg;
            if (cb > maxc[1]) maxc[1] = cb;
            if (cr > maxc[2]) maxc[2] = cr;
        }
    }
    acc->npix = (uint64_t)w * h;
    for (int i = 0; i < 3; i++)
        acc->maxscl_code[i] = maxc[i];
}

/*
 * Gemelo del kernel MSL (metal/maxrgb_hist.metal). El kernel corre un
 * threadgroup por tile de 64x64 con 256 threads (16x16, cada thread 4x4
 * píxeles). Aquí recorremos los píxeles en el mismo orden del gemelo:
 * por thread, luego por lane dentro del threadgroup. Como todas las
 * reducciones del kernel son enteras y conmutativas (atomic_add /
 * atomic_max sobre enteros), el resultado no depende del orden real de
 * los threads, y este bucle secuencial da el mismo resultado que Metal.
 */
#define TILE_W 64
#define TILE_H 64
#define TG_X 16
#define TG_Y 16
#define PIX_PER_THREAD_X (TILE_W / TG_X)  /* 4 */
#define PIX_PER_THREAD_Y (TILE_H / TG_Y)  /* 4 */

void h10p_analyze_frame_tile(const h10p_ctx *ctx, const uint16_t *g,
                             const uint16_t *b, const uint16_t *r,
                             uint32_t bright_threshold, h10p_accum *acc)
{
    const int w = ctx->width, h = ctx->height;
    memset(acc, 0, sizeof(*acc));
    uint32_t maxc[3] = {0, 0, 0};

    for (int ty = 0; ty < h; ty += TILE_H) {
        for (int tx = 0; tx < w; tx += TILE_W) {
            /* threadgroup: 16x16 threads, cada uno 4x4 píxeles */
            for (int thy = 0; thy < TG_Y; thy++) {
                for (int thx = 0; thx < TG_X; thx++) {
                    for (int py = 0; py < PIX_PER_THREAD_Y; py++) {
                        for (int px = 0; px < PIX_PER_THREAD_X; px++) {
                            int y = ty + thy * PIX_PER_THREAD_Y + py;
                            int x = tx + thx * PIX_PER_THREAD_X + px;
                            if (x >= w || y >= h)
                                continue;   /* borde: el kernel también salta */
                            uint32_t cg = g[(size_t)y * w + x];
                            uint32_t cb = b[(size_t)y * w + x];
                            uint32_t cr = r[(size_t)y * w + x];
                            uint32_t m = cg > cb ? (cg > cr ? cg : cr)
                                                : (cb > cr ? cb : cr);
                            uint32_t vm = ctx->pq_to_tenths[m];
                            acc->hist[m]++;
                            acc->sum_tenths += vm;
                            if (vm > bright_threshold)
                                acc->nbright++;
                            if (cg > maxc[0]) maxc[0] = cg;
                            if (cb > maxc[1]) maxc[1] = cb;
                            if (cr > maxc[2]) maxc[2] = cr;
                        }
                    }
                }
            }
        }
    }
    acc->npix = (uint64_t)w * h;
    for (int i = 0; i < 3; i++)
        acc->maxscl_code[i] = maxc[i];
}

void h10p_meta_from_accum(const h10p_ctx *ctx, const h10p_accum *acc,
                          uint32_t bright_threshold, h10p_frame_meta *m)
{
    memset(m, 0, sizeof(*m));
    (void)ctx;
    m->targeted_system_display_maximum_luminance = 0; /* perfil A */
    for (int i = 0; i < 3; i++) {
        int c = (int)acc->maxscl_code[i];
        if (c < 0) c = 0;
        if (c > 1023) c = 1023;
        m->maxscl[i] = ctx->pq_to_tenths[c];
    }
    if (acc->npix)
        m->average_maxrgb =
            (uint32_t)((acc->sum_tenths + acc->npix / 2) / acc->npix);
    m->num_percentiles = 9;
    for (int i = 0; i < 9; i++) {
        /* k = techo(p/100 * N), mínimo 1; el percentil es el código más
         * chico cuyo acumulado llega a k (convención documentada). */
        uint64_t k = ((uint64_t)H10P_DIST_9[i] * acc->npix + 99) / 100;
        if (k < 1) k = 1;
        uint64_t cum = 0;
        int code = H10P_LUT_SIZE - 1;
        for (int c = 0; c < H10P_LUT_SIZE; c++) {
            cum += acc->hist[c];
            if (cum >= k) { code = c; break; }
        }
        m->percentile_pct[i] = H10P_DIST_9[i];
        m->percentile_val[i] = ctx->pq_to_tenths[code];
    }
    if (acc->npix) {
        /* fracción redondeada a 1/1023; x265 siempre escribe 0 (limitación
         * documentada de metadataFromJson.cpp), nuestro SEI sí la escribe. */
        uint64_t f = (acc->nbright * 1023 + acc->npix / 2) / acc->npix;
        m->fraction_bright_pixels = (uint16_t)(f > 1023 ? 1023 : f);
    }
    (void)bright_threshold;
}

void h10p_build_tone_mapping(const h10p_frame_meta *stats,
                             uint32_t target_tenths, h10p_frame_meta *out)
{
    *out = *stats;
    out->targeted_system_display_maximum_luminance = target_tenths;
    out->tone_mapping_flag = 1;

    /* Heurística propia (documentada): rodilla fija en 0,75 del mastering;
     * el tramo [kx,1] comprime con una potencia p tal que el pico de la
     * señal caiga en el target. Todo normalizado al mastering (100000).
     * Cuando no hace falta comprimir (el pico no supera al target, o no
     * llega a la rodilla) se escribe la curva identidad (rodilla en 0 y
     * anclas sobre la diagonal): el frame sigue siendo del perfil B, que
     * es lo que espera el JSON de hdr10plus_tool (una sola entrada por
     * archivo; generate_json no acepta perfiles mezclados). */
    const double MASTER = 100000.0;
    double M = 0.0;
    for (int i = 0; i < 3; i++)
        if (stats->maxscl[i] > M) M = stats->maxscl[i];
    double T = (double)target_tenths;
    double kx = 0.75, ky = 0.75;
    out->knee_point_x = (uint16_t)(kx * 4095.0 + 0.5);
    out->knee_point_y = (uint16_t)(ky * 4095.0 + 0.5);
    out->num_bezier_curve_anchors = 0;
    if (M <= 0.0 || T <= 0.0) {
        out->tone_mapping_flag = 0;
        out->targeted_system_display_maximum_luminance = 0;
        return;
    }
    double xn = M / MASTER;        /* pico señal normalizado */
    double yn = T / MASTER;
    double p = 1.0;                /* la identidad por defecto */
    if (M > T && xn > kx) {
        /* ky + (1-ky) * u^p = yn  =>  p = log((yn-ky)/(1-ky)) / log(u) */
        double u = (xn - kx) / (1.0 - kx);
        p = log((yn - ky) / (1.0 - ky)) / log(u);
        if (!(p >= 0.5)) p = 0.5;
        if (p > 4.0) p = 4.0;
    }
    out->num_bezier_curve_anchors = 9;
    for (int i = 1; i <= 9; i++) {
        double t = kx + (1.0 - kx) * ((double)i / 10.0);
        double v = (t - kx) / (1.0 - kx);
        double y = ky + (1.0 - ky) * pow(v, p);
        if (y > 1.0) y = 1.0;
        if (y < 0.0) y = 0.0;
        out->bezier_curve_anchors[i - 1] = (uint16_t)(y * 1023.0 + 0.5);
    }
}

double h10p_hist_distance(const uint64_t *a, const uint64_t *b)
{
    uint64_t sa = 0, sb = 0, d = 0;
    for (int i = 0; i < H10P_LUT_SIZE; i++) {
        uint64_t x = a[i], y = b[i];
        d += x > y ? x - y : y - x;
        sa += x;
        sb += y;
    }
    if (!sa || !sb)
        return 1.0;
    return (double)d / (double)(sa + sb);
}
