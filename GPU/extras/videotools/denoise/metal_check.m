// Runs mctf.metal on the GPU and compares every filtered frame with the C twin.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "mctf.h"
#include "mctf_gemelo.h"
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
static void gen_frame(uint8_t *y, uint8_t *u, uint8_t *v, int W, int H,
                      int t, uint32_t *seed, int noise) {
    for (int j = 0; j < H; j++)
        for (int i = 0; i < W; i++) {
            int base = ((i / 32 + t) % 2) ? 90 : 160;
            int sq = ((i - 8 * t) / 24 + (j + 5 * t) / 24) % 2 ? 60 : 0;
            int n = noise ? (int)(xs(seed) % (2 * noise + 1)) - noise : 0;
            int x = base + sq + n;
            if (x < 0) x = 0;
            if (x > 255) x = 255;
            y[j * W + i] = (uint8_t)x;
        }
    for (int j = 0; j < H / 2; j++)
        for (int i = 0; i < W / 2; i++) {
            int nu = noise ? (int)(xs(seed) % (2 * noise + 1)) - noise : 0;
            int nv = noise ? (int)(xs(seed) % (2 * noise + 1)) - noise : 0;
            u[j * (W / 2) + i] = (uint8_t)(110 + nu);
            v[j * (W / 2) + i] = (uint8_t)(140 + nv);
        }
}

static int run_case(id<MTLDevice> dev, id<MTLComputePipelineState> search,
                    id<MTLComputePipelineState> blend, int W, int H, int frames,
                    int range, int refs, int sigma, int noise) {
    mctf_ctx *ref = mctf_init(W, H, range, refs, sigma, sigma);
    mctf_ctx *cpu = mctf_init(W, H, range, refs, sigma, sigma);
    if (!ref || !cpu) return 0;
    size_t py = (size_t)W * H, pc = py / 4;
    uint8_t *y = calloc(py, 1), *u = calloc(pc, 1), *v = calloc(pc, 1);
    uint8_t *ro = calloc(py, 1), *ru = calloc(pc, 1), *rv = calloc(pc, 1);
    uint8_t *go = calloc(py, 1), *gu = calloc(pc, 1), *gv = calloc(pc, 1);
    uint8_t *prev_y[2] = {calloc(py, 1), calloc(py, 1)};
    uint8_t *prev_u[2] = {calloc(pc, 1), calloc(pc, 1)};
    uint8_t *prev_v[2] = {calloc(pc, 1), calloc(pc, 1)};
    int bw = W / MCTF_BLOCK, bh = H / MCTF_BLOCK, nblocks = bw * bh;
    size_t cw = (size_t)W / 2, ch = py ? (size_t)H / 2 : 0;
    (void)ch;

    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLBuffer> bmvx = [dev newBufferWithLength:nblocks options:MTLResourceStorageModeShared];
    id<MTLBuffer> bmvy = [dev newBufferWithLength:nblocks options:MTLResourceStorageModeShared];
    id<MTLBuffer> bsel = [dev newBufferWithLength:nblocks options:MTLResourceStorageModeShared];
    id<MTLBuffer> bsad = [dev newBufferWithLength:(NSUInteger)nblocks * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> bhist = [dev newBufferWithLength:65537u * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> bwtab = [dev newBufferWithBytes:cpu->wtab_luma length:512 options:MTLResourceStorageModeShared];
    id<MTLBuffer> bwtabc = [dev newBufferWithBytes:cpu->wtab_chroma length:512 options:MTLResourceStorageModeShared];

    uint32_t seed = W * 65537u + H * 31u + frames;
    int ok = 1, frame_count = 0;
    int t_refs = refs;
    double gpu_ms = 0;
    for (int f = 0; f < frames; f++) {
        gen_frame(y, u, v, W, H, f, &seed, noise);
        mctf_filter(ref, y, u, v, ro, ru, rv);
        mctf_run_gemelo(cpu, y, u, v, go, gu, gv);
        int nrefs = frame_count >= t_refs ? t_refs : frame_count;
        if (nrefs == 0) {
            memcpy(go, y, py); memcpy(gu, u, pc); memcpy(gv, v, pc);
        } else {
            double t0 = now_ms();
            int sigma_eff = ref->sigma_luma > 0 ? ref->sigma_luma
                          : (cpu->noise_est < 1 ? 1 : cpu->noise_est > 64 ? 64 : cpu->noise_est);
            uint32_t thr = (uint32_t)MCTF_BLOCK * MCTF_BLOCK * 3u * (uint32_t)sigma_eff;
            id<MTLBuffer> bcy = [dev newBufferWithBytes:y length:py options:MTLResourceStorageModeShared];
            id<MTLBuffer> bcu = [dev newBufferWithBytes:u length:pc options:MTLResourceStorageModeShared];
            id<MTLBuffer> bcv = [dev newBufferWithBytes:v length:pc options:MTLResourceStorageModeShared];
            id<MTLBuffer> br0y = [dev newBufferWithBytes:prev_y[0] length:py options:MTLResourceStorageModeShared];
            id<MTLBuffer> br0u = [dev newBufferWithBytes:prev_u[0] length:pc options:MTLResourceStorageModeShared];
            id<MTLBuffer> br0v = [dev newBufferWithBytes:prev_v[0] length:pc options:MTLResourceStorageModeShared];
            id<MTLBuffer> br1y = [dev newBufferWithBytes:prev_y[1] length:py options:MTLResourceStorageModeShared];
            id<MTLBuffer> br1u = [dev newBufferWithBytes:prev_u[1] length:pc options:MTLResourceStorageModeShared];
            id<MTLBuffer> br1v = [dev newBufferWithBytes:prev_v[1] length:pc options:MTLResourceStorageModeShared];
            id<MTLBuffer> byo = [dev newBufferWithLength:py options:MTLResourceStorageModeShared];
            id<MTLBuffer> buo = [dev newBufferWithLength:pc options:MTLResourceStorageModeShared];
            id<MTLBuffer> bvo = [dev newBufferWithLength:pc options:MTLResourceStorageModeShared];
            memcpy(byo.contents, y, py); memcpy(buo.contents, u, pc); memcpy(bvo.contents, v, pc);
            memset(bhist.contents, 0, 65537u * 4);
            uint32_t size[2] = {(uint32_t)W, (uint32_t)H};
            uint32_t bw32 = (uint32_t)bw;
            int rng = range, nr = nrefs;
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:search];
            [e setBuffer:bcy offset:0 atIndex:0]; [e setBuffer:br0y offset:0 atIndex:1];
            [e setBuffer:br1y offset:0 atIndex:2];
            [e setBytes:size length:sizeof(size) atIndex:3];
            [e setBytes:&rng length:4 atIndex:4]; [e setBytes:&nr length:4 atIndex:5];
            [e setBytes:&bw32 length:4 atIndex:6];
            [e setBuffer:bmvx offset:0 atIndex:7]; [e setBuffer:bmvy offset:0 atIndex:8];
            [e setBuffer:bsel offset:0 atIndex:9]; [e setBuffer:bsad offset:0 atIndex:10];
            [e setBuffer:bhist offset:0 atIndex:11];
            [e dispatchThreads:MTLSizeMake((NSUInteger)bw, (NSUInteger)bh, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [e endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) {
                fprintf(stderr, "search failed: %s\n", cb.error.localizedDescription.UTF8String);
                ok = 0; break;
            }
            uint32_t *hg = bhist.contents, *sg = bsad.contents;
            uint32_t total = 0, half = (uint32_t)nblocks / 2, med = 0;
            for (uint32_t s2 = 0; s2 <= 256u * MCTF_BLOCK * MCTF_BLOCK; s2++) {
                total += hg[s2];
                if (total > half) { med = s2; break; }
            }
            (void)sg;
            cpu->noise_est = (int)(med / (MCTF_BLOCK * MCTF_BLOCK));
            if (cpu->noise_est < 0) cpu->noise_est = 0;
            if (cpu->noise_est > 255) cpu->noise_est = 255;
            id<MTLCommandBuffer> cb2 = [q commandBuffer];
            id<MTLComputeCommandEncoder> e2 = [cb2 computeCommandEncoder];
            [e2 setComputePipelineState:blend];
            [e2 setBuffer:bcy offset:0 atIndex:0]; [e2 setBuffer:bcu offset:0 atIndex:1];
            [e2 setBuffer:bcv offset:0 atIndex:2]; [e2 setBuffer:br0y offset:0 atIndex:3];
            [e2 setBuffer:br0u offset:0 atIndex:4]; [e2 setBuffer:br0v offset:0 atIndex:5];
            [e2 setBuffer:br1y offset:0 atIndex:6]; [e2 setBuffer:br1u offset:0 atIndex:7];
            [e2 setBuffer:br1v offset:0 atIndex:8];
            [e2 setBytes:size length:sizeof(size) atIndex:9];
            [e2 setBytes:&thr length:4 atIndex:10];
            [e2 setBuffer:bwtab offset:0 atIndex:11]; [e2 setBuffer:bwtabc offset:0 atIndex:12];
            [e2 setBuffer:bmvx offset:0 atIndex:13]; [e2 setBuffer:bmvy offset:0 atIndex:14];
            [e2 setBuffer:bsel offset:0 atIndex:15]; [e2 setBuffer:bsad offset:0 atIndex:16];
            [e2 setBuffer:byo offset:0 atIndex:17]; [e2 setBuffer:buo offset:0 atIndex:18];
            [e2 setBuffer:bvo offset:0 atIndex:19];
            [e2 setBytes:&bw32 length:4 atIndex:20];
            [e2 dispatchThreads:MTLSizeMake((NSUInteger)bw, (NSUInteger)bh, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [e2 endEncoding];
            [cb2 commit];
            [cb2 waitUntilCompleted];
            if (cb2.status != MTLCommandBufferStatusCompleted) {
                fprintf(stderr, "mctf metal: %s\n", cb2.error.localizedDescription.UTF8String);
                ok = 0; break;
            }
            memcpy(go, byo.contents, py); memcpy(gu, buo.contents, pc); memcpy(gv, bvo.contents, pc);
            /* edges the kernels do not touch copy the current frame */
            if (W % MCTF_BLOCK || H % MCTF_BLOCK) {
                for (int j = 0; j < H; j++) {
                    int x0 = j < bh * MCTF_BLOCK ? bw * MCTF_BLOCK : 0;
                    if (x0 < W) memcpy(go + (size_t)j * W + x0, y + (size_t)j * W + x0, (size_t)(W - x0));
                }
            }
            if ((W / 2) % MCTF_CHROMA_BLOCK || (H / 2) % MCTF_CHROMA_BLOCK) {
                for (int j = 0; j < H / 2; j++) {
                    int x0 = j < bh * MCTF_CHROMA_BLOCK ? bw * MCTF_CHROMA_BLOCK : 0;
                    if (x0 < W / 2) {
                        memcpy(gu + (size_t)j * cw + x0, u + (size_t)j * cw + x0, (size_t)(W / 2 - x0));
                        memcpy(gv + (size_t)j * cw + x0, v + (size_t)j * cw + x0, (size_t)(W / 2 - x0));
                    }
                }
            }
            gpu_ms += now_ms() - t0;
        }
        if (memcmp(ro, go, py) || memcmp(ru, gu, pc) || memcmp(rv, gv, pc)) {
            int yl = memcmp(ro, go, py) != 0, ul = memcmp(ru, gu, pc) != 0, vl = memcmp(rv, gv, pc) != 0;
            printf("mctf metal %dx%d refs=%d sigma=%d frame %d: DIFF (luma=%d chromaU=%d chromaV=%d)\n",
                   W, H, refs, sigma, f, yl, ul, vl);
            if (yl) {
                for (size_t k = 0; k < py; k++) if (ro[k] != go[k]) {
                    printf("  first luma diff at (%zu,%zu): ref=%u gpu=%u\n", k % W, k / W, ro[k], go[k]);
                    break;
                }
            }
            ok = 0; break;
        }
        if (frame_count >= refs) { /* rotate original references */ }
        if (refs == 2) {
            memcpy(prev_y[1], prev_y[0], py); memcpy(prev_u[1], prev_u[0], pc); memcpy(prev_v[1], prev_v[0], pc);
        }
        memcpy(prev_y[0], y, py); memcpy(prev_u[0], u, pc); memcpy(prev_v[0], v, pc);
        frame_count++;
        if (f == 0) memcpy(go, y, py), memcpy(gu, u, pc), memcpy(gv, v, pc);
    }
    if (ok && ref->noise_est != cpu->noise_est) {
        printf("mctf metal: noise %d != %d\n", ref->noise_est, cpu->noise_est);
        ok = 0;
    }
    printf("mctf metal %dx%d refs=%d sigma=%d ruido=%d: %s noise_est=%d", W, H, refs, sigma, noise,
           ok ? "BIT-EXACT" : "DIFF", ref->noise_est);
    if (W == 1920 && H == 1080) printf(" %.2f ms/frame GPU", gpu_ms / frames);
    printf("\n");
    mctf_free(ref); mctf_free(cpu);
    free(y); free(u); free(v); free(ro); free(ru); free(rv); free(go); free(gu); free(gv);
    for (int i = 0; i < 2; i++) { free(prev_y[i]); free(prev_u[i]); free(prev_v[i]); }
    return ok;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "no Metal device\n"); return 1; }
        NSError *err = nil;
        NSString *src = [NSString stringWithContentsOfFile:@"mctf.metal" encoding:NSUTF8StringEncoding error:&err];
        if (!src) {
            const char *p = getenv("MCTF_METAL");
            src = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:p ? p : "denoise/mctf.metal"] encoding:NSUTF8StringEncoding error:&err];
        }
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) { fprintf(stderr, "metal build: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"mctf_search"] error:&err];
        id<MTLComputePipelineState> pb = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"mctf_blend"] error:&err];
        if (!ps || !pb) { fprintf(stderr, "pipeline: %s\n", err.localizedDescription.UTF8String); return 1; }
        int ok = 1;
        ok &= run_case(dev, ps, pb, 192, 128, 5, 4, 1, 8, 4);
        ok &= run_case(dev, ps, pb, 192, 128, 5, 4, 2, 8, 4);
        ok &= run_case(dev, ps, pb, 208, 144, 4, 3, 2, 12, 3);
        ok &= run_case(dev, ps, pb, 1920, 1080, 6, 4, 2, 8, 4);
        printf("mctf metal: %s\n", ok ? "all pass" : "FAIL");
        return ok ? 0 : 1;
    }
}
