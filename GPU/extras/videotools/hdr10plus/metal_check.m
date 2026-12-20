// Compares maxrgb_hist.metal against the scalar HDR10+ analyzer and times it.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "hdr10plus.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}
static uint32_t xs(uint32_t *s) {
    uint32_t x = *s;
    x ^= x << 13; x ^= x >> 17; x ^= x << 5;
    return *s = x;
}

static int check_gpu(id<MTLDevice> dev, id<MTLComputePipelineState> pso,
                     int W, int H) {
    h10p_ctx ctx;
    if (h10p_ctx_init(&ctx, W, H)) return 0;
    size_t n = (size_t)W * H;
    uint16_t *g = malloc(n * 2), *b = malloc(n * 2), *r = malloc(n * 2);
    uint32_t *g32 = malloc(n * 4), *b32 = malloc(n * 4), *r32 = malloc(n * 4);
    uint32_t seed = (uint32_t)(W * 131 + H * 17 + 1);
    for (size_t i = 0; i < n; i++) {
        g[i] = xs(&seed) & 1023; b[i] = xs(&seed) & 1023; r[i] = xs(&seed) & 1023;
        g32[i] = g[i]; b32[i] = b[i]; r32[i] = r[i];
    }
    h10p_accum ref;
    h10p_analyze_frame_scalar(&ctx, g, b, r, 10000u, &ref);

    uint32_t tw = (uint32_t)((W + 63) / 64), th = (uint32_t)((H + 63) / 64);
    uint32_t nt = tw * th;
    id<MTLBuffer> bg = [dev newBufferWithBytes:g32 length:n * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> bb = [dev newBufferWithBytes:b32 length:n * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> br = [dev newBufferWithBytes:r32 length:n * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> blut = [dev newBufferWithBytes:ctx.pq_to_tenths length:1024 * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> bhist = [dev newBufferWithLength:(NSUInteger)nt * 1024 * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> bmax = [dev newBufferWithLength:(NSUInteger)nt * 3 * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> bsum = [dev newBufferWithLength:(NSUInteger)nt * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> bnp = [dev newBufferWithLength:(NSUInteger)nt * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> bnb = [dev newBufferWithLength:(NSUInteger)nt * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:pso];
    [enc setBuffer:bg offset:0 atIndex:0];
    [enc setBuffer:bb offset:0 atIndex:1];
    [enc setBuffer:br offset:0 atIndex:2];
    [enc setBuffer:blut offset:0 atIndex:3];
    uint32_t size[2] = {(uint32_t)W, (uint32_t)H};
    uint32_t bright = 10000u;
    [enc setBytes:size length:sizeof(size) atIndex:4];
    [enc setBytes:&bright length:4 atIndex:5];
    [enc setBuffer:bhist offset:0 atIndex:6];
    [enc setBuffer:bmax offset:0 atIndex:7];
    [enc setBuffer:bsum offset:0 atIndex:8];
    [enc setBuffer:bnp offset:0 atIndex:9];
    [enc setBuffer:bnb offset:0 atIndex:10];
    [enc dispatchThreadgroups:MTLSizeMake(tw, th, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "hdr10plus metal: command failed: %s\n", cb.error.localizedDescription.UTF8String);
        return 0;
    }
    h10p_accum got;
    memset(&got, 0, sizeof(got));
    uint32_t *hg = bhist.contents, *mg = bmax.contents;
    uint32_t *sg = bsum.contents, *ng = bnp.contents, *bg2 = bnb.contents;
    for (uint32_t t = 0; t < nt; t++) {
        for (int i = 0; i < H10P_LUT_SIZE; i++) got.hist[i] += hg[(size_t)t * 1024 + i];
        for (int c = 0; c < 3; c++)
            if (mg[t * 3 + c] > got.maxscl_code[c]) got.maxscl_code[c] = mg[t * 3 + c];
        got.sum_tenths += sg[t]; got.npix += ng[t]; got.nbright += bg2[t];
    }
    int ok = 1;
    if (ref.npix != got.npix || ref.sum_tenths != got.sum_tenths || ref.nbright != got.nbright ||
        memcmp(ref.maxscl_code, got.maxscl_code, sizeof(ref.maxscl_code)) ||
        memcmp(ref.hist, got.hist, sizeof(ref.hist))) ok = 0;
    h10p_frame_meta mr, mgo;
    h10p_meta_from_accum(&ctx, &ref, 10000u, &mr);
    h10p_meta_from_accum(&ctx, &got, 10000u, &mgo);
    if (memcmp(&mr, &mgo, sizeof(mr))) ok = 0;
    printf("hdr10plus metal %dx%d: %s maxscl=%u/%u/%u avg=%u p99=%u\n", W, H,
           ok ? "BIT-EXACT" : "DIFF", mgo.maxscl[0], mgo.maxscl[1], mgo.maxscl[2],
           mgo.average_maxrgb, mgo.percentile_val[8]);

    if (W == 1920 && H == 1080 && ok) {
        const int reps = 20;
        double t0 = now_ms();
        for (int rep = 0; rep < reps; rep++) {
            id<MTLCommandBuffer> tb = [q commandBuffer];
            id<MTLComputeCommandEncoder> te = [tb computeCommandEncoder];
            [te setComputePipelineState:pso];
            [te setBuffer:bg offset:0 atIndex:0]; [te setBuffer:bb offset:0 atIndex:1];
            [te setBuffer:br offset:0 atIndex:2]; [te setBuffer:blut offset:0 atIndex:3];
            [te setBytes:size length:sizeof(size) atIndex:4];
            [te setBytes:&bright length:4 atIndex:5];
            [te setBuffer:bhist offset:0 atIndex:6]; [te setBuffer:bmax offset:0 atIndex:7];
            [te setBuffer:bsum offset:0 atIndex:8]; [te setBuffer:bnp offset:0 atIndex:9];
            [te setBuffer:bnb offset:0 atIndex:10];
            [te dispatchThreadgroups:MTLSizeMake(tw, th, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [te endEncoding];
            [tb commit];
            [tb waitUntilCompleted];
        }
        printf("hdr10plus metal 1920x1080: %.2f ms/frame (%d reps, %s)\n",
               (now_ms() - t0) / reps, reps, dev.name.UTF8String);
    }
    free(g); free(b); free(r); free(g32); free(b32); free(r32);
    return ok;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "no Metal device\n"); return 1; }
        NSError *err = nil;
        NSString *src = [NSString stringWithContentsOfFile:@"maxrgb_hist.metal"
                                                  encoding:NSUTF8StringEncoding error:&err];
        if (!src) {
            const char *p = getenv("HDR10PLUS_METAL");
            src = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:p ? p : "hdr10plus/maxrgb_hist.metal"]
                                            encoding:NSUTF8StringEncoding error:&err];
        }
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) { fprintf(stderr, "metal build: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLFunction> fn = [lib newFunctionWithName:@"maxrgb_hist"];
        id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
        if (!pso) { fprintf(stderr, "pipeline: %s\n", err.localizedDescription.UTF8String); return 1; }
        int ok = 1;
        ok &= check_gpu(dev, pso, 256, 192);
        ok &= check_gpu(dev, pso, 321, 177);
        ok &= check_gpu(dev, pso, 1920, 1080);
        printf("hdr10plus metal: %s\n", ok ? "all pass" : "FAIL");
        return ok ? 0 : 1;
    }
}
