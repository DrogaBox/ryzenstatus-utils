/*
 * mctf.c — referencia escalar del filtro temporal compensado por
 * movimiento (trabajo B). Ver mctf.h para el diseño y las fuentes.
 *
 * Estructura por frame (idéntica a la que corren los kernels MSL y su
 * gemelo; todos los pasos en enteros):
 *
 *  1. ME por bloque de 16x16 luma: SAD full-pel contra cada frame
 *     anterior disponible (1 o 2), barrido del rango en orden de raster
 *     (el primer mejor gana los empates: determinista). Se elige la
 *     referencia con menor SAD escalado por distancia (el ref anterior-2
 *     cuenta su SAD a la mitad, como los refStrengths de x265).
 *  2. Umbral por bloque (SVT-AV1): SAD* > THR => el bloque no se mezcla
 *     (movimiento no explicable: corte de escena, zona tapada).
 *  3. Mezcla bilateral por píxel (x265): el peso de la referencia
 *     compensada sale de una LUT Q10 sobre |cur - ref|, dividido por 2 si
 *     la referencia elegida es la más lejana.
 *  4. Chroma: el mismo MV (÷2, 420), bloques de 8x8, misma decisión del
 *     bloque de luma.
 *
 * La estimación de ruido (mediana de los SAD mínimos de los bloques,
 * contando por histograma) alimenta el umbral del frame siguiente.
 */
#include "mctf.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

static void build_wtab(uint16_t *tab, int sigma)
{
    /* peso Q10 = 1024 * exp(-d²/(2σ²)); σ <= 0 => peso 0 (sin mezcla) */
    for (int d = 0; d < 256; d++) {
        double w = 0.0;
        if (sigma > 0)
            w = exp(-(double)d * d / (2.0 * sigma * sigma));
        int q = (int)(w * 1024.0 + 0.5);
        if (q > 1024) q = 1024;
        tab[d] = (uint16_t)q;
    }
}

mctf_ctx *mctf_init(int width, int height, int range, int refs,
                    int sigma_luma, int sigma_chroma)
{
    if (width < MCTF_BLOCK || height < MCTF_BLOCK ||
        range < 0 || range > MCTF_MAX_RANGE || refs < 1 || refs > 2 ||
        width % 2 || height % 2)
        return NULL;
    mctf_ctx *ctx = calloc(1, sizeof *ctx);
    if (!ctx) return NULL;
    ctx->width = width; ctx->height = height;
    ctx->range = range; ctx->refs = refs;
    ctx->sigma_luma = sigma_luma; ctx->sigma_chroma = sigma_chroma;
    ctx->noise_est = 0;
    size_t py = (size_t)width * height, pc = py / 4;
    for (int i = 0; i < 2; i++) {
        ctx->prev_y[i] = malloc(py);
        ctx->prev_u[i] = malloc(pc);
        ctx->prev_v[i] = malloc(pc);
        if (!ctx->prev_y[i] || !ctx->prev_u[i] || !ctx->prev_v[i]) {
            mctf_free(ctx);
            return NULL;
        }
    }
    build_wtab(ctx->wtab_luma, sigma_luma);
    build_wtab(ctx->wtab_chroma, sigma_chroma);
    return ctx;
}

void mctf_free(mctf_ctx *ctx)
{
    if (!ctx) return;
    for (int i = 0; i < 2; i++)
        free(ctx->prev_y[i]), free(ctx->prev_u[i]), free(ctx->prev_v[i]);
    free(ctx);
}

/* SAD de un bloque bx*by en (x,y) contra (x+dx,y+dy); UINT32_MAX si el
 * bloque compensado no cabe en el frame. */
static uint32_t block_sad(const uint8_t *a, int astride,
                          const uint8_t *b, int bstride,
                          int x, int y, int dx, int dy,
                          int bx, int by, int W, int H)
{
    int rx = x + dx, ry = y + dy;
    if (rx < 0 || ry < 0 || rx + bx > W || ry + by > H)
        return UINT32_MAX;
    uint32_t sad = 0;
    for (int j = 0; j < by; j++) {
        const uint8_t *pa = a + (size_t)(y + j) * astride + x;
        const uint8_t *pb = b + (size_t)(ry + j) * bstride + rx;
        for (int i = 0; i < bx; i++) {
            int d = (int)pa[i] - (int)pb[i];
            sad += d < 0 ? -d : d;
        }
    }
    return sad;
}

static int clampi(int v, int lo, int hi)
{
    return v < lo ? lo : v > hi ? hi : v;
}

void mctf_filter(mctf_ctx *ctx,
                 const uint8_t *y, const uint8_t *u, const uint8_t *v,
                 uint8_t *yo, uint8_t *uo, uint8_t *vo)
{
    const int W = ctx->width, H = ctx->height;
    const int CW = W / 2, CH = H / 2;
    const int bw = W / MCTF_BLOCK, bh = H / MCTF_BLOCK;
    const int R = ctx->range;
    const int nrefs = (int)ctx->frame_count >= ctx->refs ? ctx->refs
                                                         : (int)ctx->frame_count;

    /* Los bloques sin mezclar (movimiento no explicable o borde no
     * múltiplo de 16) conservan el píxel actual, no el del cuadro anterior
     * que quedara en el buffer de salida. */
    memcpy(yo, y, (size_t)W * H);
    memcpy(uo, u, (size_t)CW * CH);
    memcpy(vo, v, (size_t)CW * CH);
    if (nrefs == 0)                      /* primer frame: sin cambio */
        goto save;

    {
        const int sigma_eff = ctx->sigma_luma > 0 ? ctx->sigma_luma
                                                  : clampi(ctx->noise_est, 1, 64);
        /* SVT-AV1: umbral de SAD ~ 3·σ por píxel del bloque */
        const uint32_t thr = (uint32_t)MCTF_BLOCK * MCTF_BLOCK * 3u *
                             (uint32_t)sigma_eff;
        const uint16_t *wtab = ctx->wtab_luma;
        const uint16_t *wtabc = ctx->sigma_chroma > 0 ? ctx->wtab_chroma
                                                     : ctx->wtab_luma;
        /* SAD de cada bloque (para el umbral del chroma y la mediana de
         * ruido); MV y ref elegida de cada bloque, en orden de raster */
        uint32_t *sads = malloc(sizeof(uint32_t) * (size_t)bw * bh);
        int8_t   *mvx = malloc(sizeof(int8_t) * (size_t)bw * bh * 2 + 16);
        int8_t   *mvy = mvx + bw * bh;
        uint8_t  *refsel = malloc((size_t)bw * bh);
        /* histograma de SADs para la mediana (SAD máx = 256·255) */
        uint32_t *hist = calloc(256 * MCTF_BLOCK * MCTF_BLOCK + 1, 4);

        for (int by = 0; by < bh; by++) {
            for (int bx = 0; bx < bw; bx++) {
                const int x = bx * MCTF_BLOCK, yy = by * MCTF_BLOCK;
                uint32_t best = UINT32_MAX;
                int bdx = 0, bdy = 0, bref = 0;
                for (int r = 0; r < nrefs; r++) {
                    const uint8_t *ref = ctx->prev_y[r];
                    const uint32_t scale = r == 0 ? 1u : 2u;
                    for (int dy = -R; dy <= R; dy++) {
                        for (int dx = -R; dx <= R; dx++) {
                            uint32_t s = block_sad(y, W, ref, W, x, yy,
                                                   dx, dy, MCTF_BLOCK,
                                                   MCTF_BLOCK, W, H);
                            if (s == UINT32_MAX) continue;
                            uint32_t ss = s / scale;
                            if (ss < best) { best = ss; bdx = dx; bdy = dy; bref = r; }
                        }
                    }
                }
                const size_t ix = (size_t)by * bw + bx;
                sads[ix] = best;
                mvx[ix] = (int8_t)bdx;      /* R <= 64 cabe en int8 */
                mvy[ix] = (int8_t)bdy;
                refsel[ix] = (uint8_t)bref;
                if (best <= 65280)
                    hist[best]++;
                if (best > thr)
                    continue;               /* movimiento no explicable */
                const uint8_t *ref = ctx->prev_y[bref];
                const int rx = x + bdx, ry = yy + bdy;
                const uint16_t *wt = bref == 0 ? wtab : NULL;
                for (int j = 0; j < MCTF_BLOCK; j++) {
                    uint8_t *dst = yo + (size_t)(yy + j) * W + x;
                    const uint8_t *src = y + (size_t)(yy + j) * W + x;
                    const uint8_t *rf = ref + (size_t)(ry + j) * W + rx;
                    for (int i = 0; i < MCTF_BLOCK; i++) {
                        int d = (int)src[i] - (int)rf[i];
                        /* ref lejana: la mitad del peso (x265 refStrengths) */
                        uint16_t w = wt ? wt[d < 0 ? -d : d]
                                        : (uint16_t)(wtab[d < 0 ? -d : d] >> 1);
                        dst[i] = (uint8_t)(((1024 - w) * src[i] + w * rf[i] + 512) >> 10);
                    }
                }
            }
        }

        /* borde derecho/inferior que no forma bloque de 16: sin filtrar */
        if (W % MCTF_BLOCK || H % MCTF_BLOCK) {
            for (int j = 0; j < H; j++) {
                const int x0 = j < bh * MCTF_BLOCK ? bw * MCTF_BLOCK : 0;
                if (x0 >= W) continue;
                memcpy(yo + (size_t)j * W + x0, y + (size_t)j * W + x0,
                       (size_t)(W - x0));
            }
        }

        /* mediana de SADs (conteo): la estimación de ruido del frame */
        {
            uint32_t total = 0, half = (uint32_t)bw * bh / 2;
            uint32_t med = 0;
            for (uint32_t s = 0; s <= 256u * MCTF_BLOCK * MCTF_BLOCK; s++) {
                total += hist[s];
                if (total > half) { med = s; break; }
            }
            ctx->noise_est = clampi((int)(med / (MCTF_BLOCK * MCTF_BLOCK)), 0, 255);
        }

        /* chroma: los mismos MV y la misma decisión (÷2 en 420) */
        for (int by = 0; by < bh; by++) {
            for (int bx = 0; bx < bw; bx++) {
                const size_t ix = (size_t)by * bw + bx;
                if (sads[ix] > thr)
                    continue;
                const int cdx = mvx[ix] / 2, cdy = mvy[ix] / 2;
                const int x = bx * MCTF_CHROMA_BLOCK, yy = by * MCTF_CHROMA_BLOCK;
                const int rx = x + cdx, ry = yy + cdy;
                if (rx < 0 || ry < 0 || rx + MCTF_CHROMA_BLOCK > CW ||
                    ry + MCTF_CHROMA_BLOCK > CH)
                    continue;
                const int r = refsel[ix];
                const uint8_t *ru = ctx->prev_u[r], *rv = ctx->prev_v[r];
                for (int j = 0; j < MCTF_CHROMA_BLOCK; j++) {
                    uint8_t *du = uo + (size_t)(yy + j) * CW + x;
                    uint8_t *dv = vo + (size_t)(yy + j) * CW + x;
                    const uint8_t *su = u + (size_t)(yy + j) * CW + x;
                    const uint8_t *sv = v + (size_t)(yy + j) * CW + x;
                    const uint8_t *cu = ru + (size_t)(ry + j) * CW + rx;
                    const uint8_t *cv = rv + (size_t)(ry + j) * CW + rx;
                    for (int i = 0; i < MCTF_CHROMA_BLOCK; i++) {
                        int d1 = (int)su[i] - (int)cu[i];
                        int d2 = (int)sv[i] - (int)cv[i];
                        uint16_t w1 = wtabc[d1 < 0 ? -d1 : d1];
                        uint16_t w2 = wtabc[d2 < 0 ? -d2 : d2];
                        if (r == 1) { w1 >>= 1; w2 >>= 1; }
                        du[i] = (uint8_t)(((1024 - w1) * su[i] + w1 * cu[i] + 512) >> 10);
                        dv[i] = (uint8_t)(((1024 - w2) * sv[i] + w2 * cv[i] + 512) >> 10);
                    }
                }
            }
        }
        if (CW % MCTF_CHROMA_BLOCK || CH % MCTF_CHROMA_BLOCK) {
            for (int j = 0; j < CH; j++) {
                const int x0 = j < bh * MCTF_CHROMA_BLOCK ? bw * MCTF_CHROMA_BLOCK : 0;
                if (x0 >= CW) continue;
                memcpy(uo + (size_t)j * CW + x0, u + (size_t)j * CW + x0,
                       (size_t)(CW - x0));
                memcpy(vo + (size_t)j * CW + x0, v + (size_t)j * CW + x0,
                       (size_t)(CW - x0));
            }
        }
        free(sads); free(mvx); free(refsel); free(hist);
    }

save:
    /* guardar este frame ORIGINAL como referencia más nueva */
    {
        size_t py = (size_t)W * H, pc = py / 4;
        if (ctx->refs == 2) {
            memcpy(ctx->prev_y[1], ctx->prev_y[0], py);
            memcpy(ctx->prev_u[1], ctx->prev_u[0], pc);
            memcpy(ctx->prev_v[1], ctx->prev_v[0], pc);
        }
        memcpy(ctx->prev_y[0], y, py);
        memcpy(ctx->prev_u[0], u, pc);
        memcpy(ctx->prev_v[0], v, pc);
    }
    ctx->frame_count++;
}
