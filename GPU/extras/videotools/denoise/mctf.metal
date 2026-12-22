/*
 * mctf.metal — kernels MSL del filtro temporal (trabajo B).
 *
 * Gemelo C: src/mctf_gemelo.c (mctf_search_block, mctf_blend_block).
 * Un thread por bloque de 16x16 en cada kernel; el orden de los threads
 * no altera el resultado (escrituras por bloque propio y sumas enteras
 * conmutativas para el histograma).
 *
 * Lanzamiento (host):
 *   - mctf_search: grid (bw, bh), un thread por bloque.
 *   - mctf_blend:  grid (bw, bh) DESPUÉS de calcular thr con mctf_noise.
 *   - mctf_noise:  un thread por bloque hace atomic_add al histograma;
 *     el host (o un thread de reduction) saca la mediana por conteo.
 */
#include <metal_stdlib>
using namespace metal;

#define BLK 16

kernel void mctf_search(
    const device uint8_t *cur        [[buffer(0)]],   /* frame actual, luma */
    const device uint8_t *ref0       [[buffer(1)]],   /* frame anterior (original) */
    const device uint8_t *ref1       [[buffer(2)]],   /* anterior-2, si hay */
    constant uint2     &size         [[buffer(3)]],   /* (W, H) */
    constant int       &range        [[buffer(4)]],   /* R */
    constant int       &nrefs        [[buffer(5)]],   /* 1 o 2 */
    constant uint      &blocks_w     [[buffer(6)]],
    device int8_t      *mvx          [[buffer(7)]],
    device int8_t      *mvy          [[buffer(8)]],
    device uint8_t     *refsel       [[buffer(9)]],
    device uint        *sads         [[buffer(10)]],
    device atomic_uint *hist         [[buffer(11)]],  /* 65537 contadores */
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= blocks_w) return;                    /* el host lanza bloques_w*bh */
    const uint W = size.x, H = size.y;
    const int bx = (int)gid.x, by = (int)gid.y;
    const int x = bx * BLK, yy = by * BLK;
    const device uint8_t *refs[2] = { ref0, ref1 };

    uint best = 0xFFFFFFFFu;
    int bdx = 0, bdy = 0, bref = 0;
    for (int r = 0; r < nrefs; r++) {
        const device uint8_t *ref = refs[r];
        const uint scale = r == 0 ? 1u : 2u;
        for (int dy = -range; dy <= range; dy++) {
            for (int dx = -range; dx <= range; dx++) {
                int rx = x + dx, ry = yy + dy;
                if (rx < 0 || ry < 0 || rx + BLK > (int)W || ry + BLK > (int)H)
                    continue;
                uint sad = 0;
                for (int j = 0; j < BLK; j++) {
                    const device uint8_t *pa = cur + (size_t)(yy + j) * W + x;
                    const device uint8_t *pb = ref + (size_t)(ry + j) * W + rx;
                    for (int i = 0; i < BLK; i++) {
                        int d = (int)pa[i] - (int)pb[i];
                        sad += (uint)(d < 0 ? -d : d);
                    }
                }
                uint ss = sad / scale;
                if (ss < best) { best = ss; bdx = dx; bdy = dy; bref = r; }
            }
        }
    }
    const size_t ix = (size_t)by * blocks_w + bx;
    mvx[ix] = (int8_t)bdx;
    mvy[ix] = (int8_t)bdy;
    refsel[ix] = (uint8_t)bref;
    sads[ix] = best;
    if (best <= 65535u)
        atomic_fetch_add_explicit(&hist[best], 1u, memory_order_relaxed);
}

kernel void mctf_noise(
    device uint *sads                [[buffer(0)]],
    device atomic_uint *hist        [[buffer(1)]],
    constant uint &nblocks           [[buffer(2)]],
    uint gid [[thread_position_in_grid]])
{
    /* variante: si el search no llevó histograma, lo llena acá */
    if (gid >= nblocks) return;
    uint s = sads[gid];
    if (s <= 65535u)
        atomic_fetch_add_explicit(&hist[s], 1u, memory_order_relaxed);
}

kernel void mctf_blend(
    const device uint8_t *cur_y      [[buffer(0)]],
    const device uint8_t *cur_u      [[buffer(1)]],
    const device uint8_t *cur_v      [[buffer(2)]],
    const device uint8_t *ref0_y     [[buffer(3)]],
    const device uint8_t *ref0_u     [[buffer(4)]],
    const device uint8_t *ref0_v     [[buffer(5)]],
    const device uint8_t *ref1_y     [[buffer(6)]],
    const device uint8_t *ref1_u     [[buffer(7)]],
    const device uint8_t *ref1_v     [[buffer(8)]],
    constant uint2   &size           [[buffer(9)]],
    constant uint    &thr            [[buffer(10)]],
    const device uint16_t *wtab      [[buffer(11)]], /* 256 pesos Q10, luma */
    const device uint16_t *wtabc     [[buffer(12)]], /* 256 pesos Q10, chroma */
    const device int8_t  *mvx        [[buffer(13)]],
    const device int8_t  *mvy        [[buffer(14)]],
    const device uint8_t *refsel     [[buffer(15)]],
    const device uint    *sads       [[buffer(16)]],
    device uint8_t *yo               [[buffer(17)]],
    device uint8_t *uo               [[buffer(18)]],
    device uint8_t *vo               [[buffer(19)]],
    constant uint    &blocks_w       [[buffer(20)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= blocks_w) return;
    const uint W = size.x, H = size.y;
    const uint CW = W / 2, CH = H / 2;
    const int bx = (int)gid.x, by = (int)gid.y;
    const size_t ix = (size_t)by * blocks_w + bx;
    if (sads[ix] > thr)
        return;                    /* movimiento no explicable: no escribir */
    const int bdx = mvx[ix], bdy = mvy[ix], r = refsel[ix];
    const device uint8_t *refy = r ? ref1_y : ref0_y;
    const int x = bx * BLK, yy = by * BLK;
    const int rx = x + bdx, ry = yy + bdy;

    for (int j = 0; j < BLK; j++) {
        device uint8_t *dst = yo + (size_t)(yy + j) * W + x;
        const device uint8_t *src = cur_y + (size_t)(yy + j) * W + x;
        const device uint8_t *rf = refy + (size_t)(ry + j) * W + rx;
        for (int i = 0; i < BLK; i++) {
            int d = (int)src[i] - (int)rf[i];
            uint w = wtab[d < 0 ? -d : d];
            if (r == 1) w >>= 1;
            dst[i] = (uint8_t)(((1024u - w) * src[i] + w * rf[i] + 512u) >> 10);
        }
    }
    /* chroma 8x8 con el mismo MV (÷2, 420) */
    const int cdx = bdx / 2, cdy = bdy / 2;
    const int cx = bx * 8, cy = by * 8;
    const int crx = cx + cdx, cry = cy + cdy;
    if (crx < 0 || cry < 0 || crx + 8 > (int)CW || cry + 8 > (int)CH)
        return;
    const device uint8_t *ru = r ? ref1_u : ref0_u;
    const device uint8_t *rv = r ? ref1_v : ref0_v;
    for (int j = 0; j < 8; j++) {
        device uint8_t *du = uo + (size_t)(cy + j) * CW + cx;
        device uint8_t *dv = vo + (size_t)(cy + j) * CW + cx;
        const device uint8_t *su = cur_u + (size_t)(cy + j) * CW + cx;
        const device uint8_t *sv = cur_v + (size_t)(cy + j) * CW + cx;
        const device uint8_t *cu = ru + (size_t)(cry + j) * CW + crx;
        const device uint8_t *cv = rv + (size_t)(cry + j) * CW + crx;
        for (int i = 0; i < 8; i++) {
            int d1 = (int)su[i] - (int)cu[i];
            int d2 = (int)sv[i] - (int)cv[i];
            uint w1 = wtabc[d1 < 0 ? -d1 : d1];
            uint w2 = wtabc[d2 < 0 ? -d2 : d2];
            if (r == 1) { w1 >>= 1; w2 >>= 1; }
            du[i] = (uint8_t)(((1024u - w1) * su[i] + w1 * cu[i] + 512u) >> 10);
            dv[i] = (uint8_t)(((1024u - w2) * sv[i] + w2 * cv[i] + 512u) >> 10);
        }
    }
}
