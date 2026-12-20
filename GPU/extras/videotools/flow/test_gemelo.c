/* test_gemelo.c — C twins of every stage, checked against independent
 * double-precision references.  Tolerance is 1e-3 absolute (relative
 * for SSD/GN terms), interpolation in uint8 is 1 ulp. */
#include "oflow.h"
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>

static int fails;
static double dmax(double a, double b) { return a > b ? a : b; }

#define CHECK(cond, name, val, tol) do { \
    if (!(cond)) { printf("FAIL %-16s maxerr=%.3g tol=%.3g\n", name, val, tol); fails++; } \
    else printf("OK   %-16s maxerr=%.3g tol=%.3g\n", name, val, tol); \
} while (0)

static float ref_pyramid(const uint8_t *src, int sw, int sh, int x, int y)
{
    int x2 = 2 * x, y2 = 2 * y;
    int x1 = x2 + 1 < sw ? x2 + 1 : sw - 1;
    int y1 = y2 + 1 < sh ? y2 + 1 : sh - 1;
    return (float)((src[(size_t)y2 * sw + x2] + src[(size_t)y2 * sw + x1]
                  + src[(size_t)y1 * sw + x2] + src[(size_t)y1 * sw + x1]) / 4.0);
}

static void ref_grad(const uint8_t *I, int w, int h, float *gx, float *gy)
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

static void ref_structure(const float *gx, const float *gy, int w, int h,
                          int psz, int pstr, float *xx, float *yy, float *xy,
                          float *xs, float *ys)
{
    int ws = 1 + (w - psz) / pstr, hs = 1 + (h - psz) / pstr;
    for (int is = 0; is < hs; is++)
        for (int js = 0; js < ws; js++) {
            int i0 = is * pstr, j0 = js * pstr;
            double sxx = 0, syy = 0, sxy = 0, sx = 0, sy = 0;
            for (int i = 0; i < psz; i++)
                for (int j = 0; j < psz; j++) {
                    size_t k = (size_t)(i0 + i) * w + (j0 + j);
                    double X = gx[k], Y = gy[k];
                    sxx += X * X; syy += Y * Y; sxy += X * Y; sx += X; sy += Y;
                }
            size_t g = (size_t)is * ws + js;
            xx[g] = (float)sxx; yy[g] = (float)syy; xy[g] = (float)sxy;
            xs[g] = (float)sx; ys[g] = (float)sy;
        }
}

static void ref_gn(double *dUx, double *dUy, double *sd, double *sd2,
                   const uint8_t *I0, const uint8_t *I1ext, int w, int w_ext, int h,
                   const float *I0x, const float *I0y, int i0, int j0,
                   double ux, double uy, int bsz, int psz)
{
    double i_I1 = i0 + uy + bsz, j_I1 = j0 + ux + bsz;
    double lo = (bsz - psz + 1) > 0 ? (bsz - psz + 1) : 0;
    double ihi = bsz + (double)h - 1.0 - psz, jhi = bsz + (double)w - 1.0 - psz;
    if (i_I1 < lo) i_I1 = lo; if (i_I1 > ihi) i_I1 = ihi;
    if (j_I1 < lo) j_I1 = lo; if (j_I1 > jhi) j_I1 = jhi;
    double di = i_I1 - floor(i_I1), dj = j_I1 - floor(j_I1);
    double w11 = di * dj, w10 = di * (1 - dj), w01 = (1 - di) * dj, w00 = (1 - di) * (1 - dj);
    int ii = (int)i_I1, jj = (int)j_I1;
    double a = 0, b = 0, c = 0, d = 0;
    for (int i = 0; i < psz; i++)
        for (int j = 0; j < psz; j++) {
            size_t k = (size_t)(i0 + i) * w + (j0 + j);
            double p1 = I1ext[(size_t)(ii + i) * w_ext + jj + j];
            double diff = w00 * p1
                        + w01 * I1ext[(size_t)(ii + i) * w_ext + jj + j + 1]
                        + w10 * I1ext[(size_t)(ii + i + 1) * w_ext + jj + j]
                        + w11 * I1ext[(size_t)(ii + i + 1) * w_ext + jj + j + 1]
                        - I0[k];
            a += diff; b += diff * diff; c += diff * I0x[k]; d += diff * I0y[k];
        }
    *dUx = c; *dUy = d; *sd = a; *sd2 = b;
}

static double ref_ssd(const uint8_t *I0, const uint8_t *I1ext, int w, int w_ext, int h,
                      int i0, int j0, double ux, double uy, int bsz, int psz)
{
    double dUx, dUy, sd, sd2;
    double tmp = 0;
    /* reuse gn sums without gradients */
    double i_I1 = i0 + uy + bsz, j_I1 = j0 + ux + bsz;
    double lo = (bsz - psz + 1) > 0 ? (bsz - psz + 1) : 0;
    double ihi = bsz + (double)h - 1.0 - psz, jhi = bsz + (double)w - 1.0 - psz;
    if (i_I1 < lo) i_I1 = lo; if (i_I1 > ihi) i_I1 = ihi;
    if (j_I1 < lo) j_I1 = lo; if (j_I1 > jhi) j_I1 = jhi;
    double di = i_I1 - floor(i_I1), dj = j_I1 - floor(j_I1);
    double w11 = di * dj, w10 = di * (1 - dj), w01 = (1 - di) * dj, w00 = (1 - di) * (1 - dj);
    int ii = (int)i_I1, jj = (int)j_I1;
    double a = 0, b = 0;
    for (int i = 0; i < psz; i++)
        for (int j = 0; j < psz; j++) {
            double p1 = I1ext[(size_t)(ii + i) * w_ext + jj + j];
            double diff = w00 * p1
                        + w01 * I1ext[(size_t)(ii + i) * w_ext + jj + j + 1]
                        + w10 * I1ext[(size_t)(ii + i + 1) * w_ext + jj + j]
                        + w11 * I1ext[(size_t)(ii + i + 1) * w_ext + jj + j + 1]
                        - I0[(size_t)(i0 + i) * w + j0 + j];
            a += diff; b += diff * diff;
        }
    (void)dUx; (void)dUy; (void)sd; (void)sd2; (void)tmp;
    double n = (double)psz * psz;
    return b - a * a / n;
}

static void ref_densify_px(const uint8_t *I0, const uint8_t *I1,
                           const float *Sx, const float *Sy, int w, int h,
                           int pstr, int i, int j, float *ux, float *uy)
{
    int psz = 8;
    int ws = 1 + (w - psz) / pstr, hs = 1 + (h - psz) / pstr;
    int is_lo = (i - psz + 1 + pstr - 1) / pstr; if (is_lo < 0) is_lo = 0;
    int is_hi = i / pstr; if (is_hi > hs - 1) is_hi = hs - 1;
    int js_lo = (j - psz + 1 + pstr - 1) / pstr; if (js_lo < 0) js_lo = 0;
    int js_hi = j / pstr; if (js_hi > ws - 1) js_hi = ws - 1;
    double sc = 0, su = 0, sv = 0;
    for (int is = is_lo; is <= is_hi; is++)
        for (int js = js_lo; js <= js_hi; js++) {
            size_t g = (size_t)is * ws + js;
            double jm = Sx[g] + j, im = Sy[g] + i;
            if (jm < 0) jm = 0; if (jm > w - 1.001) jm = w - 1.001;
            if (im < 0) im = 0; if (im > h - 1.001) im = h - 1.001;
            int jl = (int)jm, il = (int)im;
            double dj = jm - jl, di = im - il;
            double interp = I1[(size_t)il * w + jl] * (1 - di) * (1 - dj)
                          + I1[(size_t)il * w + jl + 1] * (1 - di) * dj
                          + I1[(size_t)(il + 1) * w + jl] * di * (1 - dj)
                          + I1[(size_t)(il + 1) * w + jl + 1] * di * dj;
            double diff = interp - I0[(size_t)i * w + j];
            double coef = 1.0 / (fabs(diff) > 1.0 ? fabs(diff) : 1.0);
            su += coef * Sx[g]; sv += coef * Sy[g]; sc += coef;
        }
    if (sc == 0) { *ux = 0; *uy = 0; return; }
    *ux = (float)(su / sc); *uy = (float)(sv / sc);
}

static void ref_var(const uint8_t *I0, const uint8_t *I1,
                    const float *Ux0, const float *Uy0,
                    const float *Wx0, const float *Wy0,
                    float *Wx, float *Wy, int w, int h)
{
    double alpha = 20.0, delta = 5.0, zeta2 = 0.1 * 0.1, eps2 = 0.001 * 0.001;
    size_t np = (size_t)w * h;
    double *Ix = malloc(sizeof(double) * np), *Iy = malloc(sizeof(double) * np);
    double *Iz = malloc(sizeof(double) * np);
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            size_t k = (size_t)y * w + x;
            double u = Ux0[k] + Wx0[k], v = Uy0[k] + Wy0[k];
            double xf = x + u, yf = y + v;
            if (xf < 0) xf = 0; if (xf > w - 1.001) xf = w - 1.001;
            if (yf < 0) yf = 0; if (yf > h - 1.001) yf = h - 1.001;
            int xl = (int)xf, yl = (int)yf, xu = xl + 1, yu = yl + 1;
            double dx = xf - xl, dy = yf - yl;
            double wi = I1[(size_t)yl * w + xl] * (1 - dy) * (1 - dx)
                      + I1[(size_t)yl * w + xu] * (1 - dy) * dx
                      + I1[(size_t)yu * w + xl] * dy * (1 - dx)
                      + I1[(size_t)yu * w + xu] * dy * dx;
            Iz[k] = wi - I0[k];
        }
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            size_t k = (size_t)y * w + x;
            double u = Ux0[k] + Wx0[k], v = Uy0[k] + Wy0[k];
            double sw = 0;
            for (int s = -1; s <= 1; s += 2) {
                int xx = x + s; if (xx < 0) xx = 0; if (xx > w - 1) xx = w - 1;
                double xf = xx + u, yf = y + v;
                if (xf < 0) xf = 0; if (xf > w - 1.001) xf = w - 1.001;
                if (yf < 0) yf = 0; if (yf > h - 1.001) yf = h - 1.001;
                int xl = (int)xf, yl = (int)yf;
                int xu = xl + 1 < w ? xl + 1 : w - 1, yu = yl + 1 < h ? yl + 1 : h - 1;
                double dx = xf - xl, dy = yf - yl;
                sw += s * (I1[(size_t)yl * w + xl] * (1 - dy) * (1 - dx)
                         + I1[(size_t)yl * w + xu] * (1 - dy) * dx
                         + I1[(size_t)yu * w + xl] * dy * (1 - dx)
                         + I1[(size_t)yu * w + xu] * dy * dx);
            }
            Ix[k] = 0.5 * sw;
            double swy = 0;
            for (int s = -1; s <= 1; s += 2) {
                int yy = y + s; if (yy < 0) yy = 0; if (yy > h - 1) yy = h - 1;
                double xf = x + u, yf = yy + v;
                if (xf < 0) xf = 0; if (xf > w - 1.001) xf = w - 1.001;
                if (yf < 0) yf = 0; if (yf > h - 1.001) yf = h - 1.001;
                int xl = (int)xf, yl = (int)yf;
                int xu = xl + 1 < w ? xl + 1 : w - 1, yu = yl + 1 < h ? yl + 1 : h - 1;
                double dx = xf - xl, dy = yf - yl;
                swy += s * (I1[(size_t)yl * w + xl] * (1 - dy) * (1 - dx)
                          + I1[(size_t)yl * w + xu] * (1 - dy) * dx
                          + I1[(size_t)yu * w + xl] * dy * (1 - dx)
                          + I1[(size_t)yu * w + xu] * dy * dx);
            }
            Iy[k] = 0.5 * swy;
        }
    memcpy(Wx, Wx0, sizeof(float) * np);
    memcpy(Wy, Wy0, sizeof(float) * np);
    for (int pass = 0; pass < 2; pass++)
        for (int y = pass; y < h; y += 2)
            for (int x = pass; x < w; x += 2) {
                size_t k = (size_t)y * w + x;
                double du = Wx[k], dv = Wy[k];
                double dnorm = Ix[k] * Ix[k] + Iy[k] * Iy[k] + zeta2;
                double Ik1z = Iz[k] + Ix[k] * du + Iy[k] * dv;
                double weight = (delta / sqrt(Ik1z * Ik1z / dnorm + eps2)) / dnorm;
                double a11 = weight * Ix[k] * Ix[k] + zeta2 + 4.0 * alpha;
                double a12 = weight * Ix[k] * Iy[k];
                double a22 = weight * Iy[k] * Iy[k] + zeta2 + 4.0 * alpha;
                double b1 = -weight * Iz[k] * Ix[k], b2 = -weight * Iz[k] * Iy[k];
                int xl = x > 0 ? x - 1 : 0, xr = x < w - 1 ? x + 1 : w - 1;
                int yu = y > 0 ? y - 1 : 0, yd = y < h - 1 ? y + 1 : h - 1;
                double su = Wx[(size_t)y * w + xl] + Wx[(size_t)y * w + xr]
                          + Wx[(size_t)yu * w + x] + Wx[(size_t)yd * w + x];
                double sv = Wy[(size_t)y * w + xl] + Wy[(size_t)y * w + xr]
                          + Wy[(size_t)yu * w + x] + Wy[(size_t)yd * w + x];
                double det = a11 * a22 - a12 * a12;
                if (fabs(det) < 1e-9) det = 1e-9;
                double n1 = b1 + alpha * su, n2 = b2 + alpha * sv;
                Wx[k] = (float)((a22 * n1 - a12 * n2) / det);
                Wy[k] = (float)((a11 * n2 - a12 * n1) / det);
            }
    free(Ix); free(Iy); free(Iz);
}

static double ref_interp_px(const uint8_t *rgb0, const uint8_t *rgb1,
                            const float *fx, const float *fy,
                            const float *bfx, const float *bfy,
                            int w, int h, double t, int x, int y, double o[3])
{
    size_t k = (size_t)y * w + x;
    double xf = x - t * fx[k], yf = y - t * fy[k];
    double xb = x - (1 - t) * bfx[k], yb = y - (1 - t) * bfy[k];
    double thr = 3.0;
    int ok_f = 0, ok_b = 0;
    {
        int kfx = (int)(x + fx[k] + 0.5), kfy = (int)(y + fy[k] + 0.5);
        if (kfx >= 0 && kfy >= 0 && kfx < w && kfy < h) {
            size_t kf = (size_t)kfy * w + kfx;
            double cx = fx[k] + bfx[kf], cy = fy[k] + bfy[kf];
            ok_f = sqrt(cx * cx + cy * cy) <= thr;
        }
    }
    {
        int kbx = (int)(x + bfx[k] + 0.5), kby = (int)(y + bfy[k] + 0.5);
        if (kbx >= 0 && kby >= 0 && kbx < w && kby < h) {
            size_t kb = (size_t)kby * w + kbx;
            double cx = bfx[k] + fx[kb], cy = bfy[k] + fy[kb];
            ok_b = sqrt(cx * cx + cy * cy) <= thr;
        }
    }
    double pf[3], pb[3];
    double sx = xf, sy = yf, tx = xb, ty = yb;
    if (sx < 0) sx = 0; if (sx > w - 1.001) sx = w - 1.001;
    if (sy < 0) sy = 0; if (sy > h - 1.001) sy = h - 1.001;
    if (tx < 0) tx = 0; if (tx > w - 1.001) tx = w - 1.001;
    if (ty < 0) ty = 0; if (ty > h - 1.001) ty = h - 1.001;
    int sxl = (int)sx, syl = (int)sy, txl = (int)tx, tyl = (int)ty;
    double dsx = sx - sxl, dsy = sy - syl, dtx = tx - txl, dty = ty - tyl;
    for (int c = 0; c < 3; c++) {
        pf[c] = rgb0[3 * ((size_t)syl * w + sxl) + c] * (1 - dsx) * (1 - dsy)
              + rgb0[3 * ((size_t)syl * w + sxl + 1) + c] * dsx * (1 - dsy)
              + rgb0[3 * ((size_t)(syl + 1) * w + sxl) + c] * (1 - dsx) * dsy
              + rgb0[3 * ((size_t)(syl + 1) * w + sxl + 1) + c] * dsx * dsy;
        pb[c] = rgb1[3 * ((size_t)tyl * w + txl) + c] * (1 - dtx) * (1 - dty)
              + rgb1[3 * ((size_t)tyl * w + txl + 1) + c] * dtx * (1 - dty)
              + rgb1[3 * ((size_t)(tyl + 1) * w + txl) + c] * (1 - dtx) * dty
              + rgb1[3 * ((size_t)(tyl + 1) * w + txl + 1) + c] * dtx * dty;
    }
    for (int c = 0; c < 3; c++) {
        double r;
        if (ok_f && ok_b) r = (1 - t) * pf[c] + t * pb[c];
        else if (ok_f) r = pf[c];
        else if (ok_b) r = pb[c];
        else r = (1 - t) * rgb0[3 * k + c] + t * rgb1[3 * k + c];
        o[c] = r < 0 ? 0 : (r > 255 ? 255 : r);
    }
    return 0;
}

static double drand(unsigned *s) { *s = *s * 1664525u + 1013904223u; return (*s >> 8) / 16777216.0; }

int main(void)
{
    unsigned seed = 7;
    int w = 64, h = 48;
    size_t np = (size_t)w * h;
    uint8_t *I0 = malloc(np), *I1 = malloc(np);
    for (size_t k = 0; k < np; k++) { I0[k] = (uint8_t)(drand(&seed) * 255); I1[k] = (uint8_t)(drand(&seed) * 255); }

    /* 1) luma */
    uint8_t *rgb = malloc(np * 3), *lum = malloc(np);
    for (size_t k = 0; k < np * 3; k++) rgb[k] = (uint8_t)(drand(&seed) * 255);
    of_rgb_to_luma(rgb, w, h, lum);
    double err = 0;
    for (size_t k = 0; k < np; k++) {
        int y = (77 * rgb[3*k] + 150 * rgb[3*k+1] + 29 * rgb[3*k+2]) >> 8;
        if (y > 255) y = 255;
        err = dmax(err, fabs((double)lum[k] - y));
    }
    CHECK(err == 0, "luma", err, 0);

    /* 2) pyramid */
    err = 0;
    for (int y = 0; y < h / 2; y++)
        for (int x = 0; x < w / 2; x++)
            err = dmax(err, fabs(of_pyramid_pixel_f(I0, w, h, x, y) - ref_pyramid(I0, w, h, x, y)));
    CHECK(err <= 1e-6, "pyramid", err, 1e-6);

    /* 3) gradients + structure tensor */
    float *gx = malloc(sizeof(float) * np), *gy = malloc(sizeof(float) * np);
    float *rgx = malloc(sizeof(float) * np), *rgy = malloc(sizeof(float) * np);
    of_gradients(I0, w, h, gx, gy);
    ref_grad(I0, w, h, rgx, rgy);
    err = 0;
    for (size_t k = 0; k < np; k++) {
        err = dmax(err, fabs(gx[k] - rgx[k]));
        err = dmax(err, fabs(gy[k] - rgy[k]));
    }
    CHECK(err == 0, "gradients", err, 0);
    int psz = 8, pstr = 4;
    int ws = 1 + (w - psz) / pstr, hs = 1 + (h - psz) / pstr;
    size_t ng = (size_t)ws * hs;
    float *xx = malloc(sizeof(float) * ng), *yy = malloc(sizeof(float) * ng);
    float *xy = malloc(sizeof(float) * ng), *xs = malloc(sizeof(float) * ng), *ys = malloc(sizeof(float) * ng);
    float *rxx = malloc(sizeof(float) * ng), *ryy = malloc(sizeof(float) * ng);
    float *rxy = malloc(sizeof(float) * ng), *rxs = malloc(sizeof(float) * ng), *rys = malloc(sizeof(float) * ng);
    of_structure_tensor(gx, gy, w, h, psz, pstr, xx, yy, xy, xs, ys);
    ref_structure(gx, gy, w, h, psz, pstr, rxx, ryy, rxy, rxs, rys);
    err = 0;
    for (size_t g = 0; g < ng; g++) {
        err = dmax(err, fabs(xx[g] - rxx[g]));
        err = dmax(err, fabs(yy[g] - ryy[g]));
        err = dmax(err, fabs(xy[g] - rxy[g]));
        err = dmax(err, fabs(xs[g] - rxs[g]));
        err = dmax(err, fabs(ys[g] - rys[g]));
    }
    CHECK(err <= 1e-3, "structure", err, 1e-3);

    /* 4) extended frame + SSD + GN */
    int bsz = 16, w_ext = w + 2 * bsz, h_ext = h + 2 * bsz;
    uint8_t *I1ext = malloc((size_t)w_ext * h_ext);
    for (int y = 0; y < h_ext; y++) {
        int sy = y - bsz; sy = sy < 0 ? 0 : (sy >= h ? h - 1 : sy);
        for (int x = 0; x < w_ext; x++) {
            int sx = x - bsz; sx = sx < 0 ? 0 : (sx >= w ? w - 1 : sx);
            I1ext[(size_t)y * w_ext + x] = I1[(size_t)sy * w + sx];
        }
    }
    double rel = 0, abserr = 0;
    for (int test = 0; test < 200; test++) {
        int i0 = (int)(drand(&seed) * (h - psz));
        int j0 = (int)(drand(&seed) * (w - psz));
        float ux = (float)((drand(&seed) * 2 - 1) * 5);
        float uy = (float)((drand(&seed) * 2 - 1) * 5);
        float a = of_patch_ssd(I0, I1ext, w, w_ext, h, i0, j0, ux, uy, bsz, psz, 0, 0);
        double b = ref_ssd(I0, I1ext, w, w_ext, h, i0, j0, ux, uy, bsz, psz);
        double d = fabs(a - b);
        abserr = dmax(abserr, d);
        rel = dmax(rel, d / dmax(1.0, fabs(b)));
    }
    CHECK(rel <= 1e-3, "patch_ssd(rel)", rel, 1e-3);
    printf("     patch_ssd max abs %.3g\n", abserr);

    rel = 0;
    for (int test = 0; test < 200; test++) {
        int i0 = (int)(drand(&seed) * (h - psz));
        int j0 = (int)(drand(&seed) * (w - psz));
        float ux = (float)((drand(&seed) * 2 - 1) * 5);
        float uy = (float)((drand(&seed) * 2 - 1) * 5);
        float dUx, dUy, sd, ssd;
        ssd = of_gn_step(&dUx, &dUy, &sd, I0, I1ext, w, w_ext, h, gx, gy, i0, j0, ux, uy, bsz, psz);
        double rdUx, rdUy, rsd, rssd;
        ref_gn(&rdUx, &rdUy, &rsd, &rssd, I0, I1ext, w, w_ext, h, gx, gy, i0, j0, ux, uy, bsz, psz);
        rel = dmax(rel, fabs(dUx - rdUx) / dmax(1.0, fabs(rdUx)));
        rel = dmax(rel, fabs(dUy - rdUy) / dmax(1.0, fabs(rdUy)));
        rel = dmax(rel, fabs(sd - rsd) / dmax(1.0, fabs(rsd)));
        rel = dmax(rel, fabs(ssd - rssd) / dmax(1.0, fabs(rssd)));
    }
    CHECK(rel <= 1e-3, "gn_step(rel)", rel, 1e-3);

    /* 5) densify */
    oflow_ctx ctx;
    memset(&ctx, 0, sizeof ctx);
    ctx.w = w; ctx.h = h; ctx.patch_stride = pstr; ctx.levels = 1;
    ctx.lw[0] = w; ctx.lh[0] = h; ctx.I0[0] = I0; ctx.I1[0] = I1;
    float *Sx = malloc(sizeof(float) * ng), *Sy = malloc(sizeof(float) * ng);
    for (size_t g = 0; g < ng; g++) {
        Sx[g] = (float)(drand(&seed) * 2 - 1) * 3;
        Sy[g] = (float)(drand(&seed) * 2 - 1) * 3;
    }
    float *Ux = malloc(sizeof(float) * np), *Uy = malloc(sizeof(float) * np);
    of_densify(&ctx, 0, 0, Sx, Sy, Ux, Uy);
    err = 0;
    for (int test = 0; test < 400; test++) {
        int i = (int)(drand(&seed) * h), j = (int)(drand(&seed) * w);
        float rx, ry;
        ref_densify_px(I0, I1, Sx, Sy, w, h, pstr, i, j, &rx, &ry);
        err = dmax(err, fabs(Ux[(size_t)i * w + j] - rx));
        err = dmax(err, fabs(Uy[(size_t)i * w + j] - ry));
    }
    CHECK(err <= 1e-3, "densify", err, 1e-3);

    /* 6) variational one fixed iteration */
    float *U0x = malloc(sizeof(float) * np), *U0y = malloc(sizeof(float) * np);
    float *W0x = malloc(sizeof(float) * np), *W0y = malloc(sizeof(float) * np);
    float *Wx = malloc(sizeof(float) * np), *Wy = malloc(sizeof(float) * np);
    float *RWx = malloc(sizeof(float) * np), *RWy = malloc(sizeof(float) * np);
    for (size_t k = 0; k < np; k++) {
        U0x[k] = (float)(drand(&seed) * 2 - 1) * 3;
        U0y[k] = (float)(drand(&seed) * 2 - 1) * 3;
        W0x[k] = (float)(drand(&seed) * 2 - 1) * 0.2;
        W0y[k] = (float)(drand(&seed) * 2 - 1) * 0.2;
    }
    memcpy(Wx, W0x, sizeof(float) * np);
    memcpy(Wy, W0y, sizeof(float) * np);
    of_variational_gs(&ctx, 0, 0, U0x, U0y, Wx, Wy, 1);
    ref_var(I0, I1, U0x, U0y, W0x, W0y, RWx, RWy, w, h);
    rel = 0;
    for (size_t k = 0; k < np; k++) {
        rel = dmax(rel, fabs(Wx[k] - RWx[k]) / dmax(1.0, fabs(RWx[k])));
        rel = dmax(rel, fabs(Wy[k] - RWy[k]) / dmax(1.0, fabs(RWy[k])));
    }
    CHECK(rel <= 1e-3, "variational", rel, 1e-3);

    /* 7) interpolation at several phases */
    uint8_t *rgb0 = malloc(np * 3), *rgb1 = malloc(np * 3);
    for (size_t k = 0; k < np * 3; k++) { rgb0[k] = (uint8_t)(drand(&seed) * 255); rgb1[k] = (uint8_t)(drand(&seed) * 255); }
    float *fx = malloc(sizeof(float) * np), *fy = malloc(sizeof(float) * np);
    float *bfx = malloc(sizeof(float) * np), *bfy = malloc(sizeof(float) * np);
    for (size_t k = 0; k < np; k++) {
        fx[k] = (float)(drand(&seed) * 2 - 1) * 6;
        fy[k] = (float)(drand(&seed) * 2 - 1) * 6;
        bfx[k] = (float)(drand(&seed) * 2 - 1) * 6;
        bfy[k] = (float)(drand(&seed) * 2 - 1) * 6;
    }
    err = 0;
    float ts[4] = {0.0f, 0.25f, 0.5f, 0.75f};
    for (int ti = 0; ti < 4; ti++)
        for (int test = 0; test < 200; test++) {
            int x = (int)(drand(&seed) * w), y = (int)(drand(&seed) * h);
            uint8_t o[3];
            double r[3];
            of_interp_pixel(rgb0, rgb1, fx, fy, bfx, bfy, x, y, w, h, ts[ti], o);
            ref_interp_px(rgb0, rgb1, fx, fy, bfx, bfy, w, h, ts[ti], x, y, r);
            for (int c = 0; c < 3; c++)
                err = dmax(err, fabs((double)o[c] - r[c]));
        }
    CHECK(err <= 1.0, "interp(1uls)", err, 1.0);

    printf("\n%s\n", fails ? "FAIL: some C twins differ" :
           "OK: all C twins match their independent references");
    return fails ? 1 : 0;
}
