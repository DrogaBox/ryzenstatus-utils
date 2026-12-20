/*
 * hdr10plus_analyze.c — CLI del generador de metadatos HDR10+.
 *
 * Entrada: video HEVC Main10 PQ (BT.2020) decodificado con ffmpeg a RGB
 * 10 bits planos:  ffmpeg -i in.mkv -f rawvideo -pix_fmt gbrp10le out.raw
 *
 * Salidas:
 *   - JSON en el formato LLC que acepta x265 --dhdr10-info (una entrada
 *     por frame, con SceneId/SceneFrameIndex según los cortes detectados);
 *   - dump binario de payloads SEI T.35 (uno por frame, longitud de 1 byte
 *     prefija, como m_cim de x265) para los tests de bytes;
 *   - CSV por frame con los valores y el tiempo de análisis.
 *
 * El análisis por frame es la referencia escalar; el gemelo del kernel MSL
 * (h10p_analyze_frame_tile) se puede activar con --tile para verificar.
 *
 * Uso:
 *   hdr10plus_analyze W H FRAMES in.gbrp10le.raw --out meta.json \
 *       [--sei out.sei] [--target 1000] [--scenes 0.20] [--tile] [--csv x.csv]
 */
#define _POSIX_C_SOURCE 200809L
#include "hdr10plus.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

int main(int argc, char **argv)
{
    if (argc < 5) {
        fprintf(stderr,
            "uso: %s W H FRAMES in.gbrp10le.raw [--out m.json] [--sei m.sei]\n"
            "        [--target N_nits] [--scenes d] [--tile] [--csv f.csv]\n",
            argv[0]);
        return 2;
    }
    int W = atoi(argv[1]), H = atoi(argv[2]);
    long FRAMES = atol(argv[3]);
    const char *inpath = argv[4];
    const char *jsonpath = "hdr10plus.json";
    const char *seipath = NULL;
    const char *csvpath = NULL;
    uint32_t target_nits = 0;      /* 0 => perfil A */
    double scene_thr = 0.10;
    int use_tile = 0;

    for (int i = 5; i < argc; i++) {
        if (!strcmp(argv[i], "--out") && i + 1 < argc) jsonpath = argv[++i];
        else if (!strcmp(argv[i], "--sei") && i + 1 < argc) seipath = argv[++i];
        else if (!strcmp(argv[i], "--csv") && i + 1 < argc) csvpath = argv[++i];
        else if (!strcmp(argv[i], "--target") && i + 1 < argc) target_nits = (uint32_t)atoi(argv[++i]);
        else if (!strcmp(argv[i], "--scenes") && i + 1 < argc) scene_thr = atof(argv[++i]);
        else if (!strcmp(argv[i], "--tile")) use_tile = 1;
        else { fprintf(stderr, "argumento desconocido: %s\n", argv[i]); return 2; }
    }
    if (W <= 0 || H <= 0 || FRAMES <= 0) { fprintf(stderr, "dimensiones invalidas\n"); return 2; }

    h10p_ctx ctx;
    if (h10p_ctx_init(&ctx, W, H)) return 2;
    uint32_t target_tenths = target_nits * 10;
    uint32_t bright_thr = h10p_bright_threshold(target_tenths);

    size_t plane = (size_t)W * H;
    uint16_t *buf = malloc(plane * 3 * sizeof(uint16_t));
    if (!buf) { perror("malloc"); return 1; }
    uint16_t *g = buf, *b = buf + plane, *r = buf + 2 * plane;

    FILE *fin = fopen(inpath, "rb");
    if (!fin) { perror(inpath); return 1; }
    FILE *fj = fopen(jsonpath, "w");
    if (!fj) { perror(jsonpath); return 1; }
    FILE *fs = seipath ? fopen(seipath, "wb") : NULL;
    FILE *fc = csvpath ? fopen(csvpath, "w") : NULL;
    if (seipath && !fs) { perror(seipath); return 1; }

    fprintf(fj, "{\n  \"JSONInfo\": {\"HDR10plusProfile\": \"%s\", \"Version\": \"1.0\"},\n",
            target_tenths ? "B" : "A");
    fprintf(fj, "  \"SceneInfo\": [\n");
    if (fc)
        fprintf(fc, "frame,scene,maxscl_r,maxscl_g,maxscl_b,average_maxrgb,"
                    "p1,p5,p10,p25,p50,p75,p90,p95,p99,fraction_bright,t_ms\n");

    h10p_accum *accs = calloc((size_t)FRAMES, sizeof(h10p_accum));
    h10p_frame_meta *metas = calloc((size_t)FRAMES, sizeof(h10p_frame_meta));
    double *tms = calloc((size_t)FRAMES, sizeof(double));
    int *scene_id = calloc((size_t)FRAMES, sizeof(int));
    if (!accs || !metas || !tms || !scene_id) { perror("calloc"); return 1; }

    for (long f = 0; f < FRAMES; f++) {
        if (fread(buf, sizeof(uint16_t), plane * 3, fin) != plane * 3) {
            fprintf(stderr, "entrada corta en el frame %ld\n", f);
            return 1;
        }
        double t0 = now_ms();
        if (use_tile)
            h10p_analyze_frame_tile(&ctx, g, b, r, bright_thr, &accs[f]);
        else
            h10p_analyze_frame_scalar(&ctx, g, b, r, bright_thr, &accs[f]);
        tms[f] = now_ms() - t0;

        /* corte de escena: distancia TV entre histogramas consecutivos */
        scene_id[f] = 0;
        if (f > 0) {
            double d = h10p_hist_distance(accs[f - 1].hist, accs[f].hist);
            scene_id[f] = d > scene_thr ? scene_id[f - 1] + 1 : scene_id[f - 1];
        }

        h10p_meta_from_accum(&ctx, &accs[f], bright_thr, &metas[f]);
        if (target_tenths) {
            h10p_frame_meta t;
            h10p_build_tone_mapping(&metas[f], target_tenths, &t);
            metas[f] = t;
        }

        h10p_frame_meta *m = &metas[f];
        fprintf(fj, "    {\"TargetedSystemDisplayMaximumLuminance\": %u,\n",
                m->targeted_system_display_maximum_luminance);
        fprintf(fj, "     \"LuminanceParameters\": {");
        fprintf(fj, "\"AverageRGB\": %u, \"MaxScl\": [%u, %u, %u], ",
                m->average_maxrgb, m->maxscl[0], m->maxscl[1], m->maxscl[2]);
        fprintf(fj, "\"LuminanceDistributions\": {");
        fprintf(fj, "\"DistributionIndex\": [%u", m->percentile_pct[0]);
        for (int i = 1; i < m->num_percentiles; i++)
            fprintf(fj, ", %u", m->percentile_pct[i]);
        fprintf(fj, "], \"DistributionValues\": [%u", m->percentile_val[0]);
        for (int i = 1; i < m->num_percentiles; i++)
            fprintf(fj, ", %u", m->percentile_val[i]);
        fprintf(fj, "]}");
        if (m->tone_mapping_flag) {
            fprintf(fj, "},\n     \"BezierCurveData\": {");
            fprintf(fj, "\"KneePointX\": %u, \"KneePointY\": %u, ",
                    m->knee_point_x, m->knee_point_y);
            fprintf(fj, "\"Anchors\": [%u", m->bezier_curve_anchors[0]);
            for (int i = 1; i < m->num_bezier_curve_anchors; i++)
                fprintf(fj, ", %u", m->bezier_curve_anchors[i]);
            /* cierra Anchors ] y BezierCurveData }; el frame sigue abierto */
            fprintf(fj, "]}");
        } else {
            /* sin bezier: cierra LuminanceParameters */
            fprintf(fj, "}");
        }
        fprintf(fj, ",\n");
        fprintf(fj, "     \"SceneFrameIndex\": %ld, \"SceneId\": %d, "
                    "\"SequenceFrameIndex\": %ld}%s\n",
                f, scene_id[f], f, f + 1 < FRAMES ? "," : "");

        if (fs) {
            uint8_t sei[64];
            size_t n = h10p_sei_build(m, sei, sizeof(sei));
            if (!n) { fprintf(stderr, "frame %ld: SEI invalido\n", f); return 1; }
            uint8_t sz[1] = {(uint8_t)n};
            fwrite(sz, 1, 1, fs);
            fwrite(sei, 1, n, fs);
        }
        if (fc) {
            fprintf(fc, "%ld,%d,%u,%u,%u,%u,", f, scene_id[f],
                    m->maxscl[0], m->maxscl[1], m->maxscl[2],
                    m->average_maxrgb);
            for (int i = 0; i < 9; i++)
                fprintf(fc, "%u,", m->percentile_val[i]);
            fprintf(fc, "%u,%.3f\n", m->fraction_bright_pixels, tms[f]);
        }
    }
    fclose(fin);

    /* SceneInfoSummary: primera frame y longitud de cada escena (formato
     * hdr10plus_tool, para que el JSON sirva también como entrada del
     * comparador de pruebas). */
    {
        fprintf(fj, "  ],\n  \"SceneInfoSummary\": {\n");
        fprintf(fj, "    \"SceneFirstFrameIndex\": [");
        int cur = -1;
        for (long f = 0; f < FRAMES; f++)
            if (scene_id[f] != cur) { fprintf(fj, "%s%ld", cur < 0 ? "" : ", ", f); cur = scene_id[f]; }
        fprintf(fj, "],\n    \"SceneFrameNumbers\": [");
        int cnt = 0, printed = 0;
        cur = -1;
        for (long f = 0; f < FRAMES; f++) {
            if (scene_id[f] != cur) {
                if (cur >= 0) {
                    fprintf(fj, "%s%d", printed++ ? ", " : "", cnt);
                }
                cnt = 1; cur = scene_id[f];
            } else cnt++;
        }
        fprintf(fj, "%s%d]", printed++ ? ", " : "", cnt);
        fprintf(fj, "\n  },\n");
    }
    fprintf(fj, "  \"ToolInfo\": {\"Tool\": \"hdr10plus-mac\", \"Version\": \"1.0\"}\n}\n");
    fclose(fj);
    if (fs) fclose(fs);
    if (fc) fclose(fc);

    double tot = 0;
    for (long f = 0; f < FRAMES; f++) tot += tms[f];
    fprintf(stderr, "analizados %ld frames %dx%d: %.3f ms/frame promedio "
            "(%.2f fps), %.1f ms total, %d escenas\n",
            FRAMES, W, H, tot / FRAMES, FRAMES / (tot / 1000.0), tot,
            scene_id[FRAMES - 1] + 1);
    free(buf); free(accs); free(metas); free(tms); free(scene_id);
    return 0;
}
