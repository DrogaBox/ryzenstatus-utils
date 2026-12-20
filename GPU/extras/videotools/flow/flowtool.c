/* flowtool.c — frame-rate interpolation and 2x upscale using the C flow.
 * Uso:
 *   flowtool interp W H A.rgb B.rgb t(0..1) out.rgb
 *   flowtool upscale W H in.rgb out.rgb
 *   flowtool test
 */
#include "oflow.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void sample_bilinear(const uint8_t *rgb, int w, int h, double x, double y,
                            uint8_t out[3]) {
    if (x < 0) x = 0; if (y < 0) y = 0;
    if (x > w - 1) x = w - 1; if (y > h - 1) y = h - 1;
    int x0 = (int)x, y0 = (int)y;
    int x1 = x0 + 1 < w ? x0 + 1 : x0, y1 = y0 + 1 < h ? y0 + 1 : y0;
    double fx = x - x0, fy = y - y0;
    for (int c = 0; c < 3; c++) {
        double a = rgb[3 * (y0 * w + x0) + c], b = rgb[3 * (y0 * w + x1) + c];
        double cc = rgb[3 * (y1 * w + x0) + c], d = rgb[3 * (y1 * w + x1) + c];
        double top = a + (b - a) * fx, bot = cc + (d - cc) * fx;
        double v = top + (bot - top) * fy;
        int iv = (int)(v + 0.5);
        out[c] = (uint8_t)(iv < 0 ? 0 : iv > 255 ? 255 : iv);
    }
}

void flow_interp_rgb(const oflow_ctx *ctx, const uint8_t *a, const uint8_t *b,
                     int w, int h, double t, uint8_t *out) {
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            size_t k = (size_t)y * w + x;
            double fx0 = ctx->fx[0][k] / 256.0, fy0 = ctx->fy[0][k] / 256.0;
            double fx1 = ctx->fx[1][k] / 256.0, fy1 = ctx->fy[1][k] / 256.0;
            uint8_t sa[3], sb[3];
            sample_bilinear(a, w, h, x - t * fx0, y - t * fy0, sa);
            sample_bilinear(b, w, h, x - (1.0 - t) * fx1, y - (1.0 - t) * fy1, sb);
            for (int c = 0; c < 3; c++)
                out[3 * k + c] = (uint8_t)(int)((1.0 - t) * sa[c] + t * sb[c] + 0.5);
        }
}

static double lanczos(double x) {
    if (x < 0) x = -x;
    if (x < 1e-9) return 1.0;
    if (x >= 3.0) return 0.0;
    const double pi = 3.14159265358979323846;
    return (sin(pi * x) / (pi * x)) * (sin(pi * x / 3.0) / (pi * x / 3.0));
}

static double lanczos3_color(const uint8_t *rgb, int w, int h, int ch, double x, double y,
                             double sx) {
    /* separar: primero horizontal (sx = escala), después vertical */
    double acc = 0, wsum = 0;
    (void)ch;
    int cy = (int)floor(y), cx = (int)floor(x);
    for (int j = -2; j <= 3; j++) {
        int yy = cy + j;
        if (yy < 0 || yy >= h) continue;
        double wy = lanczos((y - yy) / sx);
        double row = 0, rw = 0;
        for (int i = -2; i <= 3; i++) {
            int xx = cx + i;
            if (xx < 0 || xx >= w) continue;
            double wx = lanczos((x - xx) / sx);
            row += rgb[3 * (yy * w + xx) + ch] * wx;
            rw += wx;
        }
        if (rw == 0) continue;
        acc += (row / rw) * wy;
        wsum += wy;
    }
    if (wsum == 0) return 0;
    double v = acc / wsum;
    return v < 0 ? 0 : v > 255 ? 255 : v;
}

void upscale2x_lanczos(const uint8_t *in, int w, int h, uint8_t *out) {
    for (int y = 0; y < 2 * h; y++)
        for (int x = 0; x < 2 * w; x++) {
            double sx = (x + 0.5) / 2.0 - 0.5;
            double sy = (y + 0.5) / 2.0 - 0.5;
            for (int c = 0; c < 3; c++) {
                double v = lanczos3_color(in, w, h, c, sx, sy, 1.0);
                int iv = (int)(v + 0.5);
                out[3 * (y * 2 * w + x) + c] = (uint8_t)(iv < 0 ? 0 : iv > 255 ? 255 : iv);
            }
        }
}

static double psnr_rgb(const uint8_t *a, const uint8_t *b, size_t n) {
    double se = 0;
    for (size_t i = 0; i < n; i++) {
        double d = (double)a[i] - (double)b[i];
        se += d * d;
    }
    double mse = se / (double)n;
    if (mse <= 1e-12) return 99.0;
    return 10.0 * log10(255.0 * 255.0 / mse);
}

static void make_pattern(uint8_t *rgb, int w, int h, int dx, int dy, int frame) {
    /* textura con detalles finos y gradientes, desplazada (dx,dy) */
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            int sx = x - dx, sy = y - dy;
            int chk = ((sx / 8) ^ (sy / 8)) & 1;
            int gx = (sx * 255) / (w - 1 > 0 ? w - 1 : 1);
            int gy = (sy * 255) / (h - 1 > 0 ? h - 1 : 1);
            size_t k = (size_t)y * w + x;
            rgb[3 * k + 0] = (uint8_t)(chk ? 40 + gx : 200 - gx + (frame & 1));
            rgb[3 * k + 1] = (uint8_t)(((sx * 3 + sy * 5) & 255) ^ (chk ? 0x55 : 0x11));
            rgb[3 * k + 2] = (uint8_t)(chk ? gy : 255 - gy);
        }
}

static int run_test(void) {
    const int W = 240, H = 160;
    size_t n = (size_t)W * H * 3;
    uint8_t *a = malloc(n), *b = malloc(n), *mid = malloc(n), *out = malloc(n), *lin = malloc(n);
    make_pattern(a, W, H, 0, 0, 0);
    make_pattern(b, W, H, 4, 2, 0);
    make_pattern(mid, W, H, 2, 1, 0); /* respuesta verdadera a mitad de camino */
    oflow_ctx *ctx = of_init(a, b, W, H);
    of_compute(ctx);
    flow_interp_rgb(ctx, a, b, W, H, 0.5, out);
    of_interpolate(ctx, 128, lin); /* salida del flujo C original (luma) */
    for (size_t i = 0; i < (size_t)W * H; i++) {
        lin[3 * i + 1] = lin[3 * i];
        lin[3 * i + 2] = lin[3 * i];
    }
    uint8_t *blend = malloc(n);
    for (size_t i = 0; i < n; i++) blend[i] = (uint8_t)(((int)a[i] + b[i] + 1) / 2);
    double p_warp = psnr_rgb(out, mid, n);
    double p_blend = psnr_rgb(blend, mid, n);
    double p_old = psnr_rgb(lin, mid, n);
    printf("flow interp %dx%d (desplazamiento 4,2 px): warp PSNR %.2f dB, mezcla lineal %.2f dB, of_interpolate C %.2f dB\n",
           W, H, p_warp, p_blend, p_old);

    /* superresolución 2x: textura suave (sinalias) 2x, comparar con vecino */
    const int SW = 240, SH = 160;
    uint8_t *hi = malloc((size_t)SW * SH * 3);
    for (int y = 0; y < SH; y++)
        for (int x = 0; x < SW; x++) {
            size_t k = (size_t)y * SW + x;
            hi[3*k+0] = (uint8_t)(127.5 + 90.0 * sin(x * 0.05) * cos(y * 0.04));
            hi[3*k+1] = (uint8_t)(127.5 + 80.0 * sin((x + y) * 0.035));
            hi[3*k+2] = (uint8_t)(127.5 + 70.0 * cos(x * 0.03 - y * 0.06));
        }
    uint8_t *lo = malloc((size_t)(SW / 2) * (SH / 2) * 3);
    for (int y = 0; y < SH / 2; y++)
        for (int x = 0; x < SW / 2; x++)
            for (int c = 0; c < 3; c++) {
                int s = 0;
                for (int j = 0; j < 2; j++)
                    for (int i = 0; i < 2; i++)
                        s += hi[3 * ((2 * y + j) * SW + (2 * x + i)) + c];
                lo[3 * (y * (SW / 2) + x) + c] = (uint8_t)((s + 2) / 4);
            }
    uint8_t *up = malloc((size_t)SW * SH * 3);
    memset(up, 0, (size_t)SW * SH * 3);
    upscale2x_lanczos(lo, SW / 2, SH / 2, up);
    uint8_t *near = malloc((size_t)SW * SH * 3);
    for (int y = 0; y < SH; y++)
        for (int x = 0; x < SW; x++)
            for (int c = 0; c < 3; c++)
                near[3 * (y * SW + x) + c] = lo[3 * ((y / 2) * (SW / 2) + (x / 2)) + c];
    double p_up = psnr_rgb(up, hi, (size_t)SW * SH * 3);
    double p_near = psnr_rgb(near, hi, (size_t)SW * SH * 3);
    printf("superres 2x Lanczos3 %dx%d: PSNR %.2f dB, vecino más cercano %.2f dB\n",
           SW, SH, p_up, p_near);
    int ok = (p_warp > p_blend) && (p_up > p_near) && (p_up > 20.0);
    printf("flow tool: %s\n", ok ? "all pass" : "FAIL");
    of_free(ctx);
    free(a); free(b); free(mid); free(out); free(lin); free(blend);
    free(hi); free(lo); free(up); free(near);
    return ok ? 0 : 1;
}

int main(int argc, char **argv) {
    if (argc >= 2 && !strcmp(argv[1], "test")) return run_test();
    if (argc >= 8 && !strcmp(argv[1], "interp")) {
        int W = atoi(argv[2]), H = atoi(argv[3]);
        double t = atof(argv[6]);
        size_t n = (size_t)W * H * 3;
        uint8_t *a = malloc(n), *b = malloc(n), *out = malloc(n);
        FILE *f = fopen(argv[4], "rb"); if (!f || fread(a, 1, n, f) != n) return 1; fclose(f);
        f = fopen(argv[5], "rb"); if (!f || fread(b, 1, n, f) != n) return 1; fclose(f);
        oflow_ctx *ctx = of_init(a, b, W, H);
        of_compute(ctx);
        flow_interp_rgb(ctx, a, b, W, H, t, out);
        f = fopen(argv[7], "wb"); if (!f) return 1; fwrite(out, 1, n, f); fclose(f);
        of_free(ctx); free(a); free(b); free(out);
        return 0;
    }
    if (argc >= 6 && !strcmp(argv[1], "upscale")) {
        int W = atoi(argv[2]), H = atoi(argv[3]);
        size_t in = (size_t)W * H * 3, outn = (size_t)(2 * W) * (2 * H) * 3;
        uint8_t *a = malloc(in), *out = malloc(outn);
        FILE *f = fopen(argv[4], "rb"); if (!f || fread(a, 1, in, f) != in) return 1; fclose(f);
        upscale2x_lanczos(a, W, H, out);
        f = fopen(argv[5], "wb"); if (!f) return 1; fwrite(out, 1, outn, f); fclose(f);
        free(a); free(out);
        return 0;
    }
    fprintf(stderr, "uso: %s interp W H a.rgb b.rgb t out.rgb | upscale W H in.rgb out.rgb | test\n", argv[0]);
    return 2;
}
