/* flowmetal.h — GPU float DIS optical flow and interpolation (Metal).
 * Pixel buffers are IOSurface-backed CVPixelBuffer (32BGRA); all stages
 * between the input/output textures stay in GPU buffers. */
#ifndef FLOWMETAL_H
#define FLOWMETAL_H
#include <stdint.h>
#include <CoreVideo/CoreVideo.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct ofm_ctx ofm_ctx;

ofm_ctx *ofm_create(const char *preset);
void ofm_destroy(ofm_ctx *ctx);
int ofm_width(const ofm_ctx *ctx);
int ofm_height(const ofm_ctx *ctx);
int ofm_flow(ofm_ctx *ctx, CVPixelBufferRef a, CVPixelBufferRef b);
int ofm_interp(ofm_ctx *ctx, CVPixelBufferRef a, CVPixelBufferRef b,
               float t, CVPixelBufferRef out);
int ofm_process(ofm_ctx *ctx, CVPixelBufferRef a, CVPixelBufferRef b,
                float t, CVPixelBufferRef out);
/* test/evaluation helper: copy the four full-res float flow planes */
int ofm_copy_flow(ofm_ctx *ctx, float *fx, float *fy, float *bfx, float *bfy);
void ofm_set_profile(ofm_ctx *ctx, int on);
/* times[6] = prep, search, densify, variational, interpolation, total (ms) */
int ofm_get_profile(ofm_ctx *ctx, double times[6]);
int ofm_create_pb(int w, int h, CVPixelBufferRef *out);
int ofm_error(const ofm_ctx *ctx, char *buf, int len);

#ifdef __cplusplus
}
#endif
#endif
