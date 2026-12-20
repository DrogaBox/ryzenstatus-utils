/*
 * maxrgb_hist.metal — kernel MSL del análisis por frame (histograma de
 * maxRGB) para HDR10+ (ST 2094-40).
 *
 * Gemelo C: src/hdr10plus.c, h10p_analyze_frame_tile(). Recorre los
 * píxeles igual (tile de 64x64, 16x16 threads, 4x4 píxeles por thread,
 * bordes excluidos) y combina los parciales por tile con las mismas
 * operaciones enteras, así el resultado es idéntico.
 *
 * Diseño (determinista, sin carreras):
 *   - un threadgroup por tile de 64x64 píxeles;
 *   - 16x16 threads por threadgroup, cada thread procesa 4x4 píxeles;
 *   - histograma del maxRGB en memoria de threadgroup (uint[1024]);
 *   - máximos por canal, suma de LUT[maxRGB], total de píxeles y
 *     brillantes en variables de threadgroup con atomic_max/atomic_add
 *     (enteras y conmutativas: el orden no cambia el resultado);
 *   - al final, el thread 0 del grupo escribe SU slice del buffer de
 *     parciales por tile (hist, max, sum, npix, nbright). Cada grupo
 *     escribe un slice propio: no hay atómicos de dispositivo ni carreras.
 *   El host combina los parciales por tile en el mismo orden que el
 *   gemelo (suma y máximo enteros: el orden real no altera el resultado).
 *
 * Entrada: tres planos G, B, R de 10 bits en contenedores de 16 bits
 * (equivalente al pix_fmt gbrp10le de ffmpeg). La LUT PQ->0,1 cd/m² va en
 * un buffer constante de 1024 uint (la construye el host una sola vez con
 * la EOTF de BT.2100 en doble precisión).
 *
 * Lanzamiento: grid de (ceil(W/4), ceil(H/4)) threads, grupos de 16x16
 * => un grupo por tile de 64x64. W y H se pasan en el buffer constant.
 */
#include <metal_stdlib>
using namespace metal;

#define H10P_LUT_SIZE 1024
#define TILE_W 64
#define TILE_H 64
#define TG_X 16
#define TG_Y 16
#define PIX_X (TILE_W / TG_X)   /* 4 */
#define PIX_Y (TILE_H / TG_Y)   /* 4 */

kernel void maxrgb_hist(
    const device  uint *g_plane  [[buffer(0)]],
    const device  uint *b_plane  [[buffer(1)]],
    const device  uint *r_plane  [[buffer(2)]],
    constant      uint *pq_lut   [[buffer(3)]], /* 1024 entradas, 0,1 cd/m² */
    constant      uint2 &size     [[buffer(4)]], /* (W, H) reales */
    constant      uint  &bright_threshold [[buffer(5)]],
    device uint *tile_hist   [[buffer(6)]],  /* num_tiles * 1024 */
    device uint *tile_max    [[buffer(7)]],  /* num_tiles * 3 */
    device uint *tile_sum    [[buffer(8)]],  /* num_tiles */
    device uint *tile_npix   [[buffer(9)]],  /* num_tiles */
    device uint *tile_nbright [[buffer(10)]],
    uint2 tid  [[thread_position_in_threadgroup]],
    uint2 gtid [[threadgroup_position_in_grid]],
    uint2 gnc  [[threadgroups_per_grid]])
{
    const uint W = size.x;
    const uint H = size.y;
    /* índice del tile = posición del grupo en la rejilla de tiles */
    const uint tile_index = gtid.y * gnc.x + gtid.x;

    threadgroup atomic_uint tg_hist[H10P_LUT_SIZE];
    threadgroup atomic_uint tg_max[3];
    threadgroup atomic_uint tg_sum;
    threadgroup atomic_uint tg_npix;
    threadgroup atomic_uint tg_nbright;

    uint tindex = tid.y * TG_X + tid.x;
    for (uint i = tindex; i < H10P_LUT_SIZE; i += TG_X * TG_Y)
        atomic_store_explicit(&tg_hist[i], 0u, memory_order_relaxed);
    if (tindex == 0) {
        atomic_store_explicit(&tg_max[0], 0u, memory_order_relaxed);
        atomic_store_explicit(&tg_max[1], 0u, memory_order_relaxed);
        atomic_store_explicit(&tg_max[2], 0u, memory_order_relaxed);
        atomic_store_explicit(&tg_sum, 0u, memory_order_relaxed);
        atomic_store_explicit(&tg_npix, 0u, memory_order_relaxed);
        atomic_store_explicit(&tg_nbright, 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    /* píxel base de este thread dentro del tile */
    uint2 tile_base = gtid * uint2(TILE_W, TILE_H);
    for (uint py = 0; py < PIX_Y; py++) {
        for (uint px = 0; px < PIX_X; px++) {
            uint x = tile_base.x + tid.x * PIX_X + px;
            uint y = tile_base.y + tid.y * PIX_Y + py;
            if (x >= W || y >= H)
                continue;                    /* borde, como el gemelo */
            size_t idx = (size_t)y * W + x;
            uint cg = g_plane[idx], cb = b_plane[idx], cr = r_plane[idx];
            uint m  = max(cg, max(cb, cr));
            uint vm = pq_lut[m];
            atomic_fetch_add_explicit(&tg_hist[m], 1u, memory_order_relaxed);
            atomic_fetch_add_explicit(&tg_sum, vm, memory_order_relaxed);
            atomic_fetch_add_explicit(&tg_npix, 1u, memory_order_relaxed);
            if (vm > bright_threshold)
                atomic_fetch_add_explicit(&tg_nbright, 1u, memory_order_relaxed);
            atomic_fetch_max_explicit(&tg_max[0], cg, memory_order_relaxed);
            atomic_fetch_max_explicit(&tg_max[1], cb, memory_order_relaxed);
            atomic_fetch_max_explicit(&tg_max[2], cr, memory_order_relaxed);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    /* el thread 0 del grupo escribe el slice de este tile */
    if (tindex == 0) {
        device uint *hist_out = tile_hist + (size_t)tile_index * H10P_LUT_SIZE;
        for (uint i = 0; i < H10P_LUT_SIZE; i++)
            hist_out[i] = atomic_load_explicit(&tg_hist[i], memory_order_relaxed);
        tile_max[tile_index * 3 + 0] = atomic_load_explicit(&tg_max[0], memory_order_relaxed);
        tile_max[tile_index * 3 + 1] = atomic_load_explicit(&tg_max[1], memory_order_relaxed);
        tile_max[tile_index * 3 + 2] = atomic_load_explicit(&tg_max[2], memory_order_relaxed);
        tile_sum[tile_index]    = atomic_load_explicit(&tg_sum, memory_order_relaxed);
        tile_npix[tile_index]   = atomic_load_explicit(&tg_npix, memory_order_relaxed);
        tile_nbright[tile_index] = atomic_load_explicit(&tg_nbright, memory_order_relaxed);
    }
}
