/*
 * mctf_gemelo.c — gemelo C de los kernels MSL de metal/mctf.metal.
 *
 * El kernel mctf_search corre UN THREAD POR BLOQUE de 16x16: cada thread
 * hace el mismo barrido serial del rango de búsqueda con los mismos
 * criterios (primer mejor gana). El kernel mctf_blend corre un thread por
 * bloque y mezcla contra la referencia compensada. Este archivo repite
 * esas dos funciones con las mismas operaciones enteras en el mismo
 * orden, y la mediana de ruido (kernel mctf_noise: sumas enteras
 * conmutativas) igual. El resultado es idéntico al de la referencia
 * escalar (mctf.c) — tests/test_gemelo.c lo verifica byte a byte.
 */
#include "mctf.h"
#include "mctf_gemelo.h"

#include <stdlib.h>
#include <string.h>

/* gemelo del kernel mctf_search: el trabajo de UN bloque. */
void mctf_search_block(const mctf_ctx *ctx, const uint8_t *cur,
                       const uint8_t *refs[2], int nrefs, int R,
                       int bx, int by, int bw,
                       int8_t *mvx, int8_t *mvy, uint8_t *refsel,
                       uint32_t *sads, uint32_t *hist)
{
    const int W = ctx->width, H = ctx->height;
    const int x = bx * MCTF_BLOCK, yy = by * MCTF_BLOCK;
    uint32_t best = UINT32_MAX;
    int bdx = 0, bdy = 0, bref = 0;
    for (int r = 0; r < nrefs; r++) {
        const uint8_t *ref = refs[r];
        const uint32_t scale = r == 0 ? 1u : 2u;
        for (int dy = -R; dy <= R; dy++) {
            for (int dx = -R; dx <= R; dx++) {
                int rx = x + dx, ry = yy + dy;
                if (rx < 0 || ry < 0 || rx + MCTF_BLOCK > W ||
                    ry + MCTF_BLOCK > H)
                    continue;
                uint32_t sad = 0;
                for (int j = 0; j < MCTF_BLOCK; j++) {
                    const uint8_t *pa = cur + (size_t)(yy + j) * W + x;
                    const uint8_t *pb = ref + (size_t)(ry + j) * W + rx;
                    for (int i = 0; i < MCTF_BLOCK; i++) {
                        int d = (int)pa[i] - (int)pb[i];
                        sad += d < 0 ? -d : d;
                    }
                }
                uint32_t ss = sad / scale;
                if (ss < best) { best = ss; bdx = dx; bdy = dy; bref = r; }
            }
        }
    }
    const size_t ix = (size_t)by * bw + bx;
    mvx[ix] = (int8_t)bdx;
    mvy[ix] = (int8_t)bdy;
    refsel[ix] = (uint8_t)bref;
    sads[ix] = best;
    if (hist && best <= 256u * MCTF_BLOCK * MCTF_BLOCK)
        hist[best]++;          /* kernel: atomic_add, conmutativo */
}

/* gemelo del kernel mctf_blend: la mezcla de UN bloque de luma y el par
 * de chroma que lo sigue (8x8). */
void mctf_blend_block(const mctf_ctx *ctx, const uint8_t *cur_y,
                      const uint8_t *cur_u, const uint8_t *cur_v,
                      const uint8_t *refy[2], const uint8_t *refu[2],
                      const uint8_t *refv[2],
                      int bx, int by, int bw, uint32_t thr,
                      const int8_t *mvx, const int8_t *mvy,
                      const uint8_t *refsel, const uint32_t *sads,
                      uint8_t *yo, uint8_t *uo, uint8_t *vo)
{
    const int W = ctx->width, H = ctx->height;
    const int CW = W / 2, CH = H / 2;
    const uint16_t *wtab = ctx->wtab_luma;
    const uint16_t *wtabc = ctx->sigma_chroma > 0 ? ctx->wtab_chroma
                                                  : ctx->wtab_luma;
    const size_t ix = (size_t)by * bw + bx;
    if (sads[ix] > thr)
        return;                     /* kernel: el thread no escribe nada */
    const int bdx = mvx[ix], bdy = mvy[ix], r = refsel[ix];
    const int x = bx * MCTF_BLOCK, yy = by * MCTF_BLOCK;
    const int rx = x + bdx, ry = yy + bdy;
    for (int j = 0; j < MCTF_BLOCK; j++) {
        uint8_t *dst = yo + (size_t)(yy + j) * W + x;
        const uint8_t *src = cur_y + (size_t)(yy + j) * W + x;
        const uint8_t *rf = refy[r] + (size_t)(ry + j) * W + rx;
        for (int i = 0; i < MCTF_BLOCK; i++) {
            int d = (int)src[i] - (int)rf[i];
            uint16_t w = wtab[d < 0 ? -d : d];
            if (r == 1) w >>= 1;
            dst[i] = (uint8_t)(((1024 - w) * src[i] + w * rf[i] + 512) >> 10);
        }
    }
    const int cdx = bdx / 2, cdy = bdy / 2;
    const int cx = bx * MCTF_CHROMA_BLOCK, cy = by * MCTF_CHROMA_BLOCK;
    const int crx = cx + cdx, cry = cy + cdy;
    if (crx < 0 || cry < 0 || crx + MCTF_CHROMA_BLOCK > CW ||
        cry + MCTF_CHROMA_BLOCK > CH)
        return;
    for (int j = 0; j < MCTF_CHROMA_BLOCK; j++) {
        uint8_t *du = uo + (size_t)(cy + j) * CW + cx;
        uint8_t *dv = vo + (size_t)(cy + j) * CW + cx;
        const uint8_t *su = cur_u + (size_t)(cy + j) * CW + cx;
        const uint8_t *sv = cur_v + (size_t)(cy + j) * CW + cx;
        const uint8_t *cu = refu[r] + (size_t)(cry + j) * CW + crx;
        const uint8_t *cv = refv[r] + (size_t)(cry + j) * CW + crx;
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

/* La pasada completa, como el host la dispara en Metal: search (un
 * threadgroup por bloque), noise (un thread por bloque, histograma
 * atómico), blend (un thread por bloque). El orden de los threads no
 * altera nada: todas las escrituras son por bloque independiente o sumas
 * enteras conmutativas. */
void mctf_run_gemelo(mctf_ctx *ctx,
                     const uint8_t *y, const uint8_t *u, const uint8_t *v,
                     uint8_t *yo, uint8_t *uo, uint8_t *vo)
{
    const int W = ctx->width, H = ctx->height;
    const int CW = W / 2, CH = H / 2;
    const int bw = W / MCTF_BLOCK, bh = H / MCTF_BLOCK;
    const int R = ctx->range;
    const int nrefs = (int)ctx->frame_count >= ctx->refs ? ctx->refs
                                                         : (int)ctx->frame_count;
    memcpy(yo, y, (size_t)W * H);
    memcpy(uo, u, (size_t)CW * CH);
    memcpy(vo, v, (size_t)CW * CH);
    if (nrefs == 0) {
    } else {
        const int sigma_eff = ctx->sigma_luma > 0 ? ctx->sigma_luma
                         : (ctx->noise_est < 1 ? 1 : ctx->noise_est > 64 ? 64
                          : ctx->noise_est);
        const uint32_t thr = (uint32_t)MCTF_BLOCK * MCTF_BLOCK * 3u *
                             (uint32_t)sigma_eff;
        const uint8_t *refy[2] = { ctx->prev_y[0], ctx->prev_y[1] };
        const uint8_t *refu[2] = { ctx->prev_u[0], ctx->prev_u[1] };
        const uint8_t *refv[2] = { ctx->prev_v[0], ctx->prev_v[1] };

        int8_t *mvx = malloc((size_t)bw * bh);
        int8_t *mvy = malloc((size_t)bw * bh);
        uint8_t *refsel = malloc((size_t)bw * bh);
        uint32_t *sads = malloc(sizeof(uint32_t) * (size_t)bw * bh);
        uint32_t *hist = calloc(256u * MCTF_BLOCK * MCTF_BLOCK + 1, 4);

        /* OpenMP solo reparte bloques entre hilos: el resultado no cambia
         * (cada bloque escribe solo lo suyo; el histograma queda para
         * después, en mctf_run_gemelo, para conservar el orden del kernel
         * con atómicos: sumas enteras conmutativas). */
        #pragma omp parallel for collapse(2) schedule(dynamic, 16)
        for (int by = 0; by < bh; by++)
            for (int bx = 0; bx < bw; bx++)
                mctf_search_block(ctx, y, refy, nrefs, R, bx, by, bw,
                                 mvx, mvy, refsel, sads, NULL);
        /* el histograma de SADs, después del search (el kernel lo llena
         * con atomic_add: mismas sumas enteras, mismo resultado) */
        for (int i = 0; i < bw * bh; i++)
            if (sads[i] <= 256u * MCTF_BLOCK * MCTF_BLOCK)
                hist[sads[i]]++;

        for (int by = 0; y && by < bh; by++)     /* (y solo para el estilo del for) */
            for (int bx = 0; bx < bw; bx++)
                mctf_blend_block(ctx, y, u, v, refy, refu, refv,
                                 bx, by, bw, thr, mvx, mvy, refsel, sads,
                                 yo, uo, vo);
        (void)CH;
        /* bordes sin bloque: copiar (los kernels no los tocan) */
        if (W % MCTF_BLOCK || H % MCTF_BLOCK) {
            for (int j = 0; j < H; j++) {
                const int x0 = j < bh * MCTF_BLOCK ? bw * MCTF_BLOCK : 0;
                if (x0 >= W) continue;
                memcpy(yo + (size_t)j * W + x0, y + (size_t)j * W + x0,
                       (size_t)(W - x0));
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
        /* mediana por conteo: igual que el kernel mctf_noise + el host */
        uint32_t total = 0, half = (uint32_t)bw * bh / 2, med = 0;
        for (uint32_t s = 0; s <= 256u * MCTF_BLOCK * MCTF_BLOCK; s++) {
            total += hist[s];
            if (total > half) { med = s; break; }
        }
        ctx->noise_est = (int)(med / (MCTF_BLOCK * MCTF_BLOCK));
        if (ctx->noise_est < 0) ctx->noise_est = 0;
        if (ctx->noise_est > 255) ctx->noise_est = 255;
        free(mvx); free(mvy); free(refsel); free(sads); free(hist);
    }
    /* guardar el ORIGINAL como referencia nueva, como la referencia */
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
