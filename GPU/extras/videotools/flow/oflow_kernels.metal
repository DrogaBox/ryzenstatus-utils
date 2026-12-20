// oflow_kernels.metal — Metal twins of the float DIS stages in oflow.c.
// All stage buffers are linear MTLBuffers; only the first (RGB -> luma)
// and last (interpolation) kernels touch IOSurface-backed textures.
#include <metal_stdlib>
using namespace metal;

struct OfParams {
    int w, h, w_ext, h_ext, bsz, psz, pstr, ws, hs;
    int inner, num_iter, iter, dir, pass, parity;
    float t;
};

kernel void zero_float(device float *buf [[buffer(0)]],
                       constant OfParams &P [[buffer(1)]],
                       uint2 gid [[thread_position_in_grid]])
{
    size_t k = (size_t)gid.y * (size_t)P.w + gid.x;
    if ((int)gid.x >= P.w || (int)gid.y >= P.h) return;
    buf[k] = 0.0f;
}

kernel void copy_float(device const float *src [[buffer(0)]],
                       device float *dst [[buffer(1)]],
                       constant OfParams &P [[buffer(2)]],
                       uint2 gid [[thread_position_in_grid]])
{
    size_t k = (size_t)gid.y * (size_t)P.w + gid.x;
    if ((int)gid.x >= P.w || (int)gid.y >= P.h) return;
    dst[k] = src[k];
}

// luma: (77 R + 150 G + 29 B) >> 8, same as of_rgb_to_luma
kernel void rgb_to_luma(texture2d<float, access::read> rgb [[texture(0)]],
                        device uchar *lum [[buffer(0)]],
                        constant OfParams &P [[buffer(1)]],
                        uint2 gid [[thread_position_in_grid]])
{
    if ((int)gid.x >= P.w || (int)gid.y >= P.h) return;
    float4 p = rgb.read(gid);
    uint r = (uint)round(p.r * 255.0f);
    uint g = (uint)round(p.g * 255.0f);
    uint b = (uint)round(p.b * 255.0f);
    uint y = (77u * r + 150u * g + 29u * b) >> 8;
    lum[(uint)gid.y * (uint)P.w + (uint)gid.x] = (uchar)(y > 255u ? 255u : y);
}

// 2x2 average with replicated border, quantized like of_init
kernel void downsample_pyr(device const uchar *src [[buffer(0)]],
                           device uchar *dst [[buffer(1)]],
                           constant OfParams &P [[buffer(2)]],
                           uint2 gid [[thread_position_in_grid]])
{
    int dw = P.w_ext, dh = P.h_ext, sw = P.w, sh = P.h;
    if ((int)gid.x >= dw || (int)gid.y >= dh) return;
    int x2 = 2 * (int)gid.x, y2 = 2 * (int)gid.y;
    int x1 = (x2 + 1 < sw) ? x2 + 1 : sw - 1;
    int y1 = (y2 + 1 < sh) ? y2 + 1 : sh - 1;
    float v = (float)((uint)src[(size_t)y2 * sw + x2]
                    + (uint)src[(size_t)y2 * sw + x1]
                    + (uint)src[(size_t)y1 * sw + x2]
                    + (uint)src[(size_t)y1 * sw + x1]);
    dst[(size_t)gid.y * dw + gid.x] = (uchar)(v * 0.25f + 0.5f);
}

kernel void gradients(device const uchar *I [[buffer(0)]],
                      device float *gx [[buffer(1)]],
                      device float *gy [[buffer(2)]],
                      constant OfParams &P [[buffer(3)]],
                      uint2 gid [[thread_position_in_grid]])
{
    int w = P.w, h = P.h;
    int x = (int)gid.x, y = (int)gid.y;
    if (x >= w || y >= h) return;
    int yu = y > 0 ? y - 1 : 0, yd = y < h - 1 ? y + 1 : h - 1;
    int xl = x > 0 ? x - 1 : 0, xr = x < w - 1 ? x + 1 : w - 1;
    size_t k = (size_t)y * w + x;
    gx[k] = (float)((int)I[(size_t)y * w + xr] - (int)I[(size_t)y * w + xl]);
    gy[k] = (float)((int)I[(size_t)yd * w + x] - (int)I[(size_t)yu * w + x]);
}

kernel void structure_tensor(device const float *gx [[buffer(0)]],
                             device const float *gy [[buffer(1)]],
                             device float *xx [[buffer(2)]],
                             device float *yy [[buffer(3)]],
                             device float *xy [[buffer(4)]],
                             device float *xs [[buffer(5)]],
                             device float *ys [[buffer(6)]],
                             constant OfParams &P [[buffer(7)]],
                             uint2 gid [[thread_position_in_grid]])
{
    int js = (int)gid.x, is = (int)gid.y;
    if (js >= P.ws || is >= P.hs) return;
    int i0 = is * P.pstr, j0 = js * P.pstr;
    float sxx = 0.0f, syy = 0.0f, sxy = 0.0f, sx = 0.0f, sy = 0.0f;
    for (int i = 0; i < P.psz; i++)
        for (int j = 0; j < P.psz; j++) {
            size_t k = (size_t)(i0 + i) * P.w + (j0 + j);
            float X = gx[k], Y = gy[k];
            sxx += X * X; syy += Y * Y; sxy += X * Y;
            sx += X; sy += Y;
        }
    size_t g = (size_t)is * P.ws + js;
    xx[g] = sxx; yy[g] = syy; xy[g] = sxy; xs[g] = sx; ys[g] = sy;
}

kernel void extend_border(device const uchar *src [[buffer(0)]],
                          device uchar *dst [[buffer(1)]],
                          constant OfParams &P [[buffer(2)]],
                          uint2 gid [[thread_position_in_grid]])
{
    int x = (int)gid.x, y = (int)gid.y;
    if (x >= P.w_ext || y >= P.h_ext) return;
    int sx = x - P.bsz, sy = y - P.bsz;
    if (sx < 0) sx = 0; if (sx >= P.w) sx = P.w - 1;
    if (sy < 0) sy = 0; if (sy >= P.h) sy = P.h - 1;
    dst[(size_t)y * P.w_ext + x] = src[(size_t)sy * P.w + sx];
}

static inline float ssd_patch(device const uchar *I0, device const uchar *I1ext,
                              int w, int w_ext, int h, int i0, int j0,
                              float ux, float uy, int bsz, int psz)
{
    float i_I1 = (float)i0 + uy + (float)bsz;
    float j_I1 = (float)j0 + ux + (float)bsz;
    float lo = (float)(bsz - psz + 1) > 0.0f ? (float)(bsz - psz + 1) : 0.0f;
    float ihi = (float)bsz + (float)h - 1.0f - (float)psz;
    float jhi = (float)bsz + (float)w - 1.0f - (float)psz;
    if (i_I1 < lo) i_I1 = lo; if (i_I1 > ihi) i_I1 = ihi;
    if (j_I1 < lo) j_I1 = lo; if (j_I1 > jhi) j_I1 = jhi;
    float di = i_I1 - floor(i_I1), dj = j_I1 - floor(j_I1);
    float w11 = di * dj, w10 = di * (1.0f - dj);
    float w01 = (1.0f - di) * dj, w00 = (1.0f - di) * (1.0f - dj);
    int ii = (int)i_I1, jj = (int)j_I1;
    float sum_diff = 0.0f, sum_diff_sq = 0.0f;
    float n = (float)psz * (float)psz;
    for (int i = 0; i < psz; i++) {
        const device uchar *p0 = I0 + (size_t)(i0 + i) * w + j0;
        const device uchar *p1 = I1ext + (size_t)(ii + i) * w_ext + jj;
        for (int j = 0; j < psz; j++) {
            float diff = w00 * (float)p1[j] + w01 * (float)p1[j + 1]
                       + w10 * (float)p1[w_ext + j] + w11 * (float)p1[w_ext + j + 1]
                       - (float)p0[j];
            sum_diff += diff;
            sum_diff_sq += diff * diff;
        }
    }
    return sum_diff_sq - sum_diff * sum_diff / n;
}

kernel void patch_ssd(device const uchar *I0 [[buffer(0)]],
                      device const uchar *I1ext [[buffer(1)]],
                      device const float *ux [[buffer(2)]],
                      device const float *uy [[buffer(3)]],
                      device float *ssd_out [[buffer(4)]],
                      constant OfParams &P [[buffer(5)]],
                      uint2 gid [[thread_position_in_grid]])
{
    int js = (int)gid.x, is = (int)gid.y;
    if (js >= P.ws || is >= P.hs) return;
    size_t g = (size_t)is * P.ws + js;
    int i0 = is * P.pstr, j0 = js * P.pstr;
    ssd_out[g] = ssd_patch(I0, I1ext, P.w, P.w_ext, P.h, i0, j0,
                           ux[g], uy[g], P.bsz, P.psz);
}

// out[g*4 + 0..3] = dUx, dUy, sum_diff, raw SSD
kernel void gn_step(device const uchar *I0 [[buffer(0)]],
                    device const uchar *I1ext [[buffer(1)]],
                    device const float *I0x [[buffer(2)]],
                    device const float *I0y [[buffer(3)]],
                    device const float *ux [[buffer(4)]],
                    device const float *uy [[buffer(5)]],
                    device float *out [[buffer(6)]],
                    constant OfParams &P [[buffer(7)]],
                    uint2 gid [[thread_position_in_grid]])
{
    int js = (int)gid.x, is = (int)gid.y;
    if (js >= P.ws || is >= P.hs) return;
    size_t g = (size_t)is * P.ws + js;
    int i0 = is * P.pstr, j0 = js * P.pstr;
    int w = P.w, w_ext = P.w_ext, h = P.h, bsz = P.bsz, psz = P.psz;
    float i_I1 = (float)i0 + uy[g] + (float)bsz;
    float j_I1 = (float)j0 + ux[g] + (float)bsz;
    float lo = (float)(bsz - psz + 1) > 0.0f ? (float)(bsz - psz + 1) : 0.0f;
    float ihi = (float)bsz + (float)h - 1.0f - (float)psz;
    float jhi = (float)bsz + (float)w - 1.0f - (float)psz;
    if (i_I1 < lo) i_I1 = lo; if (i_I1 > ihi) i_I1 = ihi;
    if (j_I1 < lo) j_I1 = lo; if (j_I1 > jhi) j_I1 = jhi;
    float di = i_I1 - floor(i_I1), dj = j_I1 - floor(j_I1);
    float w11 = di * dj, w10 = di * (1.0f - dj);
    float w01 = (1.0f - di) * dj, w00 = (1.0f - di) * (1.0f - dj);
    int ii = (int)i_I1, jj = (int)j_I1;
    float sum_diff = 0.0f, sum_diff_sq = 0.0f, sum_x = 0.0f, sum_y = 0.0f;
    for (int i = 0; i < psz; i++) {
        const device uchar *p0 = I0 + (size_t)(i0 + i) * w + j0;
        const device uchar *p1 = I1ext + (size_t)(ii + i) * w_ext + jj;
        const device float *gx = I0x + (size_t)(i0 + i) * w + j0;
        const device float *gy = I0y + (size_t)(i0 + i) * w + j0;
        for (int j = 0; j < psz; j++) {
            float diff = w00 * (float)p1[j] + w01 * (float)p1[j + 1]
                       + w10 * (float)p1[w_ext + j] + w11 * (float)p1[w_ext + j + 1]
                       - (float)p0[j];
            sum_diff += diff;
            sum_diff_sq += diff * diff;
            sum_x += diff * gx[j];
            sum_y += diff * gy[j];
        }
    }
    out[g * 4 + 0] = sum_x;
    out[g * 4 + 1] = sum_y;
    out[g * 4 + 2] = sum_diff;
    out[g * 4 + 3] = sum_diff_sq;
}

kernel void seed_from_coarse(device const float *cx [[buffer(0)]],
                             device const float *cy [[buffer(1)]],
                             device float *sx [[buffer(2)]],
                             device float *sy [[buffer(3)]],
                             constant OfParams &P [[buffer(4)]],
                             uint2 gid [[thread_position_in_grid]])
{
    int x = (int)gid.x, y = (int)gid.y;
    int w = P.w, h = P.h, wc = P.w_ext, hc = P.h_ext;
    if (x >= w || y >= h) return;
    int xc = x >> 1, yc = y >> 1;
    if (xc >= wc) xc = wc - 1;
    if (yc >= hc) yc = hc - 1;
    size_t kc = (size_t)yc * wc + xc;
    sx[(size_t)y * w + x] = 2.0f * cx[kc];
    sy[(size_t)y * w + x] = 2.0f * cy[kc];
}

kernel void seed_patches(device const float *seedx [[buffer(0)]],
                         device const float *seedy [[buffer(1)]],
                         device float *Sx [[buffer(2)]],
                         device float *Sy [[buffer(3)]],
                         constant OfParams &P [[buffer(4)]],
                         uint2 gid [[thread_position_in_grid]])
{
    int js = (int)gid.x, is = (int)gid.y;
    if (js >= P.ws || is >= P.hs) return;
    size_t g = (size_t)is * P.ws + js;
    int cx = js * P.pstr + P.psz / 2;
    int cy = is * P.pstr + P.psz / 2;
    size_t k = (size_t)cy * P.w + cx;
    Sx[g] = seedx[k];
    Sy[g] = seedy[k];
}

// One Jacobi sweep of spatial candidate propagation (neighbours left/up
// for dir=+1, right/down for dir=-1). Inputs and outputs are separate
// buffers; the caller swaps them between sweeps.
kernel void propagate_pass(device const uchar *I0 [[buffer(0)]],
                           device const uchar *I1ext [[buffer(1)]],
                           device const float *Sx_in [[buffer(2)]],
                           device const float *Sy_in [[buffer(3)]],
                           device float *Sx_out [[buffer(4)]],
                           device float *Sy_out [[buffer(5)]],
                           device float *ssd_out [[buffer(6)]],
                           constant OfParams &P [[buffer(7)]],
                           uint2 gid [[thread_position_in_grid]])
{
    int js = (int)gid.x, is = (int)gid.y;
    if (js >= P.ws || is >= P.hs) return;
    size_t g = (size_t)is * P.ws + js;
    int i0 = is * P.pstr, j0 = js * P.pstr;
    float bx = Sx_in[g], by = Sy_in[g];
    float best = ssd_patch(I0, I1ext, P.w, P.w_ext, P.h, i0, j0,
                           bx, by, P.bsz, P.psz);
    int dirn = P.dir > 0 ? 1 : -1;
    if (dirn > 0) {
        if (js > 0) {
            size_t gn = g - 1;
            float s = ssd_patch(I0, I1ext, P.w, P.w_ext, P.h, i0, j0,
                                Sx_in[gn], Sy_in[gn], P.bsz, P.psz);
            if (s < best) { best = s; bx = Sx_in[gn]; by = Sy_in[gn]; }
        }
        if (is > 0) {
            size_t gn = g - (size_t)P.ws;
            float s = ssd_patch(I0, I1ext, P.w, P.w_ext, P.h, i0, j0,
                                Sx_in[gn], Sy_in[gn], P.bsz, P.psz);
            if (s < best) { best = s; bx = Sx_in[gn]; by = Sy_in[gn]; }
        }
    } else {
        if (js + 1 < P.ws) {
            size_t gn = g + 1;
            float s = ssd_patch(I0, I1ext, P.w, P.w_ext, P.h, i0, j0,
                                Sx_in[gn], Sy_in[gn], P.bsz, P.psz);
            if (s < best) { best = s; bx = Sx_in[gn]; by = Sy_in[gn]; }
        }
        if (is + 1 < P.hs) {
            size_t gn = g + (size_t)P.ws;
            float s = ssd_patch(I0, I1ext, P.w, P.w_ext, P.h, i0, j0,
                                Sx_in[gn], Sy_in[gn], P.bsz, P.psz);
            if (s < best) { best = s; bx = Sx_in[gn]; by = Sy_in[gn]; }
        }
    }
    Sx_out[g] = bx; Sy_out[g] = by; ssd_out[g] = best;
}

struct GnSums { float sum_diff; float sum_diff_sq; float sum_x; float sum_y; };

static inline GnSums gn_sums(device const uchar *I0, device const uchar *I1ext,
                             device const float *I0x, device const float *I0y,
                             int w, int w_ext, int h, int bsz, int psz,
                             int i0, int j0, float ux, float uy,
                             thread bool *clamped)
{
    float i_I1 = (float)i0 + uy + (float)bsz;
    float j_I1 = (float)j0 + ux + (float)bsz;
    float lo = (float)(bsz - psz + 1) > 0.0f ? (float)(bsz - psz + 1) : 0.0f;
    float ihi = (float)bsz + (float)h - 1.0f - (float)psz;
    float jhi = (float)bsz + (float)w - 1.0f - (float)psz;
    if (i_I1 < lo) i_I1 = lo; if (i_I1 > ihi) i_I1 = ihi;
    if (j_I1 < lo) j_I1 = lo; if (j_I1 > jhi) j_I1 = jhi;
    float di = i_I1 - floor(i_I1), dj = j_I1 - floor(j_I1);
    float w11 = di * dj, w10 = di * (1.0f - dj);
    float w01 = (1.0f - di) * dj, w00 = (1.0f - di) * (1.0f - dj);
    int ii = (int)i_I1, jj = (int)j_I1;
    GnSums s = {0.0f, 0.0f, 0.0f, 0.0f};
    for (int i = 0; i < psz; i++) {
        const device uchar *p0 = I0 + (size_t)(i0 + i) * w + j0;
        const device uchar *p1 = I1ext + (size_t)(ii + i) * w_ext + jj;
        const device float *gx = I0x + (size_t)(i0 + i) * w + j0;
        const device float *gy = I0y + (size_t)(i0 + i) * w + j0;
        for (int j = 0; j < psz; j++) {
            float diff = w00 * (float)p1[j] + w01 * (float)p1[j + 1]
                       + w10 * (float)p1[w_ext + j] + w11 * (float)p1[w_ext + j + 1]
                       - (float)p0[j];
            s.sum_diff += diff;
            s.sum_diff_sq += diff * diff;
            s.sum_x += diff * gx[j];
            s.sum_y += diff * gy[j];
        }
    }
    if (clamped) *clamped = false;
    return s;
}

#define OF_TG 40
static inline GnSums gn_sums_tg(threadgroup const uchar *I0,
                                device const uchar *I1ext,
                                threadgroup const float *I0x,
                                threadgroup const float *I0y,
                                int w, int h, int w_ext, int bsz, int psz,
                                int rx, int ry, int i0, int j0,
                                float ux, float uy)
{
    float lI = (float)i0 + uy + (float)bsz;
    float lJ = (float)j0 + ux + (float)bsz;
    float lo = (float)(bsz - psz + 1) > 0.0f ? (float)(bsz - psz + 1) : 0.0f;
    float ihi = (float)bsz + (float)h - 1.0f - (float)psz;
    float jhi = (float)bsz + (float)w - 1.0f - (float)psz;
    if (lI < lo) lI = lo; if (lI > ihi) lI = ihi;
    if (lJ < lo) lJ = lo; if (lJ > jhi) lJ = jhi;
    float di = lI - floor(lI), dj = lJ - floor(lJ);
    float w11 = di * dj, w10 = di * (1.0f - dj);
    float w01 = (1.0f - di) * dj, w00 = (1.0f - di) * (1.0f - dj);
    int ii = (int)lI, jj = (int)lJ;
    GnSums s = {0.0f, 0.0f, 0.0f, 0.0f};
    for (int i = 0; i < psz; i++) {
        const threadgroup uchar *p0 = I0 + (ry + i) * OF_TG + rx;
        const device uchar *p1 = I1ext + (size_t)(ii + i) * w_ext + jj;
        const threadgroup float *gx = I0x + (ry + i) * OF_TG + rx;
        const threadgroup float *gy = I0y + (ry + i) * OF_TG + rx;
        for (int j = 0; j < psz; j++) {
            float diff = w00 * (float)p1[j] + w01 * (float)p1[j + 1]
                       + w10 * (float)p1[w_ext + j] + w11 * (float)p1[w_ext + j + 1]
                       - (float)p0[j];
            s.sum_diff += diff;
            s.sum_diff_sq += diff * diff;
            s.sum_x += diff * gx[j];
            s.sum_y += diff * gy[j];
        }
    }
    return s;
}

// Per-patch Gauss-Newton refinement (Parallel DIS search). Same inner
// loop as of_patch_search; the 8x8 patch group preloads I0 and its
// gradients into threadgroup memory (29x29 for stride 3, 36x36 for 4).
// Kernel dispatch must use 8x8 threads per threadgroup.
kernel void patch_refine(device const uchar *I0 [[buffer(0)]],
                         device const uchar *I1ext [[buffer(1)]],
                         device const float *I0x [[buffer(2)]],
                         device const float *I0y [[buffer(3)]],
                         device const float *Txx [[buffer(4)]],
                         device const float *Tyy [[buffer(5)]],
                         device const float *Txy [[buffer(6)]],
                         device const float *Txs [[buffer(7)]],
                         device const float *Tys [[buffer(8)]],
                         device const float *Sx_in [[buffer(9)]],
                         device const float *Sy_in [[buffer(10)]],
                         device float *Sx_out [[buffer(11)]],
                         device float *Sy_out [[buffer(12)]],
                         constant OfParams &P [[buffer(13)]],
                         uint2 gid [[thread_position_in_grid]],
                         uint2 tgp [[threadgroup_position_in_grid]],
                         uint tid [[thread_index_in_threadgroup]])
{
    threadgroup uchar sI0[OF_TG * OF_TG];
    threadgroup float sGx[OF_TG * OF_TG];
    threadgroup float sGy[OF_TG * OF_TG];
    int pstr = P.pstr, psz = P.psz;
    int tpx = (int)tgp.x * 8, tpy = (int)tgp.y * 8;
    int ox = tpx * pstr, oy = tpy * pstr;
    for (int idx = (int)tid; idx < OF_TG * OF_TG; idx += 64) {
        int ry = idx / OF_TG, rx = idx - ry * OF_TG;
        int gx = ox + rx, gy = oy + ry;
        if (gx >= P.w) gx = P.w - 1;
        if (gy >= P.h) gy = P.h - 1;
        size_t k = (size_t)gy * P.w + gx;
        sI0[idx] = I0[k]; sGx[idx] = I0x[k]; sGy[idx] = I0y[k];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    int js = (int)gid.x, is = (int)gid.y;
    if (js >= P.ws || is >= P.hs) return;
    size_t g = (size_t)is * P.ws + js;
    int i0 = is * pstr, j0 = js * pstr;
    int rx = j0 - ox, ry = i0 - oy;
    int w = P.w, h = P.h, bsz = P.bsz;
    float bx = Sx_in[g], by = Sy_in[g];
    float cur_Ux = bx, cur_Uy = by;
    float detH = Txx[g] * Tyy[g] - Txy[g] * Txy[g];
    if (fabs(detH) < 1e-6f) detH = 1e-6f;
    float iH11 = Tyy[g] / detH, iH12 = -Txy[g] / detH, iH22 = Txx[g] / detH;
    float ng = (float)psz * (float)psz;
    GnSums s = gn_sums_tg(sI0, I1ext, sGx, sGy, w, h, P.w_ext, bsz, psz,
                          rx, ry, i0, j0, cur_Ux, cur_Uy);
    float prev = s.sum_diff_sq - s.sum_diff * s.sum_diff / ng;
    for (int t = 0; t < P.inner; t++) {
        float dUx = s.sum_x - s.sum_diff * Txs[g] / ng;
        float dUy = s.sum_y - s.sum_diff * Tys[g] / ng;
        float dx = iH11 * dUx + iH12 * dUy;
        float dy = iH12 * dUx + iH22 * dUy;
        if (dx > 2.0f) dx = 2.0f; if (dx < -2.0f) dx = -2.0f;
        if (dy > 2.0f) dy = 2.0f; if (dy < -2.0f) dy = -2.0f;
        cur_Ux -= dx; cur_Uy -= dy;
        s = gn_sums_tg(sI0, I1ext, sGx, sGy, w, h, P.w_ext, bsz, psz,
                       rx, ry, i0, j0, cur_Ux, cur_Uy);
        float ssn = s.sum_diff_sq - s.sum_diff * s.sum_diff / ng;
        if (ssn >= prev) break;
        prev = ssn;
    }
    float ddx = cur_Ux - bx, ddy = cur_Uy - by;
    if (sqrt(ddx * ddx + ddy * ddy) <= (float)psz) {
        Sx_out[g] = cur_Ux; Sy_out[g] = cur_Uy;
    } else {
        Sx_out[g] = bx; Sy_out[g] = by;
    }
}

kernel void densify(device const uchar *I0 [[buffer(0)]],
                    device const uchar *I1 [[buffer(1)]],
                    device const float *Sx [[buffer(2)]],
                    device const float *Sy [[buffer(3)]],
                    device float *Ux [[buffer(4)]],
                    device float *Uy [[buffer(5)]],
                    constant OfParams &P [[buffer(6)]],
                    uint2 gid [[thread_position_in_grid]])
{
    int j = (int)gid.x, i = (int)gid.y;
    int w = P.w, h = P.h, psz = P.psz, pstr = P.pstr;
    if (j >= w || i >= h) return;
    int ws = P.ws, hs = P.hs;
    int is_lo = (i - psz + 1 + pstr - 1) / pstr; if (is_lo < 0) is_lo = 0;
    int is_hi = i / pstr; if (is_hi > hs - 1) is_hi = hs - 1;
    int js_lo = (j - psz + 1 + pstr - 1) / pstr; if (js_lo < 0) js_lo = 0;
    int js_hi = j / pstr; if (js_hi > ws - 1) js_hi = ws - 1;
    float sum_coef = 0.0f, sum_Ux = 0.0f, sum_Uy = 0.0f;
    for (int is = is_lo; is <= is_hi; is++)
        for (int js = js_lo; js <= js_hi; js++) {
            size_t g = (size_t)is * ws + js;
            float j_m = Sx[g] + (float)j;
            float i_m = Sy[g] + (float)i;
            if (j_m < 0.0f) j_m = 0.0f;
            if (j_m > (float)w - 1.001f) j_m = (float)w - 1.001f;
            if (i_m < 0.0f) i_m = 0.0f;
            if (i_m > (float)h - 1.001f) i_m = (float)h - 1.001f;
            int j_l = (int)j_m, i_l = (int)i_m, j_u = j_l + 1, i_u = i_l + 1;
            float dj = j_m - (float)j_l, di = i_m - (float)i_l;
            float interp = (float)I1[(size_t)i_l * w + j_l] * (1.0f - di) * (1.0f - dj)
                         + (float)I1[(size_t)i_l * w + j_u] * (1.0f - di) * dj
                         + (float)I1[(size_t)i_u * w + j_l] * di * (1.0f - dj)
                         + (float)I1[(size_t)i_u * w + j_u] * di * dj;
            float diff = interp - (float)I0[(size_t)i * w + j];
            float ad = fabs(diff);
            float coef = 1.0f / (ad > 1.0f ? ad : 1.0f);
            sum_Ux += coef * Sx[g];
            sum_Uy += coef * Sy[g];
            sum_coef += coef;
        }
    size_t k = (size_t)i * w + j;
    if (sum_coef == 0.0f) {
        int is = i / pstr; if (is > hs - 1) is = hs - 1;
        int js = j / pstr; if (js > ws - 1) js = ws - 1;
        size_t g = (size_t)is * ws + js;
        Ux[k] = Sx[g]; Uy[k] = Sy[g];
    } else {
        Ux[k] = sum_Ux / sum_coef;
        Uy[k] = sum_Uy / sum_coef;
    }
}

static inline float bilinear_img(device const uchar *img, int w, int h, float xf, float yf)
{
    if (xf < 0.0f) xf = 0.0f;
    if (xf > (float)w - 1.001f) xf = (float)w - 1.001f;
    if (yf < 0.0f) yf = 0.0f;
    if (yf > (float)h - 1.001f) yf = (float)h - 1.001f;
    int xl = (int)xf, yl = (int)yf;
    int xu = xl + 1 < w ? xl + 1 : w - 1;
    int yu = yl + 1 < h ? yl + 1 : h - 1;
    float dx = xf - (float)xl, dy = yf - (float)yl;
    return (float)img[(size_t)yl * w + xl] * (1.0f - dy) * (1.0f - dx)
         + (float)img[(size_t)yl * w + xu] * (1.0f - dy) * dx
         + (float)img[(size_t)yu * w + xl] * dy * (1.0f - dx)
         + (float)img[(size_t)yu * w + xu] * dy * dx;
}

kernel void var_warp_derivs(device const uchar *I0 [[buffer(0)]],
                            device const uchar *I1 [[buffer(1)]],
                            device const float *U0x [[buffer(2)]],
                            device const float *U0y [[buffer(3)]],
                            device const float *Wx [[buffer(4)]],
                            device const float *Wy [[buffer(5)]],
                            device float *Iz [[buffer(6)]],
                            device float *Ix [[buffer(7)]],
                            device float *Iy [[buffer(8)]],
                            constant OfParams &P [[buffer(9)]],
                            uint2 gid [[thread_position_in_grid]])
{
    int x = (int)gid.x, y = (int)gid.y, w = P.w, h = P.h;
    if (x >= w || y >= h) return;
    size_t k = (size_t)y * w + x;
    float u = U0x[k] + Wx[k], v = U0y[k] + Wy[k];
    float wi = bilinear_img(I1, w, h, (float)x + u, (float)y + v);
    Iz[k] = wi - (float)I0[k];
    float swx = 0.0f;
    for (int s = -1; s <= 1; s += 2) {
        int xx = x + s; if (xx < 0) xx = 0; if (xx > w - 1) xx = w - 1;
        swx += (float)s * bilinear_img(I1, w, h, (float)xx + u, (float)y + v);
    }
    Ix[k] = 0.5f * swx;
    float swy = 0.0f;
    for (int s = -1; s <= 1; s += 2) {
        int yy = y + s; if (yy < 0) yy = 0; if (yy > h - 1) yy = h - 1;
        swy += (float)s * bilinear_img(I1, w, h, (float)x + u, (float)yy + v);
    }
    Iy[k] = 0.5f * swy;
}

kernel void var_rb_pass(device float *Wx [[buffer(0)]],
                        device float *Wy [[buffer(1)]],
                        device const float *Ix [[buffer(2)]],
                        device const float *Iy [[buffer(3)]],
                        device const float *Iz [[buffer(4)]],
                        constant OfParams &P [[buffer(5)]],
                        uint2 gid [[thread_position_in_grid]])
{
    int x = (int)gid.x, y = (int)gid.y, w = P.w, h = P.h;
    if (x >= w || y >= h) return;
    int parity = P.pass;
    if ((x & 1) != parity || (y & 1) != parity) return;
    size_t k = (size_t)y * w + x;
    const float alpha = 20.0f, delta = 5.0f;
    const float zeta2 = 0.01f, eps2 = 1e-6f;
    float du = Wx[k], dv = Wy[k];
    float dnorm = Ix[k] * Ix[k] + Iy[k] * Iy[k] + zeta2;
    float Ik1z = Iz[k] + Ix[k] * du + Iy[k] * dv;
    float weight = (delta / sqrt(Ik1z * Ik1z / dnorm + eps2)) / dnorm;
    float a11 = weight * Ix[k] * Ix[k] + zeta2 + 4.0f * alpha;
    float a12 = weight * Ix[k] * Iy[k];
    float a22 = weight * Iy[k] * Iy[k] + zeta2 + 4.0f * alpha;
    float b1 = -weight * Iz[k] * Ix[k];
    float b2 = -weight * Iz[k] * Iy[k];
    int xl = x > 0 ? x - 1 : 0, xr = x < w - 1 ? x + 1 : w - 1;
    int yu = y > 0 ? y - 1 : 0, yd = y < h - 1 ? y + 1 : h - 1;
    float sigma_u = Wx[(size_t)y * w + xl] + Wx[(size_t)y * w + xr]
                  + Wx[(size_t)yu * w + x] + Wx[(size_t)yd * w + x];
    float sigma_v = Wy[(size_t)y * w + xl] + Wy[(size_t)y * w + xr]
                  + Wy[(size_t)yu * w + x] + Wy[(size_t)yd * w + x];
    float det = a11 * a22 - a12 * a12;
    if (fabs(det) < 1e-9f) det = 1e-9f;
    float n1 = b1 + alpha * sigma_u, n2 = b2 + alpha * sigma_v;
    Wx[k] = (a22 * n1 - a12 * n2) / det;
    Wy[k] = (a11 * n2 - a12 * n1) / det;
}

kernel void var_add(device const float *Ux0 [[buffer(0)]],
                    device const float *Uy0 [[buffer(1)]],
                    device const float *Wx [[buffer(2)]],
                    device const float *Wy [[buffer(3)]],
                    device float *Ux [[buffer(4)]],
                    device float *Uy [[buffer(5)]],
                    constant OfParams &P [[buffer(6)]],
                    uint2 gid [[thread_position_in_grid]])
{
    int x = (int)gid.x, y = (int)gid.y;
    if (x >= P.w || y >= P.h) return;
    size_t k = (size_t)y * P.w + x;
    Ux[k] = Ux0[k] + Wx[k];
    Uy[k] = Uy0[k] + Wy[k];
}

static inline void sample_rgb_buf(device const uchar *img, int w, int h,
                                  float xf, float yf, float o[3])
{
    if (xf < 0.0f) xf = 0.0f;
    if (xf > (float)w - 1.001f) xf = (float)w - 1.001f;
    if (yf < 0.0f) yf = 0.0f;
    if (yf > (float)h - 1.001f) yf = (float)h - 1.001f;
    int xl = (int)xf, yl = (int)yf, xu = xl + 1, yu = yl + 1;
    float dx = xf - (float)xl, dy = yf - (float)yl;
    for (int c = 0; c < 3; c++)
        o[c] = (float)img[3 * ((size_t)yl * w + xl) + c] * (1.0f - dx) * (1.0f - dy)
             + (float)img[3 * ((size_t)yl * w + xu) + c] * dx * (1.0f - dy)
             + (float)img[3 * ((size_t)yu * w + xl) + c] * (1.0f - dx) * dy
             + (float)img[3 * ((size_t)yu * w + xu) + c] * dx * dy;
}

static inline void interp_core_buf(device const uchar *rgb0, device const uchar *rgb1,
                                   device const float *fx, device const float *fy,
                                   device const float *bfx, device const float *bfy,
                                   int x, int y, int w, int h, float t,
                                   float o[3])
{
    size_t k = (size_t)y * w + x;
    float xf = (float)x - t * fx[k];
    float yf = (float)y - t * fy[k];
    float xb = (float)x - (1.0f - t) * bfx[k];
    float yb = (float)y - (1.0f - t) * bfy[k];
    const float OCC_THR = 3.0f;
    bool ok_f = false, ok_b = false;
    {
        int kfx = (int)((float)x + fx[k] + 0.5f);
        int kfy = (int)((float)y + fy[k] + 0.5f);
        if (kfx >= 0 && kfy >= 0 && kfx < w && kfy < h) {
            size_t kf = (size_t)kfy * w + kfx;
            float cx = fx[k] + bfx[kf], cy = fy[k] + bfy[kf];
            ok_f = sqrt(cx * cx + cy * cy) <= OCC_THR;
        }
    }
    {
        int kbx = (int)((float)x + bfx[k] + 0.5f);
        int kby = (int)((float)y + bfy[k] + 0.5f);
        if (kbx >= 0 && kby >= 0 && kbx < w && kby < h) {
            size_t kb = (size_t)kby * w + kbx;
            float cx = bfx[k] + fx[kb], cy = bfy[k] + fy[kb];
            ok_b = sqrt(cx * cx + cy * cy) <= OCC_THR;
        }
    }
    float pf[3], pb[3];
    sample_rgb_buf(rgb0, w, h, xf, yf, pf);
    sample_rgb_buf(rgb1, w, h, xb, yb, pb);
    for (int c = 0; c < 3; c++) {
        float r;
        if (ok_f && ok_b) r = (1.0f - t) * pf[c] + t * pb[c];
        else if (ok_f) r = pf[c];
        else if (ok_b) r = pb[c];
        else r = (1.0f - t) * (float)rgb0[3 * k + c] + t * (float)rgb1[3 * k + c];
        o[c] = clamp(r, 0.0f, 255.0f);
    }
}

kernel void interpolate(device const uchar *rgb0 [[buffer(0)]],
                        device const uchar *rgb1 [[buffer(1)]],
                        device const float *fx [[buffer(2)]],
                        device const float *fy [[buffer(3)]],
                        device const float *bfx [[buffer(4)]],
                        device const float *bfy [[buffer(5)]],
                        device uchar *out [[buffer(6)]],
                        constant OfParams &P [[buffer(7)]],
                        uint2 gid [[thread_position_in_grid]])
{
    int x = (int)gid.x, y = (int)gid.y;
    if (x >= P.w || y >= P.h) return;
    float o[3];
    interp_core_buf(rgb0, rgb1, fx, fy, bfx, bfy, x, y, P.w, P.h, P.t, o);
    size_t k3 = 3 * ((size_t)y * P.w + x);
    out[k3 + 0] = (uchar)o[0];
    out[k3 + 1] = (uchar)o[1];
    out[k3 + 2] = (uchar)o[2];
}

static inline float4 tex_read_norm(texture2d<float, access::read> tex, int x, int y)
{
    return tex.read(uint2((uint)x, (uint)y));
}

static inline void sample_rgb_tex(texture2d<float, access::read> img, int w, int h,
                                  float xf, float yf, float o[3])
{
    if (xf < 0.0f) xf = 0.0f;
    if (xf > (float)w - 1.001f) xf = (float)w - 1.001f;
    if (yf < 0.0f) yf = 0.0f;
    if (yf > (float)h - 1.001f) yf = (float)h - 1.001f;
    int xl = (int)xf, yl = (int)yf, xu = xl + 1, yu = yl + 1;
    float dx = xf - (float)xl, dy = yf - (float)yl;
    float4 a = tex_read_norm(img, xl, yl) * 255.0f;
    float4 b = tex_read_norm(img, xu, yl) * 255.0f;
    float4 c = tex_read_norm(img, xl, yu) * 255.0f;
    float4 d = tex_read_norm(img, xu, yu) * 255.0f;
    o[0] = a.r * (1.0f - dx) * (1.0f - dy) + b.r * dx * (1.0f - dy)
         + c.r * (1.0f - dx) * dy + d.r * dx * dy;
    o[1] = a.g * (1.0f - dx) * (1.0f - dy) + b.g * dx * (1.0f - dy)
         + c.g * (1.0f - dx) * dy + d.g * dx * dy;
    o[2] = a.b * (1.0f - dx) * (1.0f - dy) + b.b * dx * (1.0f - dy)
         + c.b * (1.0f - dx) * dy + d.b * dx * dy;
}

kernel void interpolate_tex(texture2d<float, access::read> tex0 [[texture(0)]],
                            texture2d<float, access::read> tex1 [[texture(1)]],
                            texture2d<float, access::write> tex_out [[texture(2)]],
                            device const float *fx [[buffer(0)]],
                            device const float *fy [[buffer(1)]],
                            device const float *bfx [[buffer(2)]],
                            device const float *bfy [[buffer(3)]],
                            constant OfParams &P [[buffer(4)]],
                            uint2 gid [[thread_position_in_grid]])
{
    int x = (int)gid.x, y = (int)gid.y, w = P.w, h = P.h;
    if (x >= w || y >= h) return;
    size_t k = (size_t)y * w + x;
    float xf = (float)x - P.t * fx[k];
    float yf = (float)y - P.t * fy[k];
    float xb = (float)x - (1.0f - P.t) * bfx[k];
    float yb = (float)y - (1.0f - P.t) * bfy[k];
    const float OCC_THR = 3.0f;
    bool ok_f = false, ok_b = false;
    {
        int kfx = (int)((float)x + fx[k] + 0.5f);
        int kfy = (int)((float)y + fy[k] + 0.5f);
        if (kfx >= 0 && kfy >= 0 && kfx < w && kfy < h) {
            size_t kf = (size_t)kfy * w + kfx;
            float cx = fx[k] + bfx[kf], cy = fy[k] + bfy[kf];
            ok_f = sqrt(cx * cx + cy * cy) <= OCC_THR;
        }
    }
    {
        int kbx = (int)((float)x + bfx[k] + 0.5f);
        int kby = (int)((float)y + bfy[k] + 0.5f);
        if (kbx >= 0 && kby >= 0 && kbx < w && kby < h) {
            size_t kb = (size_t)kby * w + kbx;
            float cx = bfx[k] + fx[kb], cy = bfy[k] + fy[kb];
            ok_b = sqrt(cx * cx + cy * cy) <= OCC_THR;
        }
    }
    float pf[3], pb[3];
    sample_rgb_tex(tex0, w, h, xf, yf, pf);
    sample_rgb_tex(tex1, w, h, xb, yb, pb);
    float4 p0 = tex_read_norm(tex0, x, y) * 255.0f;
    float4 p1 = tex_read_norm(tex1, x, y) * 255.0f;
    float o[3];
    for (int c = 0; c < 3; c++) {
        float r;
        if (ok_f && ok_b) r = (1.0f - P.t) * pf[c] + P.t * pb[c];
        else if (ok_f) r = pf[c];
        else if (ok_b) r = pb[c];
        else {
            float a = c == 0 ? p0.r : (c == 1 ? p0.g : p0.b);
            float b = c == 0 ? p1.r : (c == 1 ? p1.g : p1.b);
            r = (1.0f - P.t) * a + P.t * b;
        }
        o[c] = clamp(r, 0.0f, 255.0f);
    }
    tex_out.write(float4(o[0] / 255.0f, o[1] / 255.0f, o[2] / 255.0f, 1.0f), gid);
}
