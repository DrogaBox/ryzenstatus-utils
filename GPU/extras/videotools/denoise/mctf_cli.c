/*
 * mctf_cli.c — CLI del filtro temporal (trabajo B).
 *
 *   mctf W H FRAMES [opciones] < entrada.yuv > salida.yuv
 *
 * Entrada y salida: yuv420p (planar, 8 bits), W*H*1.5 bytes por frame.
 * Opciones: --range R (búsqueda ME, defecto 24), --refs 1|2 (defecto 2),
 *   --sigma S (σ de luma; 0 = auto por frame), --sigma-c S,
 *   --gemelo (corre la versión gemelo del kernel MSL en vez de la
 *   referencia), --time (ms por frame por stderr), --csv f.csv.
 */
#define _POSIX_C_SOURCE 200809L
#include "mctf.h"
#include "mctf_gemelo.h"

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
    if (argc < 4) {
        fprintf(stderr, "uso: %s W H FRAMES [--range R] [--refs 1|2] "
                "[--sigma S] [--sigma-c S] [--gemelo] [--time] [--csv f]\n",
                argv[0]);
        return 2;
    }
    int W = atoi(argv[1]), H = atoi(argv[2]);
    long FRAMES = atol(argv[3]);
    int range = 24, refs = 2, sig = 0, sigc = 0, use_gemelo = 0, do_time = 0;
    const char *csv = NULL;
    for (int i = 4; i < argc; i++) {
        if (!strcmp(argv[i], "--range") && i + 1 < argc) range = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--refs") && i + 1 < argc) refs = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--sigma") && i + 1 < argc) sig = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--sigma-c") && i + 1 < argc) sigc = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--gemelo")) use_gemelo = 1;
        else if (!strcmp(argv[i], "--time")) do_time = 1;
        else if (!strcmp(argv[i], "--csv") && i + 1 < argc) csv = argv[++i];
        else { fprintf(stderr, "opción desconocida: %s\n", argv[i]); return 2; }
    }
    mctf_ctx *ctx = mctf_init(W, H, range, refs, sig, sigc);
    if (!ctx) { fprintf(stderr, "parámetros inválidos\n"); return 2; }

    size_t py = (size_t)W * H, pc = py / 4;
    uint8_t *buf = malloc(py + 2 * pc);
    uint8_t *out = malloc(py + 2 * pc);
    FILE *fc = csv ? fopen(csv, "w") : NULL;
    if (csv && !fc) { perror(csv); return 1; }
    if (fc)
        fprintf(fc, "frame,ms,noise_est\n");

    double tot = 0, worst = 0;
    for (long f = 0; f < FRAMES; f++) {
        if (fread(buf, 1, py + 2 * pc, stdin) != py + 2 * pc) {
            fprintf(stderr, "entrada corta en el frame %ld\n", f);
            return 1;
        }
        double t0 = now_ms();
        if (use_gemelo)
            mctf_run_gemelo(ctx, buf, buf + py, buf + py + pc,
                            out, out + py, out + py + pc);
        else
            mctf_filter(ctx, buf, buf + py, buf + py + pc,
                        out, out + py, out + py + pc);
        double ms = now_ms() - t0;
        tot += ms;
        if (ms > worst) worst = ms;
        fwrite(out, 1, py + 2 * pc, stdout);
        if (fc)
            fprintf(fc, "%ld,%.3f,%d\n", f, ms, ctx->noise_est);
    }
    if (do_time)
        fprintf(stderr, "mctf %dx%d: %.3f ms/frame promedio, %.3f ms peor "
                "(%ld frames), ruido estimado final %d\n",
                W, H, tot / FRAMES, worst, FRAMES, ctx->noise_est);
    if (fc) fclose(fc);
    mctf_free(ctx);
    return 0;
}
