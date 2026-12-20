#ifndef MCTF_GEMELO_H
#define MCTF_GEMELO_H
#include "mctf.h"
void mctf_search_block(const mctf_ctx *ctx, const uint8_t *cur,
                       const uint8_t *refs[2], int nrefs, int R,
                       int bx, int by, int bw,
                       int8_t *mvx, int8_t *mvy, uint8_t *refsel,
                       uint32_t *sads, uint32_t *hist);
void mctf_blend_block(const mctf_ctx *ctx, const uint8_t *cur_y,
                      const uint8_t *cur_u, const uint8_t *cur_v,
                      const uint8_t *refy[2], const uint8_t *refu[2],
                      const uint8_t *refv[2],
                      int bx, int by, int bw, uint32_t thr,
                      const int8_t *mvx, const int8_t *mvy,
                      const uint8_t *refsel, const uint32_t *sads,
                      uint8_t *yo, uint8_t *uo, uint8_t *vo);
void mctf_run_gemelo(mctf_ctx *ctx, const uint8_t *y, const uint8_t *u,
                     const uint8_t *v, uint8_t *yo, uint8_t *uo, uint8_t *vo);
#endif
