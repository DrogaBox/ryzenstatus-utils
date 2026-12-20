/* oflow.c — DIS float subpíxel (pedido 37), espejo del pipeline de
 * DISOpticalFlow de OpenCV (ref/dis_flow.cpp 4.x) con la estructura
 * del paper Kroeger et al. CVPR 2016:
 *   pirámide INTER_AREA → spatialGradient → structure tensor →
 *   patch inverse search (GN con SSD bilinear + mean-norm +
 *   propagación espacial) → densificación ponderada por error →
 *   refinamiento variacional (Red-Black SOR, color+gradiente) →
 *   subir nivel x2. Gemelos MSL en float, tolerancia 1e-3.
 * Interpolación: warp bidireccional bilinear, oclusiones por
 * consistencia ida-vuelta en píxeles (umbral 2 px), fase t∈[0,1]. */
#include "oflow.h"
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <math.h>

/* ---------------- presets (copia de DISOpticalFlow::create) ---------------- */
const oflow_preset OF_PRESET_ULTRAFAST = {2, 4, 12, 0, 0, 0}; /* finest=2, stride=4, gd=12, var=0, sin descenso extra, sin umbral GN */
const oflow_preset OF_PRESET_FAST      = {2, 4, 16, 5, 0, 0};
const oflow_preset OF_PRESET_MEDIUM    = {1, 3, 25, 5, 0, 0};
const oflow_preset OF_PRESET_NOVAR     = {1, 3, 25, 0, 0, 0}; /* diagnóstico: sin variacional */

/* ---------------- luma y pirámide ---------------- */
void of_rgb_to_luma(const uint8_t *rgb, int w, int h, uint8_t *lum)
{
    for (size_t i = 0; i < (size_t)w * h; i++) {
        int y = (77 * rgb[3*i] + 150 * rgb[3*i+1] + 29 * rgb[3*i+2]) >> 8;
        lum[i] = (uint8_t)(y > 255 ? 255 : y);
    }
}

/* gemelo float de downsample_pyr (MSL): promedio 2x2, bordes clamp.
 * Mismas operaciones que la versión entera pero en float. */
float of_pyramid_pixel_f(const uint8_t *src, int sw, int sh, int x, int y)
{
    int x2 = 2 * x, y2 = 2 * y;
    int x1 = x2 + 1 < sw ? x2 + 1 : sw - 1;
    int y1 = y2 + 1 < sh ? y2 + 1 : sh - 1;
    float v = (float)(src[(size_t)y2 * sw + x2] + src[(size_t)y2 * sw + x1]
                    + src[(size_t)y1 * sw + x2] + src[(size_t)y1 * sw + x1]);
    return v * 0.25f;
}

/* ---------------- gradientes (spatialGradient de OpenCV: Sobel 3x3
 * con bordes replicados, salida short; acá float directo) ---------------- */
void of_gradients(const uint8_t *I, int w, int h, float *gx, float *gy)
{
    for (int y = 0; y < h; y++) {
        int yu = y > 0 ? y - 1 : 0, yd = y < h - 1 ? y + 1 : h - 1;
        for (int x = 0; x < w; x++) {
            int xl = x > 0 ? x - 1 : 0, xr = x < w - 1 ? x + 1 : w - 1;
            gx[(size_t)y * w + x] = (float)((int)I[(size_t)y * w + xr] - (int)I[(size_t)y * w + xl]);
            gy[(size_t)y * w + x] = (float)((int)I[(size_t)yd * w + x] - (int)I[(size_t)yu * w + x]);
        }
    }
}

/* ---------------- structure tensor por parche (precomputeStructureTensor) ----------------
 * Sumas por parche psz x psz de xx,yy,xy,x,y para la grilla con paso pstr.
 * Implementación directa O(w*h) (la de OpenCV usa box filter separable). */
void of_structure_tensor(const float *gx, const float *gy, int w, int h,
                         int psz, int pstr,
                         float *xx, float *yy, float *xy, float *xs, float *ys)
{
    int ws = 1 + (w - psz) / pstr;
    int hs = 1 + (h - psz) / pstr;
    for (int is = 0; is < hs; is++)
        for (int js = 0; js < ws; js++) {
            int i0 = is * pstr, j0 = js * pstr;
            float sxx = 0, syy = 0, sxy = 0, sx = 0, sy = 0;
            for (int i = 0; i < psz; i++)
                for (int j = 0; j < psz; j++) {
                    size_t k = (size_t)(i0 + i) * w + (j0 + j);
                    float X = gx[k], Y = gy[k];
                    sxx += X * X; syy += Y * Y; sxy += X * Y;
                    sx += X; sy += Y;
                }
            size_t g = (size_t)is * ws + js;
            xx[g] = sxx; yy[g] = syy; xy[g] = sxy; xs[g] = sx; ys[g] = sy;
        }
}

/* ---------------- GN: un paso de descenso sobre el parche (processPatchMeanNorm) ----------------
 * gemelo MSL: patch_gn. Calcula SSD (con normalización de media) y las
 * derivadas dUx,dUy para el update dU = -invH * [dUx,dUy].
 * Los pesos bilineales w00..w11 se calculan acá (INIT_BILINEAR_WEIGHTS). */
float of_gn_step(float *dUx, float *dUy, float *sum_diff_out,
                const uint8_t *I0, const uint8_t *I1ext, int w, int w_ext, int h,
                const float *I0x, const float *I0y,
                int i0, int j0, float ux, float uy, int bsz, int psz)
{
    float i_I1 = i0 + uy + bsz, j_I1 = j0 + ux + bsz;
    /* límites del parche dentro del buffer extendido (psz+1 para bilinear) */
    float ilo = (float)(bsz - psz + 1) > 0 ? (float)(bsz - psz + 1) : 0;
    float jlo = (float)(bsz - psz + 1) > 0 ? (float)(bsz - psz + 1) : 0;
    float ihi = bsz + h - 1.0f < bsz + h - 1.0f - psz ? bsz + h - 1.0f : bsz + h - 1.0f - psz;
    float jhi = bsz + w - 1.0f - psz;
    if (i_I1 < ilo) i_I1 = ilo;
    if (i_I1 > ihi) i_I1 = ihi;
    if (j_I1 < jlo) j_I1 = jlo;
    if (j_I1 > jhi) j_I1 = jhi;

    float di = i_I1 - floorf(i_I1), dj = j_I1 - floorf(j_I1);
    float w11 = di * dj, w10 = di * (1 - dj), w01 = (1 - di) * dj, w00 = (1 - di) * (1 - dj);
    int ii = (int)i_I1, jj = (int)j_I1;

    float sum_diff = 0, sum_diff_sq = 0, sum_I0x_mul = 0, sum_I0y_mul = 0;
    float n = (float)psz * psz;
    for (int i = 0; i < psz; i++) {
        const uint8_t *p0 = I0 + (size_t)(i0 + i) * w + j0;
        const uint8_t *p1 = I1ext + (size_t)(ii + i) * w_ext + jj;
        const float *gx = I0x + (size_t)(i0 + i) * w + j0;
        const float *gy = I0y + (size_t)(i0 + i) * w + j0;
        for (int j = 0; j < psz; j++) {
            float diff = w00 * p1[j] + w01 * p1[j + 1]
                       + w10 * p1[(size_t)w_ext + j] + w11 * p1[(size_t)w_ext + j + 1]
                       - p0[j];
            sum_diff += diff;
            sum_diff_sq += diff * diff;
            sum_I0x_mul += diff * gx[j];
            sum_I0y_mul += diff * gy[j];
        }
    }
    *dUx = sum_I0x_mul;
    *dUy = sum_I0y_mul;
    if (sum_diff_out) *sum_diff_out = sum_diff;
    (void)n;
    return sum_diff_sq; /* SSD crudo; el mean-norm se aplica afuera como OpenCV */
}

/* SSD de evaluación (computeSSDMeanNorm) para comparar candidatos */
float of_patch_ssd(const uint8_t *I0, const uint8_t *I1ext, int w, int w_ext, int h,
                   int i0, int j0, float ux, float uy, int bsz, int psz,
                   float x_grad_sum, float y_grad_sum)
{
    float i_I1 = i0 + uy + bsz, j_I1 = j0 + ux + bsz;
    float ilo = (float)(bsz - psz + 1) > 0 ? (float)(bsz - psz + 1) : 0;
    float jlo = (float)(bsz - psz + 1) > 0 ? (float)(bsz - psz + 1) : 0;
    float ihi = bsz + h - 1.0f - psz, jhi = bsz + w - 1.0f - psz;
    if (i_I1 < ilo) i_I1 = ilo;
    if (i_I1 > ihi) i_I1 = ihi;
    if (j_I1 < jlo) j_I1 = jlo;
    if (j_I1 > jhi) j_I1 = jhi;
    float di = i_I1 - floorf(i_I1), dj = j_I1 - floorf(j_I1);
    float w11 = di * dj, w10 = di * (1 - dj), w01 = (1 - di) * dj, w00 = (1 - di) * (1 - dj);
    int ii = (int)i_I1, jj = (int)j_I1;
    float sum_diff = 0, sum_diff_sq = 0;
    float n = (float)psz * psz;
    for (int i = 0; i < psz; i++) {
        const uint8_t *p0 = I0 + (size_t)(i0 + i) * w + j0;
        const uint8_t *p1 = I1ext + (size_t)(ii + i) * w_ext + jj;
        for (int j = 0; j < psz; j++) {
            float diff = w00 * p1[j] + w01 * p1[j + 1]
                       + w10 * p1[(size_t)w_ext + j] + w11 * p1[(size_t)w_ext + j + 1]
                       - p0[j];
            sum_diff += diff; sum_diff_sq += diff * diff;
        }
    }
    (void)x_grad_sum; (void)y_grad_sum;
    return sum_diff_sq - sum_diff * sum_diff / n;
}

/* ---------------- PatchInverseSearch (gemelo MSL: inverse_search) ----------------
 * 2 pasadas (raster y anti-raster) con propagación espacial, GN por parche
 * usando invH del structure tensor, y rechazo si se aleja > psz del inicio. */
void of_patch_search(const oflow_ctx *ctx, int level, int dir,
                     const float *seed_x, const float *seed_y,
                     float *Sx, float *Sy)
{
    const oflow_preset *P = &ctx->preset;
    int w = ctx->lw[level], h = ctx->lh[level];
    int psz = 8, pstr = ctx->patch_stride;
    int ws = 1 + (w - psz) / pstr, hs = 1 + (h - psz) / pstr;
    const uint8_t *I0 = dir ? ctx->I1[level] : ctx->I0[level];
    const uint8_t *I1 = dir ? ctx->I0[level] : ctx->I1[level]; /* I1 sin ext: la ext se arma abajo */
    const float *I0x = dir ? ctx->Gx1[level] : ctx->Gx[level];
    const float *I0y = dir ? ctx->Gy1[level] : ctx->Gy[level];

    /* I1 extendido con borde replicado bsz */
    int bsz = 16;
    int w_ext = w + 2 * bsz, h_ext = h + 2 * bsz;
    uint8_t *I1ext = malloc((size_t)w_ext * h_ext);
    for (int y = 0; y < h_ext; y++) {
        int sy = y - bsz; sy = sy < 0 ? 0 : (sy >= h ? h - 1 : sy);
        for (int x = 0; x < w_ext; x++) {
            int sx = x - bsz; sx = sx < 0 ? 0 : (sx >= w ? w - 1 : sx);
            I1ext[(size_t)y * w_ext + x] = I1[(size_t)sy * w + sx];
        }
    }

    const float *xx = ctx->Txx[level], *yy = ctx->Tyy[level],
                *xy = ctx->Txy[level], *xs = ctx->Txs[level], *ys = ctx->Tys[level];

    int num_iter = 2;
    int inner = P->gd_iters / num_iter;
    for (int iter = 0; iter < num_iter; iter++) {
        int dirn = iter % 2 == 0 ? 1 : -1;
        int is0 = dirn > 0 ? 0 : hs - 1, is1 = dirn > 0 ? hs : -1;
        int js0 = dirn > 0 ? 0 : ws - 1, js1 = dirn > 0 ? ws : -1;
        for (int is = is0; is != is1; is += dirn)
            for (int js = js0; js != js1; js += dirn) {
                int i0 = is * pstr, j0 = js * pstr;
                if (i0 + psz > h || j0 + psz > w) continue;
                size_t g = (size_t)is * ws + js;
                if (iter == 0) {
                    /* semilla densa del nivel grueso, muestreada en el centro del parche */
                    int cx = j0 + psz / 2, cy = i0 + psz / 2;
                    Sx[g] = seed_x[(size_t)cy * w + cx];
                    Sy[g] = seed_y[(size_t)cy * w + cx];
                }
                /* mejor candidato entre actual y vecinos (propagación espacial) */
                float best_ssd = of_patch_ssd(I0, I1ext, w, w_ext, h, i0, j0,
                                              Sx[g], Sy[g], bsz, psz, xs[g], ys[g]);
                float bx = Sx[g], by = Sy[g];
                if (dirn * js > dirn * js0) {
                    size_t gn = g - dirn;
                    float s = of_patch_ssd(I0, I1ext, w, w_ext, h, i0, j0,
                                           Sx[gn], Sy[gn], bsz, psz, xs[g], ys[g]);
                    if (s < best_ssd) { best_ssd = s; bx = Sx[gn]; by = Sy[gn]; }
                }
                if (dirn * is > dirn * is0) {
                    size_t gn = g - dirn * ws;
                    float s = of_patch_ssd(I0, I1ext, w, w_ext, h, i0, j0,
                                           Sx[gn], Sy[gn], bsz, psz, xs[g], ys[g]);
                    if (s < best_ssd) { best_ssd = s; bx = Sx[gn]; by = Sy[gn]; }
                }
                float cur_Ux = bx, cur_Uy = by;
                float detH = xx[g] * yy[g] - xy[g] * xy[g];
                if (fabsf(detH) < 1e-6f) detH = 1e-6f;
                float iH11 = yy[g] / detH, iH12 = -xy[g] / detH, iH22 = xx[g] / detH;
                /* SSD del candidato inicial (para el criterio de parada) */
                float prev = best_ssd;
                for (int t = 0; t < inner; t++) {
                    float dUx, dUy, sum_diff;
                    (void)of_gn_step(&dUx, &dUy, &sum_diff, I0, I1ext, w, w_ext, h,
                                     I0x, I0y, i0, j0, cur_Ux, cur_Uy, bsz, psz);
                    /* mean normalization (processPatchMeanNorm de OpenCV):
                     * dUx = sum(diff*I0x) - sum(diff)*x_grad_sum/n */
                    float ng = (float)psz * psz;
                    dUx -= sum_diff * xs[g] / ng;
                    dUy -= sum_diff * ys[g] / ng;
                    float dx = iH11 * dUx + iH12 * dUy;
                    float dy = iH12 * dUx + iH22 * dUy;
                    /* paso máximo por iteración: el GN puede dar saltos
                     * enormes con tensor mal condicionado; clamp a 1 px
                     * por iteración como salvavidas (OpenCV no lo necesita
                     * porque su SSD bilinear es exacto en el mínimo). */
                    if (dx > 2.0f) dx = 2.0f; if (dx < -2.0f) dx = -2.0f;
                    if (dy > 2.0f) dy = 2.0f; if (dy < -2.0f) dy = -2.0f;
                    cur_Ux -= dx; cur_Uy -= dy;
                    float ssn = of_patch_ssd(I0, I1ext, w, w_ext, h, i0, j0,
                                             cur_Ux, cur_Uy, bsz, psz, xs[g], ys[g]);
                    if (ssn >= prev) break;
                    prev = ssn;
                }
                /* rechazo si se alejó más de psz del candidato inicial */
                float ddx = cur_Ux - bx, ddy = cur_Uy - by;
                if (sqrtf(ddx*ddx + ddy*ddy) <= psz) { Sx[g] = cur_Ux; Sy[g] = cur_Uy; }
                else { Sx[g] = bx; Sy[g] = by; }
            }
    }
    free(I1ext);
}

/* ---------------- Densificación (gemelo MSL: densify) ----------------
 * Promedio ponderado de 1/max(1,|diff|) de los parches que solapan el
 * píxel; diff = I1 bilineal(x+u, y+v) - I0(x,y) del parche. */
void of_densify(const oflow_ctx *ctx, int level, int dir,
                const float *Sx, const float *Sy, float *Ux, float *Uy)
{
    int w = ctx->lw[level], h = ctx->lh[level];
    int psz = 8, pstr = ctx->patch_stride;
    int ws = 1 + (w - psz) / pstr, hs = 1 + (h - psz) / pstr;
    const uint8_t *I0 = dir ? ctx->I1[level] : ctx->I0[level];
    const uint8_t *I1 = dir ? ctx->I0[level] : ctx->I1[level];

    #pragma omp parallel for collapse(2) schedule(static)
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            /* parches que solapan (i,j): is en [ceil((i-psz+1)/pstr), floor(i/pstr)] */
            int is_lo = (i - psz + 1 + pstr - 1) / pstr; if (is_lo < 0) is_lo = 0;
            int is_hi = i / pstr; if (is_hi > hs - 1) is_hi = hs - 1;
            int js_lo = (j - psz + 1 + pstr - 1) / pstr; if (js_lo < 0) js_lo = 0;
            int js_hi = j / pstr; if (js_hi > ws - 1) js_hi = ws - 1;
            float sum_coef = 0, sum_Ux = 0, sum_Uy = 0;
            for (int is = is_lo; is <= is_hi; is++)
                for (int js = js_lo; js <= js_hi; js++) {
                    size_t g = (size_t)is * ws + js;
                    float j_m = Sx[g] + j, i_m = Sy[g] + i;
                    if (j_m < 0) j_m = 0;
                    if (j_m > w - 1.001f) j_m = w - 1.001f;
                    if (i_m < 0) i_m = 0;
                    if (i_m > h - 1.001f) i_m = h - 1.001f;
                    int j_l = (int)j_m, i_l = (int)i_m, j_u = j_l + 1, i_u = i_l + 1;
                    float dj = j_m - j_l, di = i_m - i_l;
                    float interp = (float)I1[(size_t)i_l * w + j_l] * (1 - di) * (1 - dj)
                                 + (float)I1[(size_t)i_l * w + j_u] * (1 - di) * dj
                                 + (float)I1[(size_t)i_u * w + j_l] * di * (1 - dj)
                                 + (float)I1[(size_t)i_u * w + j_u] * di * dj;
                    float diff = interp - (float)I0[(size_t)i * w + j];
                    float coef = 1.0f / (fabsf(diff) > 1.0f ? fabsf(diff) : 1.0f);
                    sum_Ux += coef * Sx[g];
                    sum_Uy += coef * Sy[g];
                    sum_coef += coef;
                }
            if (sum_coef == 0) {
                /* borde sin parches: usar el parche más cercano */
                int is = i / pstr; if (is > hs - 1) is = hs - 1;
                int js = j / pstr; if (js > ws - 1) js = ws - 1;
                size_t g = (size_t)is * ws + js;
                Ux[(size_t)i * w + j] = Sx[g];
                Uy[(size_t)i * w + j] = Sy[g];
            } else {
                Ux[(size_t)i * w + j] = sum_Ux / sum_coef;
                Uy[(size_t)i * w + j] = sum_Uy / sum_coef;
            }
        }
}

/* ---------------- Variacional Red-Black SOR (gemelo MSL: variational) ----------------
 * Simplificación del VariationalRefinement de OpenCV: mismo sistema
 * (término de color con peso delta, suavidad alpha) resuelto con
 * Gauss-Seidel rojo-negro por píxel, omega=1.0, sin término de gradiente.
 * dW = W - W0 (update alrededor del flujo denso inicial). */
/* interpolación de fase t float (gemelo MSL: interpolate).
 * Warp hacia atrás con bilinear sobre rgb0 (hacia t=1) y rgb1 (hacia t=0),
 * chequeo FB en píxeles reales, mezcla por fase. */
static void bilinear_rgb(const uint8_t *img, int w, int h, float xf, float yf, float out[3])
{
    if (xf < 0) xf = 0;
    if (xf > w - 1.001f) xf = w - 1.001f;
    if (yf < 0) yf = 0;
    if (yf > h - 1.001f) yf = h - 1.001f;
    int xl = (int)xf, yl = (int)yf, xu = xl + 1, yu = yl + 1;
    float dx = xf - xl, dy = yf - yl;
    for (int c = 0; c < 3; c++) {
        out[c] = (float)img[3 * ((size_t)yl * w + xl) + c] * (1 - dx) * (1 - dy)
               + (float)img[3 * ((size_t)yl * w + xu) + c] * dx * (1 - dy)
               + (float)img[3 * ((size_t)yu * w + xl) + c] * (1 - dx) * dy
               + (float)img[3 * ((size_t)yu * w + xu) + c] * dx * dy;
    }
}

void of_interp_pixel(const uint8_t *rgb0, const uint8_t *rgb1,
                     const float *fx, const float *fy,
                     const float *bfx, const float *bfy,
                     int x, int y, int w, int h, float t,
                     uint8_t out[3])
{
    size_t k = (size_t)y * w + x;
    /* warp hacia atrás: el contenido que llega a (x,y) a tiempo t salió
     * de a en x - t*f(x); y desde c en x - (1-t)*b(x) (b apunta 1→0,
     * dirección verificada empíricamente contra cv2.remap). */
    float xf = x - t * fx[k];
    float yf = y - t * fy[k];
    float xb = x - (1 - t) * bfx[k];
    float yb = y - (1 - t) * bfy[k];
    /* occlusiones por consistencia FB GLOBAL: |f(x) + b(x+f(x))| en px.
     * Sin gate de rango: el muestreo bilinear clampea (replicate) y el
     * chequeo de consistencia ya protege las oclusiones reales. */
    const float OCC_THR = 3.0f;
    int ok_f = 0, ok_b = 0;
    {
        int kfx = (int)(x + fx[k] + 0.5f), kfy = (int)(y + fy[k] + 0.5f);
        if (kfx >= 0 && kfy >= 0 && kfx < w && kfy < h) {
            size_t kf = (size_t)kfy * w + kfx;
            float cx = fx[k] + bfx[kf];
            float cy = fy[k] + bfy[kf];
            ok_f = sqrtf(cx * cx + cy * cy) <= OCC_THR;
        }
    }
    {
        int kbx = (int)(x + bfx[k] + 0.5f), kby = (int)(y + bfy[k] + 0.5f);
        if (kbx >= 0 && kby >= 0 && kbx < w && kby < h) {
            size_t kb = (size_t)kby * w + kbx;
            float cx = bfx[k] + fx[kb];
            float cy = bfy[k] + fy[kb];
            ok_b = sqrtf(cx * cx + cy * cy) <= OCC_THR;
        }
    }

    float pf[3], pb[3];
    bilinear_rgb(rgb0, w, h, xf, yf, pf);
    bilinear_rgb(rgb1, w, h, xb, yb, pb);
    float r, g, b;
    if (ok_f && ok_b) {
        r = (1.0f - t) * pf[0] + t * pb[0];
        g = (1.0f - t) * pf[1] + t * pb[1];
        b = (1.0f - t) * pf[2] + t * pb[2];
    } else if (ok_f) {
        r = pf[0]; g = pf[1]; b = pf[2];
    } else if (ok_b) {
        r = pb[0]; g = pb[1]; b = pb[2];
    } else {
        r = (1.0f - t) * rgb0[3*k] + t * rgb1[3*k];
        g = (1.0f - t) * rgb0[3*k+1] + t * rgb1[3*k+1];
        b = (1.0f - t) * rgb0[3*k+2] + t * rgb1[3*k+2];
    }
    out[0] = (uint8_t)(r < 0 ? 0 : (r > 255 ? 255 : r));
    out[1] = (uint8_t)(g < 0 ? 0 : (g > 255 ? 255 : g));
    out[2] = (uint8_t)(b < 0 ? 0 : (b > 255 ? 255 : b));
}

void of_interpolate(const oflow_ctx *ctx, float t, uint8_t *rgb_out)
{
    const int w = ctx->w, h = ctx->h;
    const uint8_t *rgb0 = ctx->rgb[0], *rgb1 = ctx->rgb[1];
    #pragma omp parallel for collapse(2) schedule(static)
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            uint8_t o[3];
            of_interp_pixel(rgb0, rgb1, ctx->fx, ctx->fy, ctx->bfx, ctx->bfy,
                            x, y, w, h, t, o);
            size_t k3 = 3 * ((size_t)y * w + x);
            rgb_out[k3] = o[0]; rgb_out[k3+1] = o[1]; rgb_out[k3+2] = o[2];
        }
}

/* ---------------- driver de niveles (calc de DIS) ---------------- */
static void run_level(oflow_ctx *ctx, int level, int dir)
{
    int w = ctx->lw[level], h = ctx->lh[level];
    int psz = 8, pstr = ctx->patch_stride;
    int ws = 1 + (w - psz) / pstr, hs = 1 + (h - psz) / pstr;
    size_t np = (size_t)w * h;

    /* semilla del nivel grueso: flujo denso del nivel+1 escalado x2 */
    float *seed_x = malloc(sizeof(float) * np);
    float *seed_y = malloc(sizeof(float) * np);
    if (level < ctx->levels - 1) {
        int wc = ctx->lw[level+1], hc = ctx->lh[level+1];
        const float *Sx_c = dir ? ctx->U1x[level+1] : ctx->U0x[level+1];
        const float *Sy_c = dir ? ctx->U1y[level+1] : ctx->U0y[level+1];
        #pragma omp parallel for collapse(2) schedule(static)
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) {
                int xc = x >> 1, yc = y >> 1;
                if (xc >= wc) xc = wc - 1;
                if (yc >= hc) yc = hc - 1;
                size_t kc = (size_t)yc * wc + xc;
                seed_x[(size_t)y * w + x] = 2.0f * Sx_c[kc];
                seed_y[(size_t)y * w + x] = 2.0f * Sy_c[kc];
            }
    } else {
        memset(seed_x, 0, sizeof(float) * np);
        memset(seed_y, 0, sizeof(float) * np);
    }

    /* structure tensor de I_cur (I0 de la dirección) */
    const float *Gx = dir ? ctx->Gx1[level] : ctx->Gx[level];
    const float *Gy = dir ? ctx->Gy1[level] : ctx->Gy[level];
    of_structure_tensor(Gx, Gy, w, h, psz, pstr,
                        ctx->Txx[level], ctx->Tyy[level], ctx->Txy[level],
                        ctx->Txs[level], ctx->Tys[level]);

    /* inverse search sobre la grilla de parches (con semilla densa) */
    of_patch_search(ctx, level, dir, seed_x, seed_y, ctx->Sx[level], ctx->Sy[level]);

    /* densificación */
    float *Ux = malloc(sizeof(float) * np);
    float *Uy = malloc(sizeof(float) * np);
    of_densify(ctx, level, dir, ctx->Sx[level], ctx->Sy[level], Ux, Uy);

    /* refinamiento variacional */
    int var_iters = ctx->preset.var_iters;
    if (var_iters > 0 && level >= 0) {
        /* W arranca en 0 (dW alrededor del flujo denso) */
        float *Wx = calloc(np, sizeof(float));
        float *Wy = calloc(np, sizeof(float));
        of_variational_gs(ctx, level, dir, Ux, Uy, Wx, Wy, var_iters);
        for (size_t k = 0; k < np; k++) { Ux[k] += Wx[k]; Uy[k] += Wy[k]; }
        free(Wx); free(Wy);
    }

    float *DstX = dir ? ctx->U1x[level] : ctx->U0x[level];
    float *DstY = dir ? ctx->U1y[level] : ctx->U0y[level];
    memcpy(DstX, Ux, sizeof(float) * np);
    memcpy(DstY, Uy, sizeof(float) * np);
    free(seed_x); free(seed_y); free(Ux); free(Uy);
}

void of_compute(oflow_ctx *ctx)
{
    for (int dir = 0; dir < 2; dir++)
        for (int level = ctx->levels - 1; level >= 0; level--)
            run_level(ctx, level, dir);
}

oflow_ctx *of_init(const uint8_t *rgb0, const uint8_t *rgb1,
                   int w, int h, const oflow_preset *preset)
{
    oflow_ctx *ctx = calloc(1, sizeof *ctx);
    ctx->w = w; ctx->h = h;
    ctx->preset = *preset;
    ctx->rgb[0] = rgb0; ctx->rgb[1] = rgb1;
    /* patch_stride del preset; niveles hasta lado >= 16 */
    ctx->patch_stride = preset->patch_stride;
    ctx->lw[0] = w; ctx->lh[0] = h;
    ctx->levels = 1;
    /* selectScales de OpenCV: coarsest = min(floor(log2(2w/(5*psz))),
     * floor(log2(min_side/psz))); la pirámide para ahí (no más profundo). */
    {
        int psz = 8;
        int by_width = 0;
        while ((w >> (by_width + 1)) * 2 >= 5 * psz * 2) by_width++;  /* floor(log2(2w/(5*psz))) */
        int by_side = 0;
        while ((1 << (by_side + 1)) * psz <= (w < h ? w : h)) by_side++;
        int coarsest = by_width < by_side ? by_width : by_side;
        if (coarsest < 0) coarsest = 0;
        while (ctx->levels - 1 < coarsest && ctx->levels < OF_LEVELS) {
            ctx->lw[ctx->levels] = ctx->lw[ctx->levels-1] / 2;
            ctx->lh[ctx->levels] = ctx->lh[ctx->levels-1] / 2;
            ctx->levels++;
        }
    }
    /* pirámide INTER_AREA aproximada: promedio 2x2 (float) */
    ctx->I0[0] = malloc((size_t)w * h);
    ctx->I1[0] = malloc((size_t)w * h);
    of_rgb_to_luma(rgb0, w, h, ctx->I0[0]);
    of_rgb_to_luma(rgb1, w, h, ctx->I1[0]);
    for (int l = 1; l < ctx->levels; l++) {
        size_t n = (size_t)ctx->lw[l] * ctx->lh[l];
        ctx->I0[l] = malloc(n); ctx->I1[l] = malloc(n);
        for (int y = 0; y < ctx->lh[l]; y++)
            for (int x = 0; x < ctx->lw[l]; x++) {
                ctx->I0[l][(size_t)y * ctx->lw[l] + x] =
                    (uint8_t)(of_pyramid_pixel_f(ctx->I0[l-1], ctx->lw[l-1], ctx->lh[l-1], x, y) + 0.5f);
                ctx->I1[l][(size_t)y * ctx->lw[l] + x] =
                    (uint8_t)(of_pyramid_pixel_f(ctx->I1[l-1], ctx->lw[l-1], ctx->lh[l-1], x, y) + 0.5f);
            }
    }
    /* gradientes por nivel (de I0 y de I1) */
    for (int l = 0; l < ctx->levels; l++) {
        size_t n = (size_t)ctx->lw[l] * ctx->lh[l];
        int w_l = ctx->lw[l], h_l = ctx->lh[l];
        ctx->Gx[l] = malloc(sizeof(float) * n); ctx->Gy[l] = malloc(sizeof(float) * n);
        ctx->Gx1[l] = malloc(sizeof(float) * n); ctx->Gy1[l] = malloc(sizeof(float) * n);
        of_gradients(ctx->I0[l], w_l, h_l, ctx->Gx[l], ctx->Gy[l]);
        of_gradients(ctx->I1[l], w_l, h_l, ctx->Gx1[l], ctx->Gy1[l]);
        /* buffers de grilla de parches */
        int psz = 8, pstr = ctx->patch_stride;
        int ws = 1 + (w_l - psz) / pstr, hs = 1 + (h_l - psz) / pstr;
        if (ws < 1) ws = 1; if (hs < 1) hs = 1;
        size_t ng = (size_t)ws * hs;
        ctx->Sx[l] = malloc(sizeof(float) * ng); ctx->Sy[l] = malloc(sizeof(float) * ng);
        ctx->Txx[l] = malloc(sizeof(float) * ng); ctx->Tyy[l] = malloc(sizeof(float) * ng);
        ctx->Txy[l] = malloc(sizeof(float) * ng); ctx->Txs[l] = malloc(sizeof(float) * ng);
        ctx->Tys[l] = malloc(sizeof(float) * ng);
        ctx->U0x[l] = malloc(sizeof(float) * n); ctx->U0y[l] = malloc(sizeof(float) * n);
        ctx->U1x[l] = malloc(sizeof(float) * n); ctx->U1y[l] = malloc(sizeof(float) * n);
    }
    size_t np = (size_t)w * h;
    ctx->fx  = malloc(sizeof(float) * np); ctx->fy  = malloc(sizeof(float) * np);
    ctx->bfx = malloc(sizeof(float) * np); ctx->bfy = malloc(sizeof(float) * np);
    return ctx;
}

void of_free(oflow_ctx *ctx)
{
    if (!ctx) return;
    for (int l = 0; l < ctx->levels; l++) {
        free(ctx->I0[l]); free(ctx->I1[l]);
        free(ctx->Gx[l]); free(ctx->Gy[l]); free(ctx->Gx1[l]); free(ctx->Gy1[l]);
        free(ctx->Sx[l]); free(ctx->Sy[l]);
        free(ctx->Txx[l]); free(ctx->Tyy[l]); free(ctx->Txy[l]);
        free(ctx->Txs[l]); free(ctx->Tys[l]);
        free(ctx->U0x[l]); free(ctx->U0y[l]); free(ctx->U1x[l]); free(ctx->U1y[l]);
    }
    free(ctx->fx); free(ctx->fy); free(ctx->bfx); free(ctx->bfy);
    free(ctx);
}

/* ---------------- Variacional Red-Black GS real (of_variational_gs) ----------------
 * Sistema de Kroeger/OpenCV simplificado al término de color:
 *   min_W  sum rho(Iz + Ix du + Iy dv) + alpha |grad(u+v)|^2
 * resuelto por Gauss-Seidel rojo-negro con omega=1 (SOR sin relajación):
 *   du = (delta*Ix*(-Iz) /(Ix^2+Iy^2+zeta^2)*... aproximado con pesos
 *   w = delta/ sqrt((Iz+Ix du+Iy dv)^2/derivNorm + eps^2)/derivNorm
 * como en ComputeDataTerm, más suavidad con los 4 vecinos. */
void of_variational_gs(const oflow_ctx *ctx, int level, int dir,
                       const float *Ux0, const float *Uy0,
                       float *Wx, float *Wy, int fixed_iters)
{
    int w = ctx->lw[level], h = ctx->lh[level];
    const uint8_t *I0 = dir ? ctx->I1[level] : ctx->I0[level];
    const uint8_t *I1 = dir ? ctx->I0[level] : ctx->I1[level];
    const float alpha = 20.0f, delta = 5.0f;
    const float zeta2 = 0.1f * 0.1f, eps2 = 0.001f * 0.001f;
    size_t np = (size_t)w * h;
    float *Ix = malloc(sizeof(float) * np);
    float *Iy = malloc(sizeof(float) * np);
    float *Iz = malloc(sizeof(float) * np);

    for (int fp = 0; fp < fixed_iters; fp++) {
        /* warp y residuo sobre el flujo total (U0+W) */
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) {
                size_t k = (size_t)y * w + x;
                float u = Ux0[k] + Wx[k], v = Uy0[k] + Wy[k];
                float xf = x + u, yf = y + v;
                if (xf < 0) xf = 0;
                if (xf > w - 1.001f) xf = w - 1.001f;
                if (yf < 0) yf = 0;
                if (yf > h - 1.001f) yf = h - 1.001f;
                int xl = (int)xf, yl = (int)yf, xu = xl + 1, yu = yl + 1;
                float dx = xf - xl, dy = yf - yl;
                float wI = (float)I1[(size_t)yl * w + xl] * (1 - dy) * (1 - dx)
                         + (float)I1[(size_t)yl * w + xu] * (1 - dy) * dx
                         + (float)I1[(size_t)yu * w + xl] * dy * (1 - dx)
                         + (float)I1[(size_t)yu * w + xu] * dy * dx;
                Iz[k] = wI - (float)I0[k];
            }
        /* derivadas del promedio (I0 + warpedI1)/2 con bordes replicados */
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) {
                size_t k = (size_t)y * w + x;
                float u = Ux0[k] + Wx[k], v = Uy0[k] + Wy[k];
                /* promedio de los valores en x±1 con warp propio */
                float s_warp = 0;
                for (int s = -1; s <= 1; s += 2) {
                    int xx = x + s; if (xx < 0) xx = 0; if (xx > w - 1) xx = w - 1;
                    float xf = xx + u, yf = y + v;
                    if (xf < 0) xf = 0; if (xf > w - 1.001f) xf = w - 1.001f;
                    if (yf < 0) yf = 0; if (yf > h - 1.001f) yf = h - 1.001f;
                    int xl = (int)xf, yl = (int)yf;
                    int xu2 = xl + 1 < w ? xl + 1 : w - 1, yu2 = yl + 1 < h ? yl + 1 : h - 1;
                    float dx = xf - xl, dy = yf - yl;
                    s_warp += s * ((float)I1[(size_t)yl * w + xl] * (1 - dy) * (1 - dx)
                                 + (float)I1[(size_t)yl * w + xu2] * (1 - dy) * dx
                                 + (float)I1[(size_t)yu2 * w + xl] * dy * (1 - dx)
                                 + (float)I1[(size_t)yu2 * w + xu2] * dy * dx);
                }
                Ix[k] = 0.5f * s_warp;
                float s_warp_y = 0;
                for (int s = -1; s <= 1; s += 2) {
                    int yy = y + s; if (yy < 0) yy = 0; if (yy > h - 1) yy = h - 1;
                    float xf = x + u, yf = yy + v;
                    if (xf < 0) xf = 0; if (xf > w - 1.001f) xf = w - 1.001f;
                    if (yf < 0) yf = 0; if (yf > h - 1.001f) yf = h - 1.001f;
                    int xl = (int)xf, yl = (int)yf;
                    int xu2 = xl + 1 < w ? xl + 1 : w - 1, yu2 = yl + 1 < h ? yl + 1 : h - 1;
                    float dx = xf - xl, dy = yf - yl;
                    s_warp_y += s * ((float)I1[(size_t)yl * w + xl] * (1 - dy) * (1 - dx)
                                   + (float)I1[(size_t)yl * w + xu2] * (1 - dy) * dx
                                   + (float)I1[(size_t)yu2 * w + xl] * dy * (1 - dx)
                                   + (float)I1[(size_t)yu2 * w + xu2] * dy * dx);
                }
                Iy[k] = 0.5f * s_warp_y;
            }

        /* Red-Black Gauss-Seidel (SOR omega=1) */
        for (int pass = 0; pass < 2; pass++) {
            for (int y = pass; y < h; y += 2)
                for (int x = pass; x < w; x += 2) {
                    size_t k = (size_t)y * w + x;
                    float du = Wx[k], dv = Wy[k];
                    float dnorm = Ix[k] * Ix[k] + Iy[k] * Iy[k] + zeta2;
                    float Ik1z = Iz[k] + Ix[k] * du + Iy[k] * dv;
                    float weight = (delta / sqrtf(Ik1z * Ik1z / dnorm + eps2)) / dnorm;
                    float a11 = weight * Ix[k] * Ix[k] + zeta2 + 4.0f * alpha;
                    float a12 = weight * Ix[k] * Iy[k];
                    float a22 = weight * Iy[k] * Iy[k] + zeta2 + 4.0f * alpha;
                    float b1 = -weight * Iz[k] * Ix[k];
                    float b2 = -weight * Iz[k] * Iy[k];
                    /* vecinos con bordes replicados */
                    float sigma_u = 0, sigma_v = 0;
                    int xl = x > 0 ? x - 1 : 0, xr = x < w - 1 ? x + 1 : w - 1;
                    int yu = y > 0 ? y - 1 : 0, yd = y < h - 1 ? y + 1 : h - 1;
                    sigma_u += Wx[(size_t)y * w + xl] + Wx[(size_t)y * w + xr]
                             + Wx[(size_t)yu * w + x] + Wx[(size_t)yd * w + x];
                    sigma_v += Wy[(size_t)y * w + xl] + Wy[(size_t)y * w + xr]
                             + Wy[(size_t)yu * w + x] + Wy[(size_t)yd * w + x];
                    float det = a11 * a22 - a12 * a12;
                    if (fabsf(det) < 1e-9f) det = 1e-9f;
                    float n1 = b1 + alpha * sigma_u, n2 = b2 + alpha * sigma_v;
                    Wx[k] = (a22 * n1 - a12 * n2) / det;
                    Wy[k] = (a11 * n2 - a12 * n1) / det;
                }
        }
    }
    free(Ix); free(Iy); free(Iz);
}
