/* oflow.h — flujo DIS float subpíxel e interpolación (pedido 37).
 * Espejo del pipeline de DISOpticalFlow de OpenCV
 * (ref/dis_flow.cpp, ref/var_ref.cpp) en C puro + gemelos MSL float.
 * La regla de reproducibilidad es ahora: mismo algoritmo, tolerancia
 * 1e-3 entre gemelo C y kernel MSL (ya no bit a bit). */
#ifndef OFLOW_H
#define OFLOW_H
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif

#define OF_PAT 8
#define OF_LEVELS 8

typedef struct {
    int finest_scale;  /* escala fina de la que arranca la pirámide (sin uso directo: la pirámide va hasta 16px de lado) */
    int patch_stride;  /* paso de la grilla de parches (DIS: 4 uf/fast, 3 medium) */
    int gd_iters;      /* iteraciones de descenso por nivel (DIS: 12/16/25) */
    int var_iters;     /* iteraciones de punto fijo del variacional (DIS: 0/5/5) */
    int spare1, spare2;
} oflow_preset;

extern const oflow_preset OF_PRESET_ULTRAFAST;
extern const oflow_preset OF_PRESET_FAST;
extern const oflow_preset OF_PRESET_MEDIUM;
extern const oflow_preset OF_PRESET_NOVAR;

typedef struct {
    int w, h, levels, patch_stride;
    int lw[OF_LEVELS], lh[OF_LEVELS];
    uint8_t *I0[OF_LEVELS], *I1[OF_LEVELS];        /* luma por nivel */
    float *Gx[OF_LEVELS], *Gy[OF_LEVELS];          /* gradientes de I0 */
    float *Gx1[OF_LEVELS], *Gy1[OF_LEVELS];        /* gradientes de I1 */
    float *Sx[OF_LEVELS], *Sy[OF_LEVELS];          /* flujo por parche */
    float *Txx[OF_LEVELS], *Tyy[OF_LEVELS], *Txy[OF_LEVELS];
    float *Txs[OF_LEVELS], *Tys[OF_LEVELS];        /* structure tensor */
    float *U0x[OF_LEVELS], *U0y[OF_LEVELS];        /* flujo denso fwd */
    float *U1x[OF_LEVELS], *U1y[OF_LEVELS];        /* flujo denso bwd */
    float *fx, *fy, *bfx, *bfy;                   /* salida a resolución completa */
    const uint8_t *rgb[2];
    oflow_preset preset;
} oflow_ctx;

/* núcleos con gemelo MSL (mismas operaciones, tolerancia 1e-3) */
void of_rgb_to_luma(const uint8_t *rgb, int w, int h, uint8_t *lum);
float of_pyramid_pixel_f(const uint8_t *src, int sw, int sh, int x, int y);
void of_gradients(const uint8_t *I, int w, int h, float *gx, float *gy);
void of_structure_tensor(const float *gx, const float *gy, int w, int h,
                         int psz, int pstr,
                         float *xx, float *yy, float *xy, float *xs, float *ys);
float of_gn_step(float *dUx, float *dUy, float *sum_diff_out,
                 const uint8_t *I0, const uint8_t *I1ext, int w, int w_ext, int h,
                 const float *I0x, const float *I0y,
                 int i0, int j0, float ux, float uy, int bsz, int psz);
float of_patch_ssd(const uint8_t *I0, const uint8_t *I1ext, int w, int w_ext, int h,
                   int i0, int j0, float ux, float uy, int bsz, int psz,
                   float x_grad_sum, float y_grad_sum);
void of_patch_search(const oflow_ctx *ctx, int level, int dir,
                     const float *seed_x, const float *seed_y,
                     float *Sx, float *Sy);
void of_densify(const oflow_ctx *ctx, int level, int dir,
                const float *Sx, const float *Sy, float *Ux, float *Uy);
void of_variational_gs(const oflow_ctx *ctx, int level, int dir,
                       const float *Ux0, const float *Uy0,
                       float *Wx, float *Wy, int fixed_iters);

oflow_ctx *of_init(const uint8_t *rgb0, const uint8_t *rgb1,
                   int w, int h, const oflow_preset *preset);
void of_free(oflow_ctx *ctx);
void of_compute(oflow_ctx *ctx);

/* interpolación de fase t en [0,1] (gemelo MSL: interpolate) */
void of_interp_pixel(const uint8_t *rgb0, const uint8_t *rgb1,
                     const float *fx, const float *fy,
                     const float *bfx, const float *bfy,
                     int x, int y, int w, int h, float t,
                     uint8_t out[3]);
void of_interpolate(const oflow_ctx *ctx, float t, uint8_t *rgb_out);

#ifdef __cplusplus
}
#endif
#endif
