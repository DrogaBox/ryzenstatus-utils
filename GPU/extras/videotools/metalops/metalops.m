// Metal rotate/flip/crop/color conversion prototype and test.
// Build: clang -O2 -fobjc-arc -framework Foundation -framework Metal \
//        -framework VideoToolbox -framework CoreVideo -framework CoreMedia metalops.m -o metalops_test
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreVideo/CoreVideo.h>
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <time.h>
#include <string.h>

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static NSString *kOpsSrc = @""
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct Op { uint sw, sh, dw, dh, rot, flip, cropX, cropY, cropW, cropH; };\n"
"kernel void transform_bgra(const device uchar *src [[buffer(0)]], device uchar *dst [[buffer(1)]],\n"
"    constant Op &p [[buffer(2)]], uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= p.dw || gid.y >= p.dh) return;\n"
"    uint x = gid.x, y = gid.y;\n"
"    // crop rectangle in source space, then flip and rotate into destination\n"
"    uint sx = x, sy = y;\n"
"    uint cx, cy;\n"
"    // inverse map destination -> cropped source\n"
"    uint cw = p.cropW, ch = p.cropH;\n"
"    switch (p.rot) {\n"
"      case 0: cx = sx; cy = sy; break;\n"
"      case 90: cx = sy; cy = ch - 1 - sx; break;\n"
"      case 180: cx = cw - 1 - sx; cy = ch - 1 - sy; break;\n"
"      default: cx = cw - 1 - sy; cy = sx; break;\n"
"    }\n"
"    if (p.flip & 1u) cx = cw - 1 - cx;\n"
"    if (p.flip & 2u) cy = ch - 1 - cy;\n"
"    uint ix = p.cropX + cx, iy = p.cropY + cy;\n"
"    if (ix >= p.sw || iy >= p.sh) return;\n"
"    size_t si = ((size_t)iy * p.sw + ix) * 4;\n"
"    size_t di = ((size_t)y * p.dw + x) * 4;\n"
"    dst[di+0] = src[si+0]; dst[di+1] = src[si+1]; dst[di+2] = src[si+2]; dst[di+3] = src[si+3];\n"
"}\n"
"struct Convert { uint w, h, full; };\n"
"kernel void bgra_to_nv12(const device uchar *bgra [[buffer(0)]], device uchar *yPlane [[buffer(1)]],\n"
"    device uchar *uvPlane [[buffer(2)]], constant Convert &p [[buffer(3)]], uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= p.w || gid.y >= p.h) return;\n"
"    size_t i = ((size_t)gid.y * p.w + gid.x) * 4;\n"
"    float b = bgra[i+0], g = bgra[i+1], r = bgra[i+2];\n"
"    float yy = 0.2126f * r + 0.7152f * g + 0.0722f * b;\n"
"    float cb = (b - yy) / 1.8556f, cr = (r - yy) / 1.5748f;\n"
"    float yv = p.full ? yy : 16.0f + yy * 219.0f / 255.0f;\n"
"    float u = p.full ? 128.0f + cb : 128.0f + cb * 224.0f / 255.0f;\n"
"    float v = p.full ? 128.0f + cr : 128.0f + cr * 224.0f / 255.0f;\n"
"    yPlane[(size_t)gid.y * p.w + gid.x] = (uchar)clamp(int(yv + 0.5f), 0, 255);\n"
"    if ((gid.x & 1u) == 0 && (gid.y & 1u) == 0) {\n"
"        size_t ci = ((size_t)(gid.y >> 1) * (p.w >> 1) + (gid.x >> 1)) * 2;\n"
"        uvPlane[ci] = (uchar)clamp(int(u + 0.5f), 0, 255);\n"
"        uvPlane[ci+1] = (uchar)clamp(int(v + 0.5f), 0, 255);\n"
"    }\n"
"}\n";

typedef struct {
    uint32_t sw, sh, dw, dh, rot, flip, cropX, cropY, cropW, cropH;
} OpParams;

static void ref_transform(const uint8_t *src, uint8_t *dst, const OpParams *p) {
    memset(dst, 0, (size_t)p->dw * p->dh * 4);
    for (uint32_t x = 0; x < p->dw; x++)
        for (uint32_t y = 0; y < p->dh; y++) {
            uint32_t sx = x, sy = y, cx, cy, cw = p->cropW, ch = p->cropH;
            switch (p->rot) {
                case 0: cx = sx; cy = sy; break;
                case 90: cx = sy; cy = ch - 1 - sx; break;
                case 180: cx = cw - 1 - sx; cy = ch - 1 - sy; break;
                default: cx = cw - 1 - sy; cy = sx; break;
            }
            if (p->flip & 1u) cx = cw - 1 - cx;
            if (p->flip & 2u) cy = ch - 1 - cy;
            uint32_t ix = p->cropX + cx, iy = p->cropY + cy;
            if (ix >= p->sw || iy >= p->sh) continue;
            size_t si = ((size_t)iy * p->sw + ix) * 4;
            size_t di = ((size_t)y * p->dw + x) * 4;
            memcpy(dst + di, src + si, 4);
        }
}

static int test_transform(id<MTLDevice> dev, id<MTLCommandQueue> q,
                          id<MTLComputePipelineState> pso) {
    const uint32_t SW = 192, SH = 128;
    uint8_t *src = malloc((size_t)SW * SH * 4);
    for (size_t i = 0; i < (size_t)SW * SH; i++) {
        src[4*i+0] = (uint8_t)(i * 7 + 3); src[4*i+1] = (uint8_t)(i * 13 + 5);
        src[4*i+2] = (uint8_t)(i * 29 + 11); src[4*i+3] = 255;
    }
    id<MTLBuffer> bsrc = [dev newBufferWithBytes:src length:(size_t)SW * SH * 4 options:MTLResourceStorageModeShared];
    int ok = 1;
    struct { uint32_t rot, flip, cx, cy, cw, ch; } cases[] = {
        {0, 0, 8, 4, 120, 80}, {90, 0, 0, 0, 128, 96}, {180, 0, 4, 2, 80, 120},
        {270, 0, 0, 0, 64, 64}, {0, 3, 10, 6, 100, 60}, {90, 1, 20, 10, 64, 48}
    };
    for (size_t c = 0; c < sizeof(cases)/sizeof(cases[0]); c++) {
        OpParams p = {SW, SH, 0, 0, cases[c].rot, cases[c].flip,
                      cases[c].cx, cases[c].cy, cases[c].cw, cases[c].ch};
        p.dw = (p.rot == 90 || p.rot == 270) ? p.cropH : p.cropW;
        p.dh = (p.rot == 90 || p.rot == 270) ? p.cropW : p.cropH;
        uint8_t *ref = malloc((size_t)p.dw * p.dh * 4), *got = malloc((size_t)p.dw * p.dh * 4);
        ref_transform(src, ref, &p);
        id<MTLBuffer> bdst = [dev newBufferWithLength:(size_t)p.dw * p.dh * 4 options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setComputePipelineState:pso];
        [e setBuffer:bsrc offset:0 atIndex:0]; [e setBuffer:bdst offset:0 atIndex:1];
        [e setBytes:&p length:sizeof(p) atIndex:2];
        [e dispatchThreads:MTLSizeMake(p.dw, p.dh, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [e endEncoding];
        [cb commit]; [cb waitUntilCompleted];
        memcpy(got, bdst.contents, (size_t)p.dw * p.dh * 4);
        int good = memcmp(ref, got, (size_t)p.dw * p.dh * 4) == 0;
        printf("metalops rot=%u flip=%u crop=%ux%u+%u+%u %ux%u: %s\n",
               p.rot, p.flip, p.cropW, p.cropH, p.cropX, p.cropY, p.dw, p.dh, good ? "BIT-EXACT" : "DIFF");
        ok &= good;
        free(ref); free(got);
    }
    free(src);
    return ok;
}

static int test_convert(id<MTLDevice> dev, id<MTLCommandQueue> q,
                        id<MTLComputePipelineState> pso) {
    const uint32_t W = 192, H = 128;
    uint8_t *bgra = malloc((size_t)W * H * 4);
    for (uint32_t y = 0; y < H; y++)
        for (uint32_t x = 0; x < W; x++) {
            size_t i = ((size_t)y * W + x) * 4;
            bgra[i+0] = (uint8_t)((x * 3 + y * 5) & 255);
            bgra[i+1] = (uint8_t)((x * 7 + y * 11) & 255);
            bgra[i+2] = (uint8_t)((x * 13 + y * 17) & 255);
            bgra[i+3] = 255;
        }
    id<MTLBuffer> bsrc = [dev newBufferWithBytes:bgra length:(size_t)W * H * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> by = [dev newBufferWithLength:(size_t)W * H options:MTLResourceStorageModeShared];
    id<MTLBuffer> buv = [dev newBufferWithLength:(size_t)(W / 2) * (H / 2) * 2 options:MTLResourceStorageModeShared];
    uint32_t params[3] = {W, H, 0};
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:pso];
    [e setBuffer:bsrc offset:0 atIndex:0]; [e setBuffer:by offset:0 atIndex:1];
    [e setBuffer:buv offset:0 atIndex:2];
    [e setBytes:params length:sizeof(params) atIndex:3];
    [e dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [e endEncoding];
    [cb commit]; [cb waitUntilCompleted];
    uint8_t *y = by.contents, *uv = buv.contents;
    int ok = 1, maxd = 0;
    for (uint32_t yy = 0; yy < H && ok; yy++)
        for (uint32_t xx = 0; xx < W; xx++) {
            size_t i = ((size_t)yy * W + xx) * 4;
            double b = bgra[i], g = bgra[i+1], r = bgra[i+2];
            double Y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
            double U = 128.0 + (b - Y) / 1.8556 * 224.0 / 255.0;
            double V = 128.0 + (r - Y) / 1.5748 * 224.0 / 255.0;
            double ey = 16.0 + Y * 219.0 / 255.0;
            int yv = (int)floor(ey + 0.5);
            if (yv < 0) yv = 0; if (yv > 255) yv = 255;
            int d = abs((int)y[(size_t)yy * W + xx] - yv);
            if (d > maxd) maxd = d;
            if ((xx & 1) == 0 && (yy & 1) == 0) {
                size_t ci = ((size_t)(yy / 2) * (W / 2) + xx / 2) * 2;
                int uv_ = (int)floor(U + 0.5), vv = (int)floor(V + 0.5);
                if (uv_ < 0) uv_ = 0; if (uv_ > 255) uv_ = 255;
                if (vv < 0) vv = 0; if (vv > 255) vv = 255;
                int du = abs((int)uv[ci] - uv_), dv = abs((int)uv[ci+1] - vv);
                if (du > maxd) maxd = du; if (dv > maxd) maxd = dv;
            }
        }
    ok = maxd <= 1; /* float vs double rounding at a few codes */
    printf("metalops BGRA->NV12 limited %dx%d: max diff %d (tolerancia 1): %s\n",
           W, H, maxd, ok ? "pass" : "FAIL");
    free(bgra);
    return ok;
}

static double bench_vt_rotate(CVPixelBufferRef src, int reps) {
    VTPixelRotationSessionRef sess = NULL;
    OSStatus st = VTPixelRotationSessionCreate(kCFAllocatorDefault, &sess);
    if (st != noErr) return -1;
    VTSessionSetProperty(sess, kVTPixelRotationPropertyKey_Rotation, kVTRotation_CW90);
    CVPixelBufferRef dst = NULL;
    CVPixelBufferCreate(kCFAllocatorDefault, CVPixelBufferGetHeight(src), CVPixelBufferGetWidth(src),
                        kCVPixelFormatType_32BGRA, NULL, &dst);
    double t0 = now_ms();
    for (int i = 0; i < reps; i++)
        st = VTPixelRotationSessionRotateImage(sess, src, dst);
    double ms = (now_ms() - t0) / reps;
    if (st != noErr) ms = -1;
    if (dst) CVPixelBufferRelease(dst);
    if (sess) CFRelease(sess);
    return ms;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "no Metal device\n"); return 1; }
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kOpsSrc options:nil error:&err];
        if (!lib) { fprintf(stderr, "metal build: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLComputePipelineState> pt = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"transform_bgra"] error:&err];
        id<MTLComputePipelineState> pc = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"bgra_to_nv12"] error:&err];
        if (!pt || !pc) { fprintf(stderr, "pipeline: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        int ok = 1;
        ok &= test_transform(dev, q, pt);
        ok &= test_convert(dev, q, pc);

        /* benchmark 4K BGRA crop+rotate+flip: Metal kernel vs VTPixelRotationSession */
        const uint32_t W = 3840, H = 2160;
        uint8_t *src = calloc((size_t)W * H * 4, 1);
        for (size_t i = 0; i < (size_t)W * H; i++) { src[4*i] = (uint8_t)i; src[4*i+2] = 255; src[4*i+3] = 255; }
        id<MTLBuffer> bsrc = [dev newBufferWithBytes:src length:(size_t)W * H * 4 options:MTLResourceStorageModeShared];
        OpParams p = {W, H, H, W, 90, 0, 0, 0, W, H};
        id<MTLBuffer> bdst = [dev newBufferWithLength:(size_t)W * H * 4 options:MTLResourceStorageModeShared];
        /* warmup */
        for (int i = 0; i < 3; i++) {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:pt]; [e setBuffer:bsrc offset:0 atIndex:0]; [e setBuffer:bdst offset:0 atIndex:1];
            [e setBytes:&p length:sizeof(p) atIndex:2];
            [e dispatchThreads:MTLSizeMake(p.dw, p.dh, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
        }
        const int reps = 20;
        double t0 = now_ms();
        for (int i = 0; i < reps; i++) {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:pt]; [e setBuffer:bsrc offset:0 atIndex:0]; [e setBuffer:bdst offset:0 atIndex:1];
            [e setBytes:&p length:sizeof(p) atIndex:2];
            [e dispatchThreads:MTLSizeMake(p.dw, p.dh, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
        }
        double metal_ms = (now_ms() - t0) / reps;

        CVPixelBufferRef pb = NULL;
        CVPixelBufferCreateWithBytes(kCFAllocatorDefault, W, H, kCVPixelFormatType_32BGRA, src,
                                     W * 4, NULL, NULL, NULL, &pb);
        double vt_ms = bench_vt_rotate(pb, 5);
        printf("metalops 4K rotate 90 bg: Metal %.2f ms, VTPixelRotationSession %.2f ms (%s)\n",
               metal_ms, vt_ms, dev.name.UTF8String);
        if (pb) CVPixelBufferRelease(pb);
        free(src);
        printf("metalops: %s\n", ok ? "all pass" : "FAIL");
        return ok ? 0 : 1;
    }
}
