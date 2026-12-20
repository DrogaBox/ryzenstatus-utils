/*
 * hdr10plus_sei.c — escritor del payload SEI user_data_registered_itu_t_t35
 * para HDR10+ (SMPTE ST 2094-40 v1, perfil Samsung, una ventana).
 *
 * Escribe byte a byte los mismos campos que x265 (dynamicHDR10/
 * metadataFromJson.cpp::fillMetadataArray) y que lee hdr10plus_tool
 * (crate hdr10plus, metadata.rs):
 *
 *   itu_t_t35_country_code                  u8   = 0xB5 (EE. UU.)
 *   itu_t_t35_terminal_provider_code         u16  = 0x003C (Samsung)
 *   itu_t_t35_terminal_provider_oriented_code u16  = 0x0001
 *   application_identifier                  u8   = 4 (ST 2094-40)
 *   application_version                      u8   = 1 (v1)
 *   num_windows                              u2   = 1
 *   targeted_system_display_maximum_luminance u27
 *   targeted_system_display_actual_peak_luminance_flag u1 = 0
 *   por ventana:
 *     maxscl[0..2]                           u17
 *     average_maxrgb                         u17
 *     num_distribution_maxrgb_percentiles    u4
 *     (distribution_maxrgb_percentage        u7
 *      distribution_maxrgb_percentile        u17) *
 *     fraction_bright_pixels                 u10
 *   mastering_display_actual_peak_luminance_flag u1 = 0
 *   por ventana:
 *     tone_mapping_flag                       u1
 *     [knee_point_x                          u12
 *      knee_point_y                          u12
 *      num_bezier_curve_anchors               u4
 *      (bezier_curve_anchor                  u10) *]
 *   color_saturation_mapping_flag            u1 = 0
 *   (relleno de byte con ceros, como x265)
 */
#include "hdr10plus.h"

#include <string.h>

typedef struct {
    uint8_t *buf;
    size_t   cap;     /* capacidad total */
    size_t   pos;     /* bytes escritos */
    int      bitpos;  /* bits libres en buf[pos], MSB primero */
} bitw;

static void bw_init(bitw *w, uint8_t *buf, size_t cap)
{
    w->buf = buf; w->cap = cap; w->pos = 0; w->bitpos = 8;
    if (cap) w->buf[0] = 0;
}

static int bw_bits(bitw *w, uint32_t val, int nbits)
{
    if (nbits < 32 && (val >> nbits) != 0)
        return -1;                    /* no cabe en el campo */
    while (nbits > 0) {
        if (w->pos >= w->cap)
            return -1;
        int take = nbits < w->bitpos ? nbits : w->bitpos;
        w->buf[w->pos] |= (uint8_t)((val >> (nbits - take)) << (w->bitpos - take));
        w->bitpos -= take;
        nbits -= take;
        if (w->bitpos == 0) {
            w->bitpos = 8;
            w->pos++;
            if (w->pos < w->cap)
                w->buf[w->pos] = 0;
        }
    }
    return 0;
}

size_t h10p_sei_build(const h10p_frame_meta *m, uint8_t *out, size_t cap)
{
    bitw w;
    if (!m || !out || cap < 64)
        return 0;
    bw_init(&w, out, cap);

    /* Cabecera T.35 */
    if (bw_bits(&w, 0xB5, 8)) return 0;
    if (bw_bits(&w, 0x003C, 16)) return 0;
    if (bw_bits(&w, 0x0001, 16)) return 0;
    if (bw_bits(&w, 4, 8)) return 0;      /* ST 2094-40 */
    if (bw_bits(&w, 1, 8)) return 0;      /* versión 1 */
    if (bw_bits(&w, 1, 2)) return 0;      /* una ventana */

    /* targeted system display maximum luminance (0,1 cd/m²) */
    if (m->targeted_system_display_maximum_luminance > 100000u)
        return 0;
    if (bw_bits(&w, m->targeted_system_display_maximum_luminance, 27)) return 0;
    if (bw_bits(&w, 0, 1)) return 0;      /* targeted actual peak flag */

    /* Ventana 0 */
    for (int i = 0; i < 3; i++) {
        if (m->maxscl[i] > 100000u) return 0;
        if (bw_bits(&w, m->maxscl[i], 17)) return 0;
    }
    if (m->average_maxrgb > 100000u) return 0;
    if (bw_bits(&w, m->average_maxrgb, 17)) return 0;

    if (m->num_percentiles != 9 && m->num_percentiles != 10)
        return 0;
    if (bw_bits(&w, m->num_percentiles, 4)) return 0;
    for (int i = 0; i < m->num_percentiles; i++) {
        if (m->percentile_pct[i] > 127u) return 0;
        if (m->percentile_val[i] > 100000u) return 0;
        if (bw_bits(&w, m->percentile_pct[i], 7)) return 0;
        if (bw_bits(&w, m->percentile_val[i], 17)) return 0;
    }
    if (m->fraction_bright_pixels > 1023u) return 0;
    if (bw_bits(&w, m->fraction_bright_pixels, 10)) return 0;

    if (bw_bits(&w, 0, 1)) return 0;      /* mastering actual peak flag */

    /* tone mapping (ventana 0) */
    if (bw_bits(&w, m->tone_mapping_flag ? 1 : 0, 1)) return 0;
    if (m->tone_mapping_flag) {
        if (m->targeted_system_display_maximum_luminance == 0) return 0;
        if (m->knee_point_x > 4095u || m->knee_point_y > 4095u) return 0;
        if (bw_bits(&w, m->knee_point_x, 12)) return 0;
        if (bw_bits(&w, m->knee_point_y, 12)) return 0;
        if (m->num_bezier_curve_anchors > 9u) return 0;
        if (bw_bits(&w, m->num_bezier_curve_anchors, 4)) return 0;
        for (int i = 0; i < m->num_bezier_curve_anchors; i++) {
            if (m->bezier_curve_anchors[i] > 1023u) return 0;
            if (bw_bits(&w, m->bezier_curve_anchors[i], 10)) return 0;
        }
    } else if (m->targeted_system_display_maximum_luminance != 0) {
        return 0;                    /* perfil A exige target 0 (validación
                                        de hdr10plus_tool, metadata.rs) */
    }

    if (bw_bits(&w, 0, 1)) return 0;      /* color saturation mapping off */
    /* bitpos != 8 => pos ya apunta al byte en curso (relleno en 0). */
    return w.pos + (w.bitpos == 8 ? 0 : 1);
}
