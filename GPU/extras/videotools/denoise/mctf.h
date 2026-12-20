/*
 * mctf.h — filtro temporal de ruido compensado por movimiento (trabajo B).
 *
 * Objetivo: grabación de pantalla y webcam (OBS, 1080p60 y 4K30). Que el
 * codificador gaste menos bits en ruido, sin más de un frame de demora y
 * sin usar frames futuros: cada frame se filtra contra los 1-2 frames
 * anteriores (los ORIGINALES, no los filtrados: sin deriva).
 *
 * Qué toma de cada referencia (ver INFORME.md, trabajo B):
 *  - x265 MCSTF (source/common/temporalfilter.{h,cpp}): la mezcla
 *    bilateral contra la referencia compensada por movimiento, con el
 *    peso exp(-d²/2σ²) por diferencia de píxel. Acá va en aritmética
 *    entera con una LUT para que el gemelo C del kernel Metal dé igual.
 *  - SVT-AV1 MCTF (Source/Lib/Codec/temporal_filtering.c): la decisión
 *    por bloque — si el error de movimiento queda por encima de un
 *    umbral (corte de escena, zona tapada), el bloque no se mezcla —
 *    y la estimación de ruido a partir de la distribución de los SAD
 *    mínimos.
 *  - ffmpeg hqdn3d (libavfilter/vf_hqdn3d.c): la idea de gobernar la
 *    fuerza con una tabla sobre la diferencia (su coef[diff]); acá la
 *    tabla es la del peso bilateral. nlmeans (vf_nlmeans.c) es espacial
 *    y no temporal: no lo usamos, queda como alternativa citada.
 *
 * Todo en enteros y con órdenes de bucle fijos: la referencia C, el
 * gemelo del kernel MSL y el kernel MSL hacen exactamente las mismas
 * operaciones.
 */
#ifndef MCTF_H
#define MCTF_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MCTF_BLOCK 16            /* bloque de ME en luma (SVT-AV1: 16) */
#define MCTF_CHROMA_BLOCK 8      /* el bloque de chroma correspondiente */
#define MCTF_MAX_RANGE 64       /* tope del rango de búsqueda */

typedef struct {
    int width, height;
    int range;                   /* rango de búsqueda ME (±, full-pel) */
    int refs;                    /* 1 o 2 frames anteriores */
    int sigma_luma;              /* σ en niveles (0..255) para luma */
    int sigma_chroma;
    int64_t frame_count;
    /* estado interno: frames anteriores ORIGINALES (y, u, v) */
    uint8_t *prev_y[2], *prev_u[2], *prev_v[2];
    /* LUT de peso bilateral: Q10 sobre |diff| 0..255 */
    uint16_t wtab_luma[256], wtab_chroma[256];
    /* estimación de ruido del frame anterior (mediana de SAD/256) */
    int noise_est;
} mctf_ctx;

/* Crea el filtro. Devuelve NULL si las dimensiones o parámetros no van. */
mctf_ctx *mctf_init(int width, int height, int range, int refs,
                    int sigma_luma, int sigma_chroma);
void mctf_free(mctf_ctx *ctx);

/* Filtra un frame (y,u,v) contra los anteriores ya guardados y lo escribe
 * en (yo,uo,vo). Los buffers de salida pueden ser los mismos de entrada.
 * Guarda el frame ORIGINAL como referencia nueva. */
void mctf_filter(mctf_ctx *ctx,
                 const uint8_t *y, const uint8_t *u, const uint8_t *v,
                 uint8_t *yo, uint8_t *uo, uint8_t *vo);

#ifdef __cplusplus
}
#endif
#endif
