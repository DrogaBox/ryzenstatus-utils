/*
 * oflow.h — flujo óptico DIS-simplificado + interpolación (trabajo C).
 *
 * Un punto de partida es DIS (Dense Inverse Search, Kroeger et al.,
 * CVPR 2016; el de OpenCV sirve de referencia). Acá implementamos una
 * versión simplificada documentada (no es DIS completo):
 *   - pirámide 3 niveles (1, 1/2, 1/4) de LUMA en Q0 (entero 0..255);
 *   - por nivel, correspondencia por bloques 8x8 con SAD entero,
 *     inicializada por el flujo del nivel anterior (escalado Q8) y el
 *     ganador de la izquierda (propagación, como el patch-spread de DIS);
 *   - suavizado tipo variacional simplificado: 2 pasadas Jacobi de media
 *     5x5 con pesos por confianza (SAD del bloque), flujo en Q8
 *     (1/256 px) — entero, reproducible en Metal;
 *   - interpolación: warp hacia adelante de ambos frames con flujo
 *     fwd/bwd + consistencia fwd-bwd para oclusiones, mezcla ponderada.
 * Todo en enteros con Q8 para que el kernel MSL y su gemelo C den
 * exactamente el mismo resultado (ver INFORME.md: qué simplificamos).
 */
#ifndef OFLOW_H
#define OFLOW_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define OF_PAT 8            /* parche de correspondencia */
#define OF_LEVELS 3         /* 1, 1/2, 1/4 */
#define OF_COARSE_RANGE 8   /* búsqueda en el nivel más grueso (±) */
#define OF_SMOOTH_PASSES 2  /* pasadas Jacobi 5x5 por nivel */
#define OF_Q 8              /* flujo en Q8 (1/256 px) */

typedef struct {
    int w, h;
    uint8_t *lum[2];            /* luma de frame0 (A) y frame1 (B) */
    int32_t *fx[2], *fy[2];    /* flujo A->B (0) y B->A (1), Q8, denso */
    uint32_t *sad;              /* SAD del parche ganador (confianza) */
} oflow_ctx;

/* Extrae luma (BT.601 aproximada, entera) de RGB intercalado. */
void of_rgb_to_luma(const uint8_t *rgb, int w, int h, uint8_t *lum);

/* Crea/libera. rgb0/rgb1: dos frames RGB intercalados 8 bits. */
oflow_ctx *of_init(const uint8_t *rgb0, const uint8_t *rgb1, int w, int h);
void of_free(oflow_ctx *ctx);

/* Calcula ambos flujos. (La referencia y el gemelo llaman a las mismas
 * funciones por parche; el resultado es idéntico.) */
void of_compute(oflow_ctx *ctx);

/* Núcleos por parche/píxel (los mismos que corren en Metal):
 *  - match de UN parche (bx,by) en el nivel dado;
 *  - UNA pasada de suavizado Jacobi de UN píxel de flujo;
 *  - el píxel de salida de la interpolación en fase t (Q8, 0..256). */
void of_match_patch(oflow_ctx *ctx, int level, const uint8_t *cur,
                    const uint8_t *ref, int lx, int ly, int lw, int lh,
                    int range, int px, int py, int *pfx, int *pfy,
                    uint32_t *psad);
void of_smooth_pixel(const int32_t *fx_in, const int32_t *fy_in,
                     const uint32_t *sad, int x, int y, int w, int h,
                     int32_t *fx_out, int32_t *fy_out);
void of_warp_pixel(const uint8_t *img, const int32_t *fx, const int32_t *fy,
                   int x, int y, int w, int h, int phase, int backward,
                   uint8_t *out, uint8_t *mask);

/* Interpola el frame en fase t (Q8: 128 = mitad). Escribe rgb intercalado. */
void of_interpolate(const oflow_ctx *ctx, int t_q8, uint8_t *rgb_out);

#ifdef __cplusplus
}
#endif
#endif
