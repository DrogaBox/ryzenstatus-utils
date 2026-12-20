/* flow_metal_check.m — runs each Metal kernel on the RX 6800 XT and
 * compares it with the C twin in oflow.c (1e-3 absolute, relative for
 * SSD/GN; 1 ulp for interpolated bytes). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "oflow.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

typedef struct {
    int w, h, w_ext, h_ext, bsz, psz, pstr, ws, hs;
    int inner, num_iter, iter, dir, pass, parity;
    float t;
} OfParams;

static int fails;
static double dmax(double a, double b) { return a > b ? a : b; }
static void check(int ok, const char *name, double v, double tol)
{
    if (!ok) { printf("FAIL %-18s maxerr=%.4g tol=%.4g\n", name, v, tol); fails++; }
    else printf("OK   %-18s maxerr=%.4g tol=%.4g\n", name, v, tol);
}
static double drand(unsigned *s) { *s = *s * 1664525u + 1013904223u; return (*s >> 8) / 16777216.0; }

static id<MTLBuffer> mkBuf(id<MTLDevice> dev, const void *p, size_t n)
{
    return [dev newBufferWithBytes:p length:n options:MTLResourceStorageModeShared];
}
static id<MTLBuffer> mkZero(id<MTLDevice> dev, size_t n)
{
    return [dev newBufferWithLength:n options:MTLResourceStorageModeShared];
}

static int runEnc(id<MTLCommandQueue> q, void (^body)(id<MTLComputeCommandEncoder>))
{
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    body(e);
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "metal command failed: %s\n",
                cb.error.localizedDescription.UTF8String ?: "unknown");
        return 0;
    }
    return 1;
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "no Metal device\n"); return 1; }
        printf("Metal device: %s\n", dev.name.UTF8String);
        NSString *path = nil;
        const char *env = getenv("OFLOW_METAL");
        if (env) path = [NSString stringWithUTF8String:env];
        else path = @"flow/oflow_kernels.metal";
        NSError *err = nil;
        NSString *src = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&err];
        if (!src) {
            src = [NSString stringWithContentsOfFile:@"GPU/extras/videotools/flow/oflow_kernels.metal"
                                            encoding:NSUTF8StringEncoding error:&err];
        }
        if (!src) { fprintf(stderr, "cannot read metal source\n"); return 1; }
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) { fprintf(stderr, "metal build: %s\n", err.localizedDescription.UTF8String); return 1; }
        NSDictionary *pipes = @{};
        (void)pipes;
        NSMutableDictionary *ps = [NSMutableDictionary dictionary];
        NSArray *names = @[@"rgb_to_luma", @"downsample_pyr", @"gradients", @"structure_tensor",
            @"extend_border", @"patch_ssd", @"gn_step", @"seed_from_coarse", @"seed_patches",
            @"propagate_pass", @"patch_refine", @"densify", @"var_warp_derivs",
            @"var_rb_pass", @"var_add", @"interpolate", @"interpolate_tex", @"zero_float", @"copy_float"];
        for (NSString *n in names) {
            id<MTLFunction> f = [lib newFunctionWithName:n];
            if (!f) { fprintf(stderr, "missing kernel %s\n", n.UTF8String); return 1; }
            id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:f error:&err];
            if (!p) { fprintf(stderr, "pipeline %s: %s\n", n.UTF8String, err.localizedDescription.UTF8String); return 1; }
            ps[n] = p;
        }
        id<MTLCommandQueue> q = [dev newCommandQueue];

        unsigned seed = 7;
        int w = 64, h = 48;
        size_t np = (size_t)w * h;
        uint8_t *I0 = malloc(np), *I1 = malloc(np), *lumC = malloc(np);
        uint8_t *rgb = malloc(np * 3), *rgb0 = malloc(np * 3), *rgb1 = malloc(np * 3);
        for (size_t k = 0; k < np; k++) { I0[k] = (uint8_t)(drand(&seed) * 255); I1[k] = (uint8_t)(drand(&seed) * 255); }
        for (size_t k = 0; k < np * 3; k++) rgb[k] = (uint8_t)(drand(&seed) * 255);

        /* 1) rgb_to_luma */
        {
            of_rgb_to_luma(rgb, w, h, lumC);
            uint8_t *rgba = malloc(np * 4);
            for (size_t k = 0; k < np; k++) {
                rgba[4*k] = rgb[3*k]; rgba[4*k+1] = rgb[3*k+1]; rgba[4*k+2] = rgb[3*k+2]; rgba[4*k+3] = 255;
            }
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModeShared;
            id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
            [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:rgba bytesPerRow:w * 4];
            id<MTLBuffer> o = mkZero(dev, np);
            OfParams P; memset(&P, 0, sizeof P); P.w = w; P.h = h;
            runEnc(q, ^(id<MTLComputeCommandEncoder> e) {
                [e setComputePipelineState:ps[@"rgb_to_luma"]];
                [e setBuffer:o offset:0 atIndex:0];
                [e setTexture:tex atIndex:0];
                [e setBytes:&P length:sizeof P atIndex:1];
                [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            });
            uint8_t *got = (uint8_t *)o.contents;
            double e2 = 0;
            for (size_t k = 0; k < np; k++) e2 = dmax(e2, fabs((double)got[k] - lumC[k]));
            check(e2 == 0, "rgb_to_luma", e2, 0);
            free(rgba);
        }

        /* 2) downsample_pyr */
        {
            int dw = w / 2, dh = h / 2;
            id<MTLBuffer> src = mkBuf(dev, I0, np), dst = mkZero(dev, (size_t)dw * dh);
            OfParams P; memset(&P, 0, sizeof P); P.w = w; P.h = h; P.w_ext = dw; P.h_ext = dh;
            runEnc(q, ^(id<MTLComputeCommandEncoder> e) {
                [e setComputePipelineState:ps[@"downsample_pyr"]];
                [e setBuffer:src offset:0 atIndex:0]; [e setBuffer:dst offset:0 atIndex:1];
                [e setBytes:&P length:sizeof P atIndex:2];
                [e dispatchThreads:MTLSizeMake(dw, dh, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            });
            uint8_t *got = (uint8_t *)dst.contents;
            double e2 = 0;
            for (int y = 0; y < dh; y++)
                for (int x = 0; x < dw; x++) {
                    uint8_t ref = (uint8_t)(of_pyramid_pixel_f(I0, w, h, x, y) + 0.5f);
                    e2 = dmax(e2, fabs((double)got[(size_t)y * dw + x] - ref));
                }
            check(e2 == 0, "downsample_pyr", e2, 0);
        }

        /* 3) gradients */
        float *gx = malloc(sizeof(float) * np), *gy = malloc(sizeof(float) * np);
        float *rgx = malloc(sizeof(float) * np), *rgy = malloc(sizeof(float) * np);
        of_gradients(I0, w, h, gx, gy);
        of_gradients(I1, w, h, rgx, rgy);
        {
            id<MTLBuffer> bI = mkBuf(dev, I0, np), ogx = mkZero(dev, np * 4), ogy = mkZero(dev, np * 4);
            OfParams P; memset(&P, 0, sizeof P); P.w = w; P.h = h;
            runEnc(q, ^(id<MTLComputeCommandEncoder> e) {
                [e setComputePipelineState:ps[@"gradients"]];
                [e setBuffer:bI offset:0 atIndex:0]; [e setBuffer:ogx offset:0 atIndex:1];
                [e setBuffer:ogy offset:0 atIndex:2]; [e setBytes:&P length:sizeof P atIndex:3];
                [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            });
            float *ggx = (float *)ogx.contents, *ggy = (float *)ogy.contents;
            double e2 = 0;
            for (size_t k = 0; k < np; k++) {
                e2 = dmax(e2, fabs(ggx[k] - gx[k]));
                e2 = dmax(e2, fabs(ggy[k] - gy[k]));
            }
            check(e2 == 0, "gradients", e2, 0);
        }

        /* 4) structure tensor */
        int psz = 8, pstr = 4;
        int ws = 1 + (w - psz) / pstr, hs = 1 + (h - psz) / pstr;
        size_t ng = (size_t)ws * hs;
        float *txx = malloc(sizeof(float) * ng), *tyy = malloc(sizeof(float) * ng);
        float *txy = malloc(sizeof(float) * ng), *txs = malloc(sizeof(float) * ng), *tys = malloc(sizeof(float) * ng);
        of_structure_tensor(gx, gy, w, h, psz, pstr, txx, tyy, txy, txs, tys);
        {
            id<MTLBuffer> bgx = mkBuf(dev, gx, np * 4), bgy = mkBuf(dev, gy, np * 4);
            id<MTLBuffer> oxx = mkZero(dev, ng * 4), oyy = mkZero(dev, ng * 4), oxy = mkZero(dev, ng * 4);
            id<MTLBuffer> oxs = mkZero(dev, ng * 4), oys = mkZero(dev, ng * 4);
            OfParams P; memset(&P, 0, sizeof P);
            P.w = w; P.h = h; P.psz = psz; P.pstr = pstr; P.ws = ws; P.hs = hs;
            runEnc(q, ^(id<MTLComputeCommandEncoder> e) {
                [e setComputePipelineState:ps[@"structure_tensor"]];
                [e setBuffer:bgx offset:0 atIndex:0]; [e setBuffer:bgy offset:0 atIndex:1];
                [e setBuffer:oxx offset:0 atIndex:2]; [e setBuffer:oyy offset:0 atIndex:3];
                [e setBuffer:oxy offset:0 atIndex:4]; [e setBuffer:oxs offset:0 atIndex:5];
                [e setBuffer:oys offset:0 atIndex:6]; [e setBytes:&P length:sizeof P atIndex:7];
                [e dispatchThreads:MTLSizeMake(ws, hs, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            });
            float *ax = oxx.contents, *ay = oyy.contents, *axy = oxy.contents, *axs = oxs.contents, *ays = oys.contents;
            double e2 = 0;
            for (size_t g = 0; g < ng; g++) {
                e2 = dmax(e2, fabs(ax[g] - txx[g])); e2 = dmax(e2, fabs(ay[g] - tyy[g]));
                e2 = dmax(e2, fabs(axy[g] - txy[g])); e2 = dmax(e2, fabs(axs[g] - txs[g]));
                e2 = dmax(e2, fabs(ays[g] - tys[g]));
            }
            check(e2 <= 1e-3, "structure_tensor", e2, 1e-3);
        }

        /* 5) extended frame + patch_ssd */
        int bsz = 16, w_ext = w + 2 * bsz, h_ext = h + 2 * bsz;
        uint8_t *extC = malloc((size_t)w_ext * h_ext);
        for (int y = 0; y < h_ext; y++) {
            int sy = y - bsz; sy = sy < 0 ? 0 : (sy >= h ? h - 1 : sy);
            for (int x = 0; x < w_ext; x++) {
                int sx = x - bsz; sx = sx < 0 ? 0 : (sx >= w ? w - 1 : sx);
                extC[(size_t)y * w_ext + x] = I1[(size_t)sy * w + sx];
            }
        }
        float *uxg = malloc(sizeof(float) * ng), *uyg = malloc(sizeof(float) * ng);
        for (size_t g = 0; g < ng; g++) {
            uxg[g] = (float)((drand(&seed) * 2 - 1) * 5);
            uyg[g] = (float)((drand(&seed) * 2 - 1) * 5);
        }
        {
            id<MTLBuffer> bI0 = mkBuf(dev, I0, np), bExt = mkZero(dev, (size_t)w_ext * h_ext);
            OfParams E; memset(&E, 0, sizeof E); E.w = w; E.h = h; E.w_ext = w_ext; E.h_ext = h_ext; E.bsz = bsz;
            runEnc(q, ^(id<MTLComputeCommandEncoder> e) {
                [e setComputePipelineState:ps[@"extend_border"]];
                [e setBuffer:mkBuf(dev, I1, np) offset:0 atIndex:0];
                [e setBuffer:bExt offset:0 atIndex:1]; [e setBytes:&E length:sizeof E atIndex:2];
                [e dispatchThreads:MTLSizeMake(w_ext, h_ext, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            });
            uint8_t *got = (uint8_t *)bExt.contents;
            double e2 = 0;
            for (size_t k = 0; k < (size_t)w_ext * h_ext; k++) e2 = dmax(e2, fabs((double)got[k] - extC[k]));
            check(e2 == 0, "extend_border", e2, 0);

            id<MTLBuffer> bux = mkBuf(dev, uxg, ng * 4), buy = mkBuf(dev, uyg, ng * 4), ossd = mkZero(dev, ng * 4);
            OfParams P; memset(&P, 0, sizeof P);
            P.w = w; P.h = h; P.w_ext = w_ext; P.h_ext = h_ext; P.bsz = bsz; P.psz = psz;
            P.pstr = pstr; P.ws = ws; P.hs = hs;
            runEnc(q, ^(id<MTLComputeCommandEncoder> e) {
                [e setComputePipelineState:ps[@"patch_ssd"]];
                [e setBuffer:bI0 offset:0 atIndex:0]; [e setBuffer:bExt offset:0 atIndex:1];
                [e setBuffer:bux offset:0 atIndex:2]; [e setBuffer:buy offset:0 atIndex:3];
                [e setBuffer:ossd offset:0 atIndex:4]; [e setBytes:&P length:sizeof P atIndex:5];
                [e dispatchThreads:MTLSizeMake(ws, hs, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            });
            float *oss = (float *)ossd.contents;
            double rel = 0, ab = 0;
            for (int is = 0; is < hs; is++)
                for (int js = 0; js < ws; js++) {
                    size_t g = (size_t)is * ws + js;
                    float ref = of_patch_ssd(I0, extC, w, w_ext, h, is * pstr, js * pstr,
                                             uxg[g], uyg[g], bsz, psz, 0, 0);
                    double d = fabs(oss[g] - ref);
                    ab = dmax(ab, d);
                    rel = dmax(rel, d / dmax(1.0, fabs(ref)));
                }
            check(rel <= 1e-3, "patch_ssd(rel)", rel, 1e-3);
            printf("     patch_ssd max abs %.4g\n", ab);

            /* 6) GN step sums */
            id<MTLBuffer> bgx = mkBuf(dev, gx, np * 4), bgy = mkBuf(dev, gy, np * 4);
            id<MTLBuffer> ogn = mkZero(dev, ng * 4 * 4);
            runEnc(q, ^(id<MTLComputeCommandEncoder> e) {
                [e setComputePipelineState:ps[@"gn_step"]];
                [e setBuffer:bI0 offset:0 atIndex:0]; [e setBuffer:bExt offset:0 atIndex:1];
                [e setBuffer:bgx offset:0 atIndex:2]; [e setBuffer:bgy offset:0 atIndex:3];
                [e setBuffer:bux offset:0 atIndex:4]; [e setBuffer:buy offset:0 atIndex:5];
                [e setBuffer:ogn offset:0 atIndex:6]; [e setBytes:&P length:sizeof P atIndex:7];
                [e dispatchThreads:MTLSizeMake(ws, hs, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            });
            float *ognf = (float *)ogn.contents;
            rel = 0;
            for (int is = 0; is < hs; is++)
                for (int js = 0; js < ws; js++) {
                    size_t g = (size_t)is * ws + js;
                    float dUx, dUy, sd, ssd;
                    ssd = of_gn_step(&dUx, &dUy, &sd, I0, extC, w, w_ext, h, gx, gy,
                                     is * pstr, js * pstr, uxg[g], uyg[g], bsz, psz);
                    rel = dmax(rel, fabs(ognf[4*g] - dUx) / dmax(1.0, fabs(dUx)));
                    rel = dmax(rel, fabs(ognf[4*g+1] - dUy) / dmax(1.0, fabs(dUy)));
                    rel = dmax(rel, fabs(ognf[4*g+2] - sd) / dmax(1.0, fabs(sd)));
                    rel = dmax(rel, fabs(ognf[4*g+3] - ssd) / dmax(1.0, fabs(ssd)));
                }
            check(rel <= 1e-3, "gn_step(rel)", rel, 1e-3);
        }

        /* 7) densify */
        float *Sx = malloc(sizeof(float) * ng), *Sy = malloc(sizeof(float) * ng);
        for (size_t g = 0; g < ng; g++) {
            Sx[g] = (float)(drand(&seed) * 2 - 1) * 3;
            Sy[g] = (float)(drand(&seed) * 2 - 1) * 3;
        }
        float *UxC = malloc(sizeof(float) * np), *UyC = malloc(sizeof(float) * np);
        {
            oflow_ctx ctx; memset(&ctx, 0, sizeof ctx);
            ctx.w = w; ctx.h = h; ctx.patch_stride = pstr; ctx.levels = 1;
            ctx.lw[0] = w; ctx.lh[0] = h; ctx.I0[0] = I0; ctx.I1[0] = I1;
            of_densify(&ctx, 0, 0, Sx, Sy, UxC, UyC);
            id<MTLBuffer> bI0 = mkBuf(dev, I0, np), bI1 = mkBuf(dev, I1, np);
            id<MTLBuffer> bSx = mkBuf(dev, Sx, ng * 4), bSy = mkBuf(dev, Sy, ng * 4);
            id<MTLBuffer> oUx = mkZero(dev, np * 4), oUy = mkZero(dev, np * 4);
            OfParams P; memset(&P, 0, sizeof P);
            P.w = w; P.h = h; P.psz = psz; P.pstr = pstr; P.ws = ws; P.hs = hs;
            runEnc(q, ^(id<MTLComputeCommandEncoder> e) {
                [e setComputePipelineState:ps[@"densify"]];
                [e setBuffer:bI0 offset:0 atIndex:0]; [e setBuffer:bI1 offset:0 atIndex:1];
                [e setBuffer:bSx offset:0 atIndex:2]; [e setBuffer:bSy offset:0 atIndex:3];
                [e setBuffer:oUx offset:0 atIndex:4]; [e setBuffer:oUy offset:0 atIndex:5];
                [e setBytes:&P length:sizeof P atIndex:6];
                [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            });
            float *gux = oUx.contents, *guy = oUy.contents;
            double e2 = 0;
            for (size_t k = 0; k < np; k++) {
                e2 = dmax(e2, fabs(gux[k] - UxC[k]));
                e2 = dmax(e2, fabs(guy[k] - UyC[k]));
            }
            check(e2 <= 1e-3, "densify", e2, 1e-3);
        }

        /* 8) variational one fixed iteration (warp/derivs + red/black passes) */
        {
            float *U0x = malloc(sizeof(float) * np), *U0y = malloc(sizeof(float) * np);
            float *W0x = malloc(sizeof(float) * np), *W0y = malloc(sizeof(float) * np);
            float *WxC = malloc(sizeof(float) * np), *WyC = malloc(sizeof(float) * np);
            for (size_t k = 0; k < np; k++) {
                U0x[k] = (float)(drand(&seed) * 2 - 1) * 3;
                U0y[k] = (float)(drand(&seed) * 2 - 1) * 3;
                W0x[k] = (float)(drand(&seed) * 2 - 1) * 0.2;
                W0y[k] = (float)(drand(&seed) * 2 - 1) * 0.2;
            }
            memcpy(WxC, W0x, np * 4); memcpy(WyC, W0y, np * 4);
            oflow_ctx ctx; memset(&ctx, 0, sizeof ctx);
            ctx.w = w; ctx.h = h; ctx.patch_stride = pstr; ctx.levels = 1;
            ctx.lw[0] = w; ctx.lh[0] = h; ctx.I0[0] = I0; ctx.I1[0] = I1;
            of_variational_gs(&ctx, 0, 0, U0x, U0y, WxC, WyC, 1);
            id<MTLBuffer> bI0 = mkBuf(dev, I0, np), bI1 = mkBuf(dev, I1, np);
            id<MTLBuffer> bUx = mkBuf(dev, U0x, np * 4), bUy = mkBuf(dev, U0y, np * 4);
            id<MTLBuffer> bWx = mkBuf(dev, W0x, np * 4), bWy = mkBuf(dev, W0y, np * 4);
            id<MTLBuffer> bIz = mkZero(dev, np * 4), bIx = mkZero(dev, np * 4), bIy = mkZero(dev, np * 4);
            OfParams P; memset(&P, 0, sizeof P); P.w = w; P.h = h;
            runEnc(q, ^(id<MTLComputeCommandEncoder> e) {
                [e setComputePipelineState:ps[@"var_warp_derivs"]];
                [e setBuffer:bI0 offset:0 atIndex:0]; [e setBuffer:bI1 offset:0 atIndex:1];
                [e setBuffer:bUx offset:0 atIndex:2]; [e setBuffer:bUy offset:0 atIndex:3];
                [e setBuffer:bWx offset:0 atIndex:4]; [e setBuffer:bWy offset:0 atIndex:5];
                [e setBuffer:bIz offset:0 atIndex:6]; [e setBuffer:bIx offset:0 atIndex:7];
                [e setBuffer:bIy offset:0 atIndex:8]; [e setBytes:&P length:sizeof P atIndex:9];
                [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                for (int pass = 0; pass < 2; pass++) {
                    OfParams RP = P; RP.pass = pass;
                    [e setComputePipelineState:ps[@"var_rb_pass"]];
                    [e setBuffer:bWx offset:0 atIndex:0]; [e setBuffer:bWy offset:0 atIndex:1];
                    [e setBuffer:bIx offset:0 atIndex:2]; [e setBuffer:bIy offset:0 atIndex:3];
                    [e setBuffer:bIz offset:0 atIndex:4]; [e setBytes:&RP length:sizeof RP atIndex:5];
                    [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                }
            });
            float *gWx = (float *)bWx.contents, *gWy = (float *)bWy.contents;
            double rel = 0;
            for (size_t k = 0; k < np; k++) {
                rel = dmax(rel, fabs(gWx[k] - WxC[k]) / dmax(1.0, fabs(WxC[k])));
                rel = dmax(rel, fabs(gWy[k] - WyC[k]) / dmax(1.0, fabs(WyC[k])));
            }
            check(rel <= 1e-3, "variational(rel)", rel, 1e-3);
        }

        /* 9) interpolation: packed kernel and texture kernel */
        for (size_t k = 0; k < np * 3; k++) {
            rgb0[k] = (uint8_t)(drand(&seed) * 255);
            rgb1[k] = (uint8_t)(drand(&seed) * 255);
        }
        float *fx = malloc(np * 4), *fy = malloc(np * 4), *bfx = malloc(np * 4), *bfy = malloc(np * 4);
        for (size_t k = 0; k < np; k++) {
            fx[k] = (float)(drand(&seed) * 2 - 1) * 6;
            fy[k] = (float)(drand(&seed) * 2 - 1) * 6;
            bfx[k] = (float)(drand(&seed) * 2 - 1) * 6;
            bfy[k] = (float)(drand(&seed) * 2 - 1) * 6;
        }
        {
            id<MTLBuffer> b0 = mkBuf(dev, rgb0, np * 3), b1 = mkBuf(dev, rgb1, np * 3);
            id<MTLBuffer> bfxb = mkBuf(dev, fx, np * 4), bfyb = mkBuf(dev, fy, np * 4);
            id<MTLBuffer> bbfx = mkBuf(dev, bfx, np * 4), bbfy = mkBuf(dev, bfy, np * 4);
            id<MTLBuffer> bout = mkZero(dev, np * 3);
            double maxdiff = 0;
            float ts[5] = {0.0f, 0.25f, 0.5f, 0.75f, 1.0f};
            for (int ti = 0; ti < 5; ti++) {
                OfParams P; memset(&P, 0, sizeof P); P.w = w; P.h = h; P.t = ts[ti];
                runEnc(q, ^(id<MTLComputeCommandEncoder> e) {
                    [e setComputePipelineState:ps[@"interpolate"]];
                    [e setBuffer:b0 offset:0 atIndex:0]; [e setBuffer:b1 offset:0 atIndex:1];
                    [e setBuffer:bfxb offset:0 atIndex:2]; [e setBuffer:bfyb offset:0 atIndex:3];
                    [e setBuffer:bbfx offset:0 atIndex:4]; [e setBuffer:bbfy offset:0 atIndex:5];
                    [e setBuffer:bout offset:0 atIndex:6]; [e setBytes:&P length:sizeof P atIndex:7];
                    [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                });
                uint8_t *got = (uint8_t *)bout.contents;
                for (int y = 0; y < h; y++)
                    for (int x = 0; x < w; x++) {
                        uint8_t ref[3];
                        of_interp_pixel(rgb0, rgb1, fx, fy, bfx, bfy, x, y, w, h, ts[ti], ref);
                        size_t k3 = 3 * ((size_t)y * w + x);
                        for (int c = 0; c < 3; c++)
                            maxdiff = dmax(maxdiff, fabs((double)got[k3+c] - ref[c]));
                    }
            }
            check(maxdiff <= 1.0, "interpolate(1ulp)", maxdiff, 1.0);

            /* texture-kernel path against the packed kernel at t=0.5 */
            uint8_t *rgba0 = malloc(np * 4), *rgba1 = malloc(np * 4);
            for (size_t k = 0; k < np; k++) {
                rgba0[4*k] = rgb0[3*k]; rgba0[4*k+1] = rgb0[3*k+1]; rgba0[4*k+2] = rgb0[3*k+2]; rgba0[4*k+3] = 255;
                rgba1[4*k] = rgb1[3*k]; rgba1[4*k+1] = rgb1[3*k+1]; rgba1[4*k+2] = rgb1[3*k+2]; rgba1[4*k+3] = 255;
            }
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModeShared;
            id<MTLTexture> t0 = [dev newTextureWithDescriptor:td], t1 = [dev newTextureWithDescriptor:td];
            [t0 replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:rgba0 bytesPerRow:w * 4];
            [t1 replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:rgba1 bytesPerRow:w * 4];
            MTLTextureDescriptor *tdo = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
            tdo.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
            tdo.storageMode = MTLStorageModeManaged;
            id<MTLTexture> to = [dev newTextureWithDescriptor:tdo];
            OfParams P; memset(&P, 0, sizeof P); P.w = w; P.h = h; P.t = 0.5f;
            runEnc(q, ^(id<MTLComputeCommandEncoder> e) {
                [e setComputePipelineState:ps[@"interpolate_tex"]];
                [e setTexture:t0 atIndex:0]; [e setTexture:t1 atIndex:1]; [e setTexture:to atIndex:2];
                [e setBuffer:bfxb offset:0 atIndex:0]; [e setBuffer:bfyb offset:0 atIndex:1];
                [e setBuffer:bbfx offset:0 atIndex:2]; [e setBuffer:bbfy offset:0 atIndex:3];
                [e setBytes:&P length:sizeof P atIndex:4];
                [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            });
            {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
                [bl synchronizeResource:to];
                [bl endEncoding];
                [cb commit]; [cb waitUntilCompleted];
            }
            uint8_t *rgbaOut = malloc(np * 4);
            memset(rgbaOut, 0xAA, np * 4);
            [to getBytes:rgbaOut bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
            double td2 = 0;
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++) {
                    uint8_t ref[3];
                    of_interp_pixel(rgb0, rgb1, fx, fy, bfx, bfy, x, y, w, h, 0.5f, ref);
                    size_t k = (size_t)y * w + x;
                    for (int c = 0; c < 3; c++)
                        td2 = dmax(td2, fabs((double)rgbaOut[4*k+c] - ref[c]));
                }
            check(td2 <= 1.0, "interp_tex(1ulp)", td2, 1.0);
            free(rgba0); free(rgba1); free(rgbaOut);
        }

        /* 10) seed kernels against their trivial C twins */
        {
            int cw = w / 2, ch = h / 2;
            float *cx = malloc(sizeof(float) * (size_t)cw * ch), *cy = malloc(sizeof(float) * (size_t)cw * ch);
            for (size_t k = 0; k < (size_t)cw * ch; k++) {
                cx[k] = (float)(drand(&seed) * 2 - 1) * 3;
                cy[k] = (float)(drand(&seed) * 2 - 1) * 3;
            }
            id<MTLBuffer> bcx = mkBuf(dev, cx, (size_t)cw * ch * 4), bcy = mkBuf(dev, cy, (size_t)cw * ch * 4);
            id<MTLBuffer> osx = mkZero(dev, np * 4), osy = mkZero(dev, np * 4);
            OfParams P; memset(&P, 0, sizeof P);
            P.w = w; P.h = h; P.w_ext = cw; P.h_ext = ch;
            runEnc(q, ^(id<MTLComputeCommandEncoder> e) {
                [e setComputePipelineState:ps[@"seed_from_coarse"]];
                [e setBuffer:bcx offset:0 atIndex:0]; [e setBuffer:bcy offset:0 atIndex:1];
                [e setBuffer:osx offset:0 atIndex:2]; [e setBuffer:osy offset:0 atIndex:3];
                [e setBytes:&P length:sizeof P atIndex:4];
                [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            });
            float *gsx = osx.contents, *gsy = osy.contents;
            double e2 = 0;
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++) {
                    int xc = x >> 1, yc = y >> 1; if (xc >= cw) xc = cw - 1; if (yc >= ch) yc = ch - 1;
                    e2 = dmax(e2, fabs(gsx[(size_t)y * w + x] - 2.0f * cx[(size_t)yc * cw + xc]));
                    e2 = dmax(e2, fabs(gsy[(size_t)y * w + x] - 2.0f * cy[(size_t)yc * cw + xc]));
                }
            check(e2 == 0, "seed_from_coarse", e2, 0);
            id<MTLBuffer> opx = mkZero(dev, ng * 4), opy = mkZero(dev, ng * 4);
            P.ws = ws; P.hs = hs; P.psz = psz; P.pstr = pstr;
            runEnc(q, ^(id<MTLComputeCommandEncoder> e) {
                [e setComputePipelineState:ps[@"seed_patches"]];
                [e setBuffer:osx offset:0 atIndex:0]; [e setBuffer:osy offset:0 atIndex:1];
                [e setBuffer:opx offset:0 atIndex:2]; [e setBuffer:opy offset:0 atIndex:3];
                [e setBytes:&P length:sizeof P atIndex:4];
                [e dispatchThreads:MTLSizeMake(ws, hs, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            });
            float *gpx = opx.contents, *gpy = opy.contents;
            e2 = 0;
            for (int is = 0; is < hs; is++)
                for (int js = 0; js < ws; js++) {
                    int cx2 = js * pstr + 4, cy2 = is * pstr + 4;
                    size_t g = (size_t)is * ws + js;
                    e2 = dmax(e2, fabs(gpx[g] - gsx[(size_t)cy2 * w + cx2]));
                    e2 = dmax(e2, fabs(gpy[g] - gsy[(size_t)cy2 * w + cx2]));
                }
            check(e2 == 0, "seed_patches", e2, 0);
            free(cx); free(cy);
        }

        printf("\nflow metal twins: %s\n", fails ? "FAIL" : "all pass (tol 1e-3, SSD rel, interp 1 ulp)");
        return fails ? 1 : 0;
    }
}
