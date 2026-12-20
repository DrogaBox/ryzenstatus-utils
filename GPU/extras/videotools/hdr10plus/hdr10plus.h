/*
 * hdr10plus.h — análisis HDR10+ (SMPTE ST 2094-40, perfil Samsung) y
 * escritura del payload SEI user_data_registered_itu_t_t35.
 *
 * Referencias del formato binario (campos y anchos en bits):
 *  - crate hdr10plus 1.x (quietvoid), src/metadata.rs, Hdr10PlusMetadata::parse/encode_with_opts:
 *    country u8=0xB5, provider u16=0x003C, provider_oriented u16=0x0001,
 *    application_identifier u8=4, application_version u8=1, num_windows u2,
 *    targeted_system_display_maximum_luminance u27, flag u1, maxscl u17*3,
 *    average_maxrgb u17, num_percentiles u4, (percentage u7, value u17)*,
 *    fraction_bright_pixels u10, flag u1, tone_mapping_flag u1,
 *    knee_x u12, knee_y u12, num_anchors u4, anchors u10*n, csm_flag u1, byte_align.
 *  - x265, source/dynamicHDR10/metadataFromJson.cpp, fillMetadataArray():
 *    escribe los mismos anchos (1+16 para los u17), padding final en cero,
 *    y siempre fraction_bright_pixels = 0.
 *
 * La EOTF PQ es la de ITU-R BT.2100 Tabla 5 (valores de las constantes
 * m1=2610/16384, m2=2523/32, c1=3424/4096, c2=2413/128, c3=2392/16).
 * Los valores de luminancia del payload están en unidades de 0,1 cd/m²
 * (17 bits, máximo 100000 = 10000 cd/m²), igual que en el JSON de
 * hdr10plus_tool (peak_brightness_nits divide por 10).
 */
#ifndef HDR10PLUS_H
#define HDR10PLUS_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define H10P_MAX_PLANES 3
#define H10P_MAX_PERCENTILES 10
#define H10P_LUT_SIZE 1024          /* códigos PQ de 10 bits */

/* Distribución: 9 índices por defecto (ST 2094-40 v1, perfil Samsung). */
extern const uint8_t H10P_DIST_9[9];   /* 1,5,10,25,50,75,90,95,99 */
extern const uint8_t H10P_DIST_10[10]; /* 1,5,10,25,50,75,90,95,98,99 */

typedef struct {
    /* valores en unidades de 0,1 cd/m², 0..100000 */
    uint32_t targeted_system_display_maximum_luminance; /* 0 para perfil A */
    uint32_t maxscl[3];
    uint32_t average_maxrgb;
    uint8_t  num_percentiles;               /* 9 o 10 */
    uint8_t  percentile_pct[H10P_MAX_PERCENTILES];
    uint32_t percentile_val[H10P_MAX_PERCENTILES];
    uint16_t fraction_bright_pixels;        /* 0..1023 (fracción*1023) */
    /* tone mapping (perfil B) */
    int      tone_mapping_flag;
    uint16_t knee_point_x;                 /* 0..4095 (x*4095) */
    uint16_t knee_point_y;                 /* 0..4095 */
    uint8_t  num_bezier_curve_anchors;      /* 0..9 */
    uint16_t bezier_curve_anchors[9];       /* 0..1023 (y*1023) */
} h10p_frame_meta;

typedef struct {
    int width, height;
    uint32_t pq_to_tenths[H10P_LUT_SIZE];   /* código PQ -> unidades 0,1 cd/m² */
} h10p_ctx;

/* Estado acumulado por frame idéntico al que produce el kernel MSL. */
typedef struct {
    uint64_t hist[H10P_LUT_SIZE];           /* histograma del maxRGB (código) */
    uint32_t maxscl_code[3];                /* máximos por canal (código PQ) */
    uint64_t sum_tenths;                    /* suma de LUT[max(r,g,b)] */
    uint64_t npix;                          /* píxeles contados */
    uint64_t nbright;                       /* píxeles por encima del umbral */
} h10p_accum;

int  h10p_ctx_init(h10p_ctx *ctx, int width, int height);
/* Umbral de "píxel brillante" (unidades 0,1 cd/m²). Convención propia:
   10 % de la luminancia de mastering PQ (1000 cd/m²) para perfil A,
   10 % del target cuando se pide perfil B. No hay valor normado público. */
uint32_t h10p_bright_threshold(uint32_t target_tenths);

/* Referencia escalar: acumula un frame gbrp10le (planos G,B,R, 16 bits/píxel). */
void h10p_analyze_frame_scalar(const h10p_ctx *ctx, const uint16_t *g,
                               const uint16_t *b, const uint16_t *r,
                               uint32_t bright_threshold, h10p_accum *acc);

/* Gemelo del kernel MSL: mismo orden de tiles y bordes. Un solo hilo aquí;
   en Metal cada threadgroup hace lo mismo sobre su tile de 64x64. */
void h10p_analyze_frame_tile(const h10p_ctx *ctx, const uint16_t *g,
                             const uint16_t *b, const uint16_t *r,
                             uint32_t bright_threshold, h10p_accum *acc);

/* Convierte el acumulador en metadatos ST 2094-40. */
void h10p_meta_from_accum(const h10p_ctx *ctx, const h10p_accum *acc,
                          uint32_t bright_threshold, h10p_frame_meta *m);

/* Heurística de curva bezier (perfil B). Documentada en el informe:
   no proviene de la norma (que es de pago) sino de nuestra construcción. */
void h10p_build_tone_mapping(const h10p_frame_meta *stats,
                             uint32_t target_tenths, h10p_frame_meta *out);

/* Detección de corte de escena sobre los histogramas ya calculados.
   Distancia en variación total: d = sum|a-b| / (2N). Corte si d > umbral. */
double h10p_hist_distance(const uint64_t *a, const uint64_t *b);

/*
 * Escritor de payload SEI T.35 (ST 2094-40 v1, una ventana).
 * Escribe exactamente los bits que escribe x265 (ver cabecera) y devuelve
 * la cantidad de bytes. out debe tener capacidad >= 64 bytes.
 * Devuelve 0 y len=0 si un valor no cabe en su campo (error).
 */
size_t h10p_sei_build(const h10p_frame_meta *m, uint8_t *out, size_t cap);

#ifdef __cplusplus
}
#endif
#endif
