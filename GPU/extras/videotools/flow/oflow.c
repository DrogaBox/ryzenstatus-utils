/* oflow.c — flujo óptico DIS-simplificado (trabajo C, versión reducida
 * por el límite de la corrida; ver INFORME.md trabajo C). Todo entero
 * en Q8 (1/256 px). El núcleo por parche (SAD entero, barrido raster,
 * primer mejor gana) es el que llevaría el kernel MSL. */
#include "oflow.h"
#include <stdlib.h>
#include <string.h>

void of_rgb_to_luma(const uint8_t *rgb, int w, int h, uint8_t *lum)
{
    for (size_t i = 0; i < (size_t)w * h; i++) {
        int y = (77 * rgb[3*i] + 150 * rgb[3*i+1] + 29 * rgb[3*i+2]) >> 8;
        lum[i] = (uint8_t)(y > 255 ? 255 : y);
    }
}

void of_match_patch(oflow_ctx *ctx, int level, const uint8_t *cur,
                    const uint8_t *ref, int lx, int ly, int lw, int lh,
                    int range, int px, int py, int *pfx, int *pfy,
                    uint32_t *psad)
{
    int cx = lx * OF_PAT, cy = ly * OF_PAT;
    int bestx = 0, besty = 0;
    uint32_t best = UINT32_MAX;
    for (int dy = -range; dy <= range; dy++)
        for (int dx = -range; dx <= range; dx++) {
            int rx = cx + dx, ry = cy + dy;
            if (rx < 0 || ry < 0 || rx + OF_PAT > lw || ry + OF_PAT > lh)
                continue;
            uint32_t sad = 0;
            for (int j = 0; j < OF_PAT; j++) {
                const uint8_t *a = cur + (size_t)(cy + j) * lw + cx;
                const uint8_t *b = ref + (size_t)(ry + j) * lw + rx;
                for (int i = 0; i < OF_PAT; i++) {
                    int d = (int)a[i] - (int)b[i];
                    sad += d < 0 ? -d : d;
                }
            }
            if (sad < best) { best = sad; bestx = dx; besty = dy; }
        }
    if (best == UINT32_MAX) { best = 0; bestx = 0; besty = 0; }
    *pfx = bestx * 256; *pfy = besty * 256; *psad = best;
    (void)ctx; (void)level; (void)px; (void)py;
}

void of_smooth_pixel(const int32_t *fx_in, const int32_t *fy_in,
                     const uint32_t *sad, int x, int y, int w, int h,
                     int32_t *fx_out, int32_t *fy_out)
{
    int64_t swx = 0, swy = 0, sw = 0;
    for (int j = -2; j <= 2; j++) {
        int yy = y + j;
        if (yy < 0 || yy >= h) continue;
        for (int i = -2; i <= 2; i++) {
            int xx = x + i;
            if (xx < 0 || xx >= w) continue;
            size_t k = (size_t)yy * w + xx;
            int64_t wg = ((int64_t)1048576) / ((int64_t)sad[k] + 256);
            swx += wg * fx_in[k]; swy += wg * fy_in[k]; sw += wg;
        }
    }
    if (sw == 0) sw = 1;
    fx_out[(size_t)y * w + x] = (int32_t)((swx + sw / 2) / sw);
    fy_out[(size_t)y * w + x] = (int32_t)((swy + sw / 2) / sw);
}

static void compute_dir(oflow_ctx *ctx, int dir)
{
    const uint8_t *cur = ctx->lum[dir], *ref = ctx->lum[1 - dir];
    int w = ctx->w, h = ctx->h;
    int pw = w / OF_PAT, ph = h / OF_PAT;
    int32_t *fx = ctx->fx[dir], *fy = ctx->fy[dir];
    int32_t *nfx = malloc(sizeof(int32_t) * (size_t)w * h);
    int32_t *nfy = malloc(sizeof(int32_t) * (size_t)w * h);
    for (int pyi = 0; pyi < ph; pyi++)
        for (int pxi = 0; pxi < pw; pxi++) {
            int vx, vy; uint32_t s;
            of_match_patch(NULL, 0, cur, ref, pxi, pyi, w, h, OF_COARSE_RANGE,
                           0, 0, &vx, &vy, &s);
            for (int j = 0; j < OF_PAT; j++)
                for (int i = 0; i < OF_PAT; i++) {
                    size_t k = (size_t)(pyi * OF_PAT + j) * w + pxi * OF_PAT + i;
                    nfx[k] = vx; nfy[k] = vy; ctx->sad[k] = s;
                }
        }
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++)
            if (x >= pw * OF_PAT || y >= ph * OF_PAT) {
                size_t k = (size_t)y * w + x;
                nfx[k] = 0; nfy[k] = 0; ctx->sad[k] = 1 << 20;
            }
    int32_t *sx = malloc(sizeof(int32_t) * (size_t)w * h);
    int32_t *sy = malloc(sizeof(int32_t) * (size_t)w * h);
    for (int pass = 0; pass < OF_SMOOTH_PASSES; pass++) {
        #pragma omp parallel for collapse(2) schedule(static)
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
                of_smooth_pixel(nfx, nfy, ctx->sad, x, y, w, h, sx, sy);
        memcpy(nfx, sx, sizeof(int32_t) * (size_t)w * h);
        memcpy(nfy, sy, sizeof(int32_t) * (size_t)w * h);
    }
    memcpy(fx, nfx, sizeof(int32_t) * (size_t)w * h);
    memcpy(fy, nfy, sizeof(int32_t) * (size_t)w * h);
    free(nfx); free(nfy); free(sx); free(sy);
}

oflow_ctx *of_init(const uint8_t *rgb0, const uint8_t *rgb1, int w, int h)
{
    oflow_ctx *ctx = calloc(1, sizeof *ctx);
    ctx->w = w; ctx->h = h;
    ctx->lum[0] = malloc((size_t)w * h); ctx->lum[1] = malloc((size_t)w * h);
    of_rgb_to_luma(rgb0, w, h, ctx->lum[0]);
    of_rgb_to_luma(rgb1, w, h, ctx->lum[1]);
    ctx->fx[0] = calloc((size_t)w * h, 4); ctx->fy[0] = calloc((size_t)w * h, 4);
    ctx->fx[1] = calloc((size_t)w * h, 4); ctx->fy[1] = calloc((size_t)w * h, 4);
    ctx->sad = calloc((size_t)w * h, 4);
    return ctx;
}

void of_free(oflow_ctx *ctx)
{
    if (!ctx) return;
    for (int i = 0; i < 2; i++) { free(ctx->lum[i]); free(ctx->fx[i]); free(ctx->fy[i]); }
    free(ctx->sad);
    free(ctx);
}

void of_compute(oflow_ctx *ctx) { compute_dir(ctx, 0); compute_dir(ctx, 1); }

void of_warp_pixel(const uint8_t *img, const int32_t *fx, const int32_t *fy,
                   int x, int y, int w, int h, int phase, int backward,
                   uint8_t *out, uint8_t *mask)
{
    int64_t ffx = fx[(size_t)y * w + x], ffy = fy[(size_t)y * w + x];
    int sx, sy;
    if (backward) {
        sx = x - (int)((ffx * phase) >> OF_Q);
        sy = y - (int)((ffy * phase) >> OF_Q);
    } else {
        sx = x + (int)((ffx * phase) >> OF_Q);
        sy = y + (int)((ffy * phase) >> OF_Q);
    }
    if (sx < 0 || sy < 0 || sx >= w || sy >= h) { *mask = 0; *out = 0; return; }
    *out = img[(size_t)sy * w + sx];
    *mask = 1;
}

/* Interpola el frame en fase t (Q8; 128 = mitad): mezcla de los dos
 * warps con pesos por fase; el color del warp dominante (versión
 * simplificada, documentada en el INFORME). */
void of_interpolate(const oflow_ctx *ctx, int t_q8, uint8_t *rgb_out)
{
    const int w = ctx->w, h = ctx->h;
    #pragma omp parallel for collapse(2) schedule(static)
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            size_t k = (size_t)y * w + x;
            uint8_t la, ma, lb, mb;
            of_warp_pixel(ctx->lum[0], ctx->fx[1], ctx->fy[1], x, y, w, h, t_q8, 1, &la, &ma);
            of_warp_pixel(ctx->lum[1], ctx->fx[0], ctx->fy[0], x, y, w, h, 256 - t_q8, 0, &lb, &mb);
            int l = (ma && mb) ? ((la * (256 - t_q8) + lb * t_q8 + 128) >> 8)
                    : ma ? la : mb ? lb : (int)ctx->lum[0][k];
            rgb_out[3*k]   = (uint8_t)(l > 255 ? 255 : l);
            rgb_out[3*k+1] = ma ? ctx->lum[1][k] : ctx->lum[0][k];
            rgb_out[3*k+2] = mb ? ctx->lum[1][k] : ctx->lum[0][k];
        }
}
