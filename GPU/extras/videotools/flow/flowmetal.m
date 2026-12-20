/* flowmetal.m — chained Metal implementation of the float DIS flow and
 * bidirectional interpolation.  Input/output frames are CVPixelBuffer
 * textures; every intermediate stage is a Metal buffer on the GPU. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <CoreVideo/CoreVideo.h>
#include "flowmetal.h"
#include "oflow.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef struct {
    int w, h, w_ext, h_ext, bsz, psz, pstr, ws, hs;
    int inner, num_iter, iter, dir, pass, parity;
    float t;
} OfParams;

static double now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

@interface OFlowMetal : NSObject
@property (nonatomic, strong) id<MTLDevice> dev;
@property (nonatomic, strong) id<MTLCommandQueue> queue;
@property (nonatomic, assign) CVMetalTextureCacheRef texCache;
@property (nonatomic, strong) NSDictionary<NSString *, id<MTLComputePipelineState>> *pipes;
@property (nonatomic, strong) NSArray<id<MTLBuffer>> *i0, *i1, *gx0, *gy0, *gx1, *gy1;
@property (nonatomic, strong) NSArray<id<MTLBuffer>> *txx, *tyy, *txy, *txs, *tys;
@property (nonatomic, strong) NSArray<id<MTLBuffer>> *sx0, *sy0, *sx1, *sy1;
@property (nonatomic, strong) NSArray<id<MTLBuffer>> *u0x, *u0y, *u1x, *u1y;
@property (nonatomic, strong) id<MTLBuffer> seedX, seedY, propX, propY, ssdTmp, gnTmp;
@property (nonatomic, strong) id<MTLBuffer> densX, densY, varIz, varIx, varIy, varWx, varWy;
@property (nonatomic, strong) id<MTLBuffer> extBuf;
@property (nonatomic, assign) int width, height, levels;
@property (nonatomic, assign) oflow_preset preset;
@property (nonatomic, assign) int hasFlow;
@property (nonatomic, assign) int profileOn;
@property (nonatomic, assign) int sweepPairs;
@property (nonatomic, assign) int rounds;
@property (nonatomic, strong) NSString *lastError;
@property (nonatomic, assign) double lastTotalMs;
@end

@interface OFlowMetal () {
    int _lw[OF_LEVELS], _lh[OF_LEVELS], _ws[OF_LEVELS], _hs[OF_LEVELS];
    double _stageMs[5];
}
@end

@implementation OFlowMetal

- (instancetype)initWithPreset:(const oflow_preset *)preset
{
    self = [super init];
    if (!self) return nil;
    _preset = *preset;
    _sweepPairs = 2;
    _rounds = 2;
    const char *sw = getenv("OFLOW_SWEEPS");
    if (sw) _sweepPairs = atoi(sw) > 0 ? atoi(sw) : 1;
    const char *rd = getenv("OFLOW_ROUNDS");
    if (rd) _rounds = atoi(rd) > 0 ? atoi(rd) : 2;
    _dev = MTLCreateSystemDefaultDevice();
    if (!_dev) { _lastError = @"no Metal device"; return nil; }
    _queue = [_dev newCommandQueue];
    CVReturn cr = CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, _dev, NULL, &_texCache);
    if (cr != kCVReturnSuccess) { _lastError = @"texture cache failed"; return nil; }
    if (![self loadLibrary]) return nil;
    return self;
}

- (BOOL)loadLibrary
{
    NSString *path = nil;
    const char *env = getenv("OFLOW_METAL");
    if (env) path = [NSString stringWithUTF8String:env];
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    if (path) [cands addObject:path];
    [cands addObject:@"flow/oflow_kernels.metal"];
    [cands addObject:@"GPU/extras/videotools/flow/oflow_kernels.metal"];
    NSString *exe = [[NSBundle mainBundle] executablePath];
    if (exe) {
        [cands addObject:[[exe stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:@"../flow/oflow_kernels.metal"]];
    }
    NSString *src = nil;
    NSError *err = nil;
    for (NSString *p in cands) {
        src = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:&err];
        if (src) break;
    }
    if (!src) { _lastError = @"cannot read oflow_kernels.metal"; return NO; }
    id<MTLLibrary> lib = [_dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) {
        _lastError = [NSString stringWithFormat:@"metal compile: %@", err.localizedDescription];
        return NO;
    }
    NSArray<NSString *> *names = @[
        @"rgb_to_luma", @"downsample_pyr", @"gradients", @"structure_tensor",
        @"extend_border", @"patch_ssd", @"gn_step", @"seed_from_coarse",
        @"seed_patches", @"propagate_pass", @"patch_refine", @"densify",
        @"var_warp_derivs", @"var_rb_pass", @"var_add", @"interpolate",
        @"interpolate_tex", @"zero_float", @"copy_float"
    ];
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *n in names) {
        id<MTLFunction> f = [lib newFunctionWithName:n];
        if (!f) { _lastError = [NSString stringWithFormat:@"missing kernel %@", n]; return NO; }
        id<MTLComputePipelineState> p = [_dev newComputePipelineStateWithFunction:f error:&err];
        if (!p) {
            _lastError = [NSString stringWithFormat:@"pipeline %@: %@", n, err.localizedDescription];
            return NO;
        }
        d[n] = p;
    }
    _pipes = d;
    return YES;
}

- (id<MTLBuffer>)makeBuf:(size_t)len
{
    /* Private GPU memory: on the discrete RX 6800 XT shared buffers are
     * system memory and every kernel access goes over PCIe. */
    id<MTLBuffer> b = [_dev newBufferWithLength:len options:MTLResourceStorageModePrivate];
    return b;
}

- (BOOL)ensureWidth:(int)w height:(int)h
{
    if (_width == w && _height == h && _i0.count > 0) return YES;
    _width = w; _height = h;
    int psz = 8;
    int by_width = 0;
    while ((w >> (by_width + 1)) * 2 >= 5 * psz * 2) by_width++;
    int by_side = 0;
    int mn = w < h ? w : h;
    while ((1 << (by_side + 1)) * psz <= mn) by_side++;
    int coarsest = by_width < by_side ? by_width : by_side;
    if (coarsest < 0) coarsest = 0;
    int levels = 1;
    _lw[0] = w; _lh[0] = h;
    while (levels - 1 < coarsest && levels < OF_LEVELS) {
        _lw[levels] = _lw[levels - 1] / 2;
        _lh[levels] = _lh[levels - 1] / 2;
        levels++;
    }
    _levels = levels;
    NSMutableArray *i0 = [NSMutableArray array], *i1 = [NSMutableArray array];
    NSMutableArray *gx0 = [NSMutableArray array], *gy0 = [NSMutableArray array];
    NSMutableArray *gx1 = [NSMutableArray array], *gy1 = [NSMutableArray array];
    NSMutableArray *txx = [NSMutableArray array], *tyy = [NSMutableArray array];
    NSMutableArray *txy = [NSMutableArray array], *txs = [NSMutableArray array];
    NSMutableArray *tys = [NSMutableArray array];
    NSMutableArray *sx0 = [NSMutableArray array], *sy0 = [NSMutableArray array];
    NSMutableArray *sx1 = [NSMutableArray array], *sy1 = [NSMutableArray array];
    NSMutableArray *u0x = [NSMutableArray array], *u0y = [NSMutableArray array];
    NSMutableArray *u1x = [NSMutableArray array], *u1y = [NSMutableArray array];
    int maxWs = 1, maxHs = 1;
    for (int l = 0; l < levels; l++) {
        int lw = _lw[l], lh = _lh[l];
        size_t np = (size_t)lw * lh;
        int ws = 1 + (lw - psz) / _preset.patch_stride;
        int hs = 1 + (lh - psz) / _preset.patch_stride;
        if (ws < 1) ws = 1;
        if (hs < 1) hs = 1;
        _ws[l] = ws; _hs[l] = hs;
        if (ws > maxWs) maxWs = ws;
        if (hs > maxHs) maxHs = hs;
        size_t ng = (size_t)ws * hs;
        [i0 addObject:[self makeBuf:np]];
        [i1 addObject:[self makeBuf:np]];
        [gx0 addObject:[self makeBuf:np * 4]];
        [gy0 addObject:[self makeBuf:np * 4]];
        [gx1 addObject:[self makeBuf:np * 4]];
        [gy1 addObject:[self makeBuf:np * 4]];
        [txx addObject:[self makeBuf:ng * 4]];
        [tyy addObject:[self makeBuf:ng * 4]];
        [txy addObject:[self makeBuf:ng * 4]];
        [txs addObject:[self makeBuf:ng * 4]];
        [tys addObject:[self makeBuf:ng * 4]];
        [sx0 addObject:[self makeBuf:ng * 4]];
        [sy0 addObject:[self makeBuf:ng * 4]];
        [sx1 addObject:[self makeBuf:ng * 4]];
        [sy1 addObject:[self makeBuf:ng * 4]];
        [u0x addObject:[self makeBuf:np * 4]];
        [u0y addObject:[self makeBuf:np * 4]];
        [u1x addObject:[self makeBuf:np * 4]];
        [u1y addObject:[self makeBuf:np * 4]];
    }
    _i0 = i0; _i1 = i1; _gx0 = gx0; _gy0 = gy0; _gx1 = gx1; _gy1 = gy1;
    _txx = txx; _tyy = tyy; _txy = txy; _txs = txs; _tys = tys;
    _sx0 = sx0; _sy0 = sy0; _sx1 = sx1; _sy1 = sy1;
    _u0x = u0x; _u0y = u0y; _u1x = u1x; _u1y = u1y;
    size_t np = (size_t)w * h;
    size_t maxGrid = (size_t)maxWs * maxHs;
    _seedX = [self makeBuf:np * 4]; _seedY = [self makeBuf:np * 4];
    _propX = [self makeBuf:maxGrid * 4]; _propY = [self makeBuf:maxGrid * 4];
    _ssdTmp = [self makeBuf:maxGrid * 4];
    _gnTmp = [self makeBuf:maxGrid * 4 * 4];
    _densX = [self makeBuf:np * 4]; _densY = [self makeBuf:np * 4];
    _varIz = [self makeBuf:np * 4]; _varIx = [self makeBuf:np * 4]; _varIy = [self makeBuf:np * 4];
    _varWx = [self makeBuf:np * 4]; _varWy = [self makeBuf:np * 4];
    _extBuf = [self makeBuf:(size_t)(w + 32) * (h + 32)];
    _hasFlow = 0;
    return YES;
}

- (id<MTLTexture>)textureForPB:(CVPixelBufferRef)pb cvTex:(CVMetalTextureRef *)out
{
    size_t w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb);
    CVMetalTextureRef cv = NULL;
    CVReturn r = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, pb,
                                 NULL, MTLPixelFormatBGRA8Unorm, w, h, 0, &cv);
    if (r != kCVReturnSuccess || !cv) {
        _lastError = [NSString stringWithFormat:@"texture from pixel buffer failed (%d)", r];
        return nil;
    }
    *out = cv;
    return CVMetalTextureGetTexture(cv);
}

#define DISPATCH(NAME, GW, GH, TW, TH) do { \
    id<MTLComputePipelineState> _ps = _pipes[@#NAME]; \
    if (!_ps) { _lastError = @"missing pipeline"; return NO; } \
    [enc setComputePipelineState:_ps]; \
    [enc dispatchThreads:MTLSizeMake((GW), (GH), 1) \
   threadsPerThreadgroup:MTLSizeMake((TW), (TH), 1)]; \
    [enc memoryBarrierWithScope:MTLBarrierScopeBuffers]; \
} while (0)

- (BOOL)encodePrepWithTex0:(id<MTLTexture>)t0 tex1:(id<MTLTexture>)t1
                      enc:(id<MTLComputeCommandEncoder>)enc
{
    OfParams P; memset(&P, 0, sizeof P);
    P.w = _width; P.h = _height; P.psz = 8;
    [enc setBuffer:_i0[0] offset:0 atIndex:0];
    [enc setTexture:t0 atIndex:0];
    [enc setBytes:&P length:sizeof P atIndex:1];
    DISPATCH(rgb_to_luma, (NSUInteger)_width, (NSUInteger)_height, 16, 16);
    [enc setBuffer:_i1[0] offset:0 atIndex:0];
    [enc setTexture:t1 atIndex:0];
    [enc setBytes:&P length:sizeof P atIndex:1];
    DISPATCH(rgb_to_luma, (NSUInteger)_width, (NSUInteger)_height, 16, 16);
    for (int l = 1; l < _levels; l++) {
        int sw = _lw[l - 1], sh = _lh[l - 1], dw = _lw[l], dh = _lh[l];
        OfParams D; memset(&D, 0, sizeof D);
        D.w = sw; D.h = sh; D.w_ext = dw; D.h_ext = dh;
        for (int which = 0; which < 2; which++) {
            id<MTLBuffer> src = which ? _i1[l - 1] : _i0[l - 1];
            id<MTLBuffer> dst = which ? _i1[l] : _i0[l];
            [enc setBuffer:src offset:0 atIndex:0];
            [enc setBuffer:dst offset:0 atIndex:1];
            [enc setBytes:&D length:sizeof D atIndex:2];
            DISPATCH(downsample_pyr, (NSUInteger)dw, (NSUInteger)dh, 16, 16);
        }
    }
    for (int l = 0; l < _levels; l++) {
        int lw = _lw[l], lh = _lh[l];
        OfParams G; memset(&G, 0, sizeof G);
        G.w = lw; G.h = lh;
        for (int which = 0; which < 2; which++) {
            [enc setBuffer:(which ? _i1[l] : _i0[l]) offset:0 atIndex:0];
            [enc setBuffer:(which ? _gx1[l] : _gx0[l]) offset:0 atIndex:1];
            [enc setBuffer:(which ? _gy1[l] : _gy0[l]) offset:0 atIndex:2];
            [enc setBytes:&G length:sizeof G atIndex:3];
            DISPATCH(gradients, (NSUInteger)lw, (NSUInteger)lh, 16, 16);
        }
    }
    (void)t0; (void)t1;
    return YES;
}

- (BOOL)encodeSearch:(id<MTLComputeCommandEncoder>)enc
{
    int pstr = _preset.patch_stride;
    int inner = _preset.gd_iters / 2;
    int rounds = 2;
    int sweepPairs = 1; /* one +1 and one -1 sweep per round */
    for (int dir = 0; dir < 2; dir++) {
        for (int l = _levels - 1; l >= 0; l--) {
            int w = _lw[l], h = _lh[l], ws = _ws[l], hs = _hs[l];
            size_t np = (size_t)w * h;
            OfParams P; memset(&P, 0, sizeof P);
            P.w = w; P.h = h; P.psz = 8; P.pstr = pstr;
            P.ws = ws; P.hs = hs; P.inner = inner;
            [enc setBuffer:(dir ? _gx1[l] : _gx0[l]) offset:0 atIndex:0];
            [enc setBuffer:(dir ? _gy1[l] : _gy0[l]) offset:0 atIndex:1];
            [enc setBuffer:_txx[l] offset:0 atIndex:2];
            [enc setBuffer:_tyy[l] offset:0 atIndex:3];
            [enc setBuffer:_txy[l] offset:0 atIndex:4];
            [enc setBuffer:_txs[l] offset:0 atIndex:5];
            [enc setBuffer:_tys[l] offset:0 atIndex:6];
            [enc setBytes:&P length:sizeof P atIndex:7];
            DISPATCH(structure_tensor, (NSUInteger)ws, (NSUInteger)hs, 16, 16);

            if (l < _levels - 1) {
                int wc = _lw[l + 1], hc = _lh[l + 1];
                OfParams S; memset(&S, 0, sizeof S);
                S.w = w; S.h = h; S.w_ext = wc; S.h_ext = hc;
                [enc setBuffer:(dir ? _u1x[l + 1] : _u0x[l + 1]) offset:0 atIndex:0];
                [enc setBuffer:(dir ? _u1y[l + 1] : _u0y[l + 1]) offset:0 atIndex:1];
                [enc setBuffer:_seedX offset:0 atIndex:2];
                [enc setBuffer:_seedY offset:0 atIndex:3];
                [enc setBytes:&S length:sizeof S atIndex:4];
                DISPATCH(seed_from_coarse, (NSUInteger)w, (NSUInteger)h, 16, 16);
            } else {
                OfParams Z; memset(&Z, 0, sizeof Z);
                Z.w = w; Z.h = h;
                [enc setBuffer:_seedX offset:0 atIndex:0];
                [enc setBytes:&Z length:sizeof Z atIndex:1];
                DISPATCH(zero_float, (NSUInteger)w, (NSUInteger)h, 16, 16);
                [enc setBuffer:_seedY offset:0 atIndex:0];
                [enc setBytes:&Z length:sizeof Z atIndex:1];
                DISPATCH(zero_float, (NSUInteger)w, (NSUInteger)h, 16, 16);
            }
            id<MTLBuffer> A = dir ? _sx1[l] : _sx0[l];
            id<MTLBuffer> Ay = dir ? _sy1[l] : _sy0[l];
            id<MTLBuffer> B = _propX, By = _propY;
            id<MTLBuffer> curX = A, curY = Ay, tmpX = B, tmpY = By;
            for (int rd = 0; rd < rounds; rd++) {
                if (rd == 0) {
                    OfParams SP = P;
                    [enc setBuffer:_seedX offset:0 atIndex:0];
                    [enc setBuffer:_seedY offset:0 atIndex:1];
                    [enc setBuffer:curX offset:0 atIndex:2];
                    [enc setBuffer:curY offset:0 atIndex:3];
                    [enc setBytes:&SP length:sizeof SP atIndex:4];
                    DISPATCH(seed_patches, (NSUInteger)ws, (NSUInteger)hs, 16, 16);
                }
                for (int sp = 0; sp < sweepPairs; sp++) {
                    for (int pass = 0; pass < 2; pass++) {
                        OfParams PP = P;
                        PP.dir = pass == 0 ? 1 : -1;
                        [enc setBuffer:_extBuf offset:0 atIndex:1];
                        /* I0 and I1ext must be bound before the sweep; ext is built below
                         * by the caller?  build ext here per level before use */
                        (void)PP;
                    }
                }
                /* ext buffer built once per level/direction below; sweeps are
                 * encoded in the next loop to keep bindings clear */
                (void)curX; (void)curY; (void)tmpX; (void)tmpY;
            }
            (void)np;
        }
    }
    return YES;
}

- (void)dealloc
{
    if (_texCache) CFRelease(_texCache);
}

- (void)getProfileTimes:(double *)times
{
    for (int i = 0; i < 5; i++) times[i] = _stageMs[i];
    times[5] = _lastTotalMs;
}
@end

/* The search/densify/var encoders are implemented in a second part of the
 * class (flowmetal_run.m style) but kept in this file for a single compile. */
@implementation OFlowMetal (Run)

- (BOOL)encodeSearchFull:(id<MTLComputeCommandEncoder>)enc
{
    int pstr = _preset.patch_stride;
    int inner = _preset.gd_iters / 2;
    int rounds = _rounds;
    int sweepPairs = _sweepPairs;
    for (int dir = 0; dir < 2; dir++) {
        for (int l = _levels - 1; l >= 0; l--) {
            int w = _lw[l], h = _lh[l], ws = _ws[l], hs = _hs[l];
            OfParams P; memset(&P, 0, sizeof P);
            P.w = w; P.h = h; P.psz = 8; P.pstr = pstr;
            P.ws = ws; P.hs = hs; P.inner = inner;
            [enc setBuffer:(dir ? _gx1[l] : _gx0[l]) offset:0 atIndex:0];
            [enc setBuffer:(dir ? _gy1[l] : _gy0[l]) offset:0 atIndex:1];
            [enc setBuffer:_txx[l] offset:0 atIndex:2];
            [enc setBuffer:_tyy[l] offset:0 atIndex:3];
            [enc setBuffer:_txy[l] offset:0 atIndex:4];
            [enc setBuffer:_txs[l] offset:0 atIndex:5];
            [enc setBuffer:_tys[l] offset:0 atIndex:6];
            [enc setBytes:&P length:sizeof P atIndex:7];
            DISPATCH(structure_tensor, (NSUInteger)ws, (NSUInteger)hs, 16, 16);

            if (l < _levels - 1) {
                int wc = _lw[l + 1], hc = _lh[l + 1];
                OfParams S; memset(&S, 0, sizeof S);
                S.w = w; S.h = h; S.w_ext = wc; S.h_ext = hc;
                [enc setBuffer:(dir ? _u1x[l + 1] : _u0x[l + 1]) offset:0 atIndex:0];
                [enc setBuffer:(dir ? _u1y[l + 1] : _u0y[l + 1]) offset:0 atIndex:1];
                [enc setBuffer:_seedX offset:0 atIndex:2];
                [enc setBuffer:_seedY offset:0 atIndex:3];
                [enc setBytes:&S length:sizeof S atIndex:4];
                DISPATCH(seed_from_coarse, (NSUInteger)w, (NSUInteger)h, 16, 16);
            } else {
                OfParams Z; memset(&Z, 0, sizeof Z);
                Z.w = w; Z.h = h;
                [enc setBuffer:_seedX offset:0 atIndex:0];
                [enc setBytes:&Z length:sizeof Z atIndex:1];
                DISPATCH(zero_float, (NSUInteger)w, (NSUInteger)h, 16, 16);
                [enc setBuffer:_seedY offset:0 atIndex:0];
                [enc setBytes:&Z length:sizeof Z atIndex:1];
                DISPATCH(zero_float, (NSUInteger)w, (NSUInteger)h, 16, 16);
            }
            /* extended frame of the search target */
            int bsz = 16, w_ext = w + 2 * bsz, h_ext = h + 2 * bsz;
            {
                OfParams E; memset(&E, 0, sizeof E);
                E.w = w; E.h = h; E.w_ext = w_ext; E.h_ext = h_ext; E.bsz = bsz;
                [enc setBuffer:(dir ? _i0[l] : _i1[l]) offset:0 atIndex:0];
                [enc setBuffer:_extBuf offset:0 atIndex:1];
                [enc setBytes:&E length:sizeof E atIndex:2];
                DISPATCH(extend_border, (NSUInteger)w_ext, (NSUInteger)h_ext, 16, 16);
            }
            id<MTLBuffer> A = dir ? _sx1[l] : _sx0[l];
            id<MTLBuffer> Ay = dir ? _sy1[l] : _sy0[l];
            id<MTLBuffer> curX = A, curY = Ay, tmpX = _propX, tmpY = _propY;
            for (int rd = 0; rd < rounds; rd++) {
                if (rd == 0) {
                    [enc setBuffer:_seedX offset:0 atIndex:0];
                    [enc setBuffer:_seedY offset:0 atIndex:1];
                    [enc setBuffer:curX offset:0 atIndex:2];
                    [enc setBuffer:curY offset:0 atIndex:3];
                    [enc setBytes:&P length:sizeof P atIndex:4];
                    DISPATCH(seed_patches, (NSUInteger)ws, (NSUInteger)hs, 16, 16);
                }
                for (int sp = 0; sp < sweepPairs; sp++) {
                    for (int pass = 0; pass < 2; pass++) {
                        OfParams PP = P;
                        PP.w_ext = w_ext; PP.h_ext = h_ext; PP.bsz = bsz;
                        PP.dir = pass == 0 ? 1 : -1;
                        [enc setBuffer:(dir ? _i1[l] : _i0[l]) offset:0 atIndex:0];
                        [enc setBuffer:_extBuf offset:0 atIndex:1];
                        [enc setBuffer:curX offset:0 atIndex:2];
                        [enc setBuffer:curY offset:0 atIndex:3];
                        [enc setBuffer:tmpX offset:0 atIndex:4];
                        [enc setBuffer:tmpY offset:0 atIndex:5];
                        [enc setBuffer:_ssdTmp offset:0 atIndex:6];
                        [enc setBytes:&PP length:sizeof PP atIndex:7];
                        DISPATCH(propagate_pass, (NSUInteger)ws, (NSUInteger)hs, 16, 16);
                        id<MTLBuffer> sx = curX; curX = tmpX; tmpX = sx;
                        id<MTLBuffer> sy = curY; curY = tmpY; tmpY = sy;
                    }
                }
                /* Gauss-Newton refinement from the current candidates */
                [enc setBuffer:(dir ? _i1[l] : _i0[l]) offset:0 atIndex:0];
                [enc setBuffer:_extBuf offset:0 atIndex:1];
                [enc setBuffer:(dir ? _gx1[l] : _gx0[l]) offset:0 atIndex:2];
                [enc setBuffer:(dir ? _gy1[l] : _gy0[l]) offset:0 atIndex:3];
                [enc setBuffer:_txx[l] offset:0 atIndex:4];
                [enc setBuffer:_tyy[l] offset:0 atIndex:5];
                [enc setBuffer:_txy[l] offset:0 atIndex:6];
                [enc setBuffer:_txs[l] offset:0 atIndex:7];
                [enc setBuffer:_tys[l] offset:0 atIndex:8];
                [enc setBuffer:curX offset:0 atIndex:9];
                [enc setBuffer:curY offset:0 atIndex:10];
                [enc setBuffer:tmpX offset:0 atIndex:11];
                [enc setBuffer:tmpY offset:0 atIndex:12];
                OfParams RP = P;
                RP.w_ext = w_ext; RP.h_ext = h_ext; RP.bsz = bsz;
                [enc setBytes:&RP length:sizeof RP atIndex:13];
                DISPATCH(patch_refine, (NSUInteger)ws, (NSUInteger)hs, 8, 8);
                id<MTLBuffer> sx2 = curX; curX = tmpX; tmpX = sx2;
                id<MTLBuffer> sy2 = curY; curY = tmpY; tmpY = sy2;
            }
            /* with two rounds and two sweeps per round, cur is back at A */
            (void)curX; (void)curY;
        }
    }
    return YES;
}

- (BOOL)encodeSearchLevel:(int)dir level:(int)l enc:(id<MTLComputeCommandEncoder>)enc
{
    int pstr = _preset.patch_stride;
    int inner = _preset.gd_iters / 2;
    int w = _lw[l], h = _lh[l], ws = _ws[l], hs = _hs[l];
    OfParams P; memset(&P, 0, sizeof P);
    P.w = w; P.h = h; P.psz = 8; P.pstr = pstr;
    P.ws = ws; P.hs = hs; P.inner = inner;
    [enc setBuffer:(dir ? _gx1[l] : _gx0[l]) offset:0 atIndex:0];
    [enc setBuffer:(dir ? _gy1[l] : _gy0[l]) offset:0 atIndex:1];
    [enc setBuffer:_txx[l] offset:0 atIndex:2];
    [enc setBuffer:_tyy[l] offset:0 atIndex:3];
    [enc setBuffer:_txy[l] offset:0 atIndex:4];
    [enc setBuffer:_txs[l] offset:0 atIndex:5];
    [enc setBuffer:_tys[l] offset:0 atIndex:6];
    [enc setBytes:&P length:sizeof P atIndex:7];
    DISPATCH(structure_tensor, (NSUInteger)ws, (NSUInteger)hs, 16, 16);
    if (l < _levels - 1) {
        int wc = _lw[l + 1], hc = _lh[l + 1];
        OfParams S; memset(&S, 0, sizeof S);
        S.w = w; S.h = h; S.w_ext = wc; S.h_ext = hc;
        [enc setBuffer:(dir ? _u1x[l + 1] : _u0x[l + 1]) offset:0 atIndex:0];
        [enc setBuffer:(dir ? _u1y[l + 1] : _u0y[l + 1]) offset:0 atIndex:1];
        [enc setBuffer:_seedX offset:0 atIndex:2];
        [enc setBuffer:_seedY offset:0 atIndex:3];
        [enc setBytes:&S length:sizeof S atIndex:4];
        DISPATCH(seed_from_coarse, (NSUInteger)w, (NSUInteger)h, 16, 16);
    } else {
        OfParams Z; memset(&Z, 0, sizeof Z);
        Z.w = w; Z.h = h;
        [enc setBuffer:_seedX offset:0 atIndex:0];
        [enc setBytes:&Z length:sizeof Z atIndex:1];
        DISPATCH(zero_float, (NSUInteger)w, (NSUInteger)h, 16, 16);
        [enc setBuffer:_seedY offset:0 atIndex:0];
        [enc setBytes:&Z length:sizeof Z atIndex:1];
        DISPATCH(zero_float, (NSUInteger)w, (NSUInteger)h, 16, 16);
    }
    int bsz = 16, w_ext = w + 2 * bsz, h_ext = h + 2 * bsz;
    {
        OfParams E; memset(&E, 0, sizeof E);
        E.w = w; E.h = h; E.w_ext = w_ext; E.h_ext = h_ext; E.bsz = bsz;
        [enc setBuffer:(dir ? _i0[l] : _i1[l]) offset:0 atIndex:0];
        [enc setBuffer:_extBuf offset:0 atIndex:1];
        [enc setBytes:&E length:sizeof E atIndex:2];
        DISPATCH(extend_border, (NSUInteger)w_ext, (NSUInteger)h_ext, 16, 16);
    }
    id<MTLBuffer> A = dir ? _sx1[l] : _sx0[l];
    id<MTLBuffer> Ay = dir ? _sy1[l] : _sy0[l];
    id<MTLBuffer> curX = A, curY = Ay, tmpX = _propX, tmpY = _propY;
    for (int rd = 0; rd < _rounds; rd++) {
        if (rd == 0) {
            [enc setBuffer:_seedX offset:0 atIndex:0];
            [enc setBuffer:_seedY offset:0 atIndex:1];
            [enc setBuffer:curX offset:0 atIndex:2];
            [enc setBuffer:curY offset:0 atIndex:3];
            [enc setBytes:&P length:sizeof P atIndex:4];
            DISPATCH(seed_patches, (NSUInteger)ws, (NSUInteger)hs, 16, 16);
        }
        for (int sp = 0; sp < _sweepPairs; sp++) {
            for (int pass = 0; pass < 2; pass++) {
                OfParams PP = P;
                PP.w_ext = w_ext; PP.h_ext = h_ext; PP.bsz = bsz;
                PP.dir = pass == 0 ? 1 : -1;
                [enc setBuffer:(dir ? _i1[l] : _i0[l]) offset:0 atIndex:0];
                [enc setBuffer:_extBuf offset:0 atIndex:1];
                [enc setBuffer:curX offset:0 atIndex:2];
                [enc setBuffer:curY offset:0 atIndex:3];
                [enc setBuffer:tmpX offset:0 atIndex:4];
                [enc setBuffer:tmpY offset:0 atIndex:5];
                [enc setBuffer:_ssdTmp offset:0 atIndex:6];
                [enc setBytes:&PP length:sizeof PP atIndex:7];
                DISPATCH(propagate_pass, (NSUInteger)ws, (NSUInteger)hs, 16, 16);
                id<MTLBuffer> sx = curX; curX = tmpX; tmpX = sx;
                id<MTLBuffer> sy = curY; curY = tmpY; tmpY = sy;
            }
        }
        [enc setBuffer:(dir ? _i1[l] : _i0[l]) offset:0 atIndex:0];
        [enc setBuffer:_extBuf offset:0 atIndex:1];
        [enc setBuffer:(dir ? _gx1[l] : _gx0[l]) offset:0 atIndex:2];
        [enc setBuffer:(dir ? _gy1[l] : _gy0[l]) offset:0 atIndex:3];
        [enc setBuffer:_txx[l] offset:0 atIndex:4];
        [enc setBuffer:_tyy[l] offset:0 atIndex:5];
        [enc setBuffer:_txy[l] offset:0 atIndex:6];
        [enc setBuffer:_txs[l] offset:0 atIndex:7];
        [enc setBuffer:_tys[l] offset:0 atIndex:8];
        [enc setBuffer:curX offset:0 atIndex:9];
        [enc setBuffer:curY offset:0 atIndex:10];
        [enc setBuffer:tmpX offset:0 atIndex:11];
        [enc setBuffer:tmpY offset:0 atIndex:12];
        OfParams RP = P;
        RP.w_ext = w_ext; RP.h_ext = h_ext; RP.bsz = bsz;
        [enc setBytes:&RP length:sizeof RP atIndex:13];
        /* non-uniform dispatch is fine for GN, but use full 8x8 groups so
         * the threadgroup preload covers every entry */
        id<MTLComputePipelineState> ps2 = _pipes[@"patch_refine"];
        [enc setComputePipelineState:ps2];
        [enc dispatchThreadgroups:MTLSizeMake((NSUInteger)((ws + 7) / 8), (NSUInteger)((hs + 7) / 8), 1)
            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
        id<MTLBuffer> sx2 = curX; curX = tmpX; tmpX = sx2;
        id<MTLBuffer> sy2 = curY; curY = tmpY; tmpY = sy2;
    }
    (void)curX; (void)curY;
    return YES;
}

- (BOOL)encodeDensifyOne:(int)dir level:(int)l enc:(id<MTLComputeCommandEncoder>)enc
{
    int w = _lw[l], h = _lh[l], ws = _ws[l], hs = _hs[l];
    OfParams P; memset(&P, 0, sizeof P);
    P.w = w; P.h = h; P.psz = 8; P.pstr = _preset.patch_stride;
    P.ws = ws; P.hs = hs;
    [enc setBuffer:(dir ? _i1[l] : _i0[l]) offset:0 atIndex:0];
    [enc setBuffer:(dir ? _i0[l] : _i1[l]) offset:0 atIndex:1];
    [enc setBuffer:(dir ? _sx1[l] : _sx0[l]) offset:0 atIndex:2];
    [enc setBuffer:(dir ? _sy1[l] : _sy0[l]) offset:0 atIndex:3];
    [enc setBuffer:(dir ? _u1x[l] : _u0x[l]) offset:0 atIndex:4];
    [enc setBuffer:(dir ? _u1y[l] : _u0y[l]) offset:0 atIndex:5];
    [enc setBytes:&P length:sizeof P atIndex:6];
    DISPATCH(densify, (NSUInteger)w, (NSUInteger)h, 16, 16);
    return YES;
}

- (BOOL)encodeVarOne:(int)dir level:(int)l enc:(id<MTLComputeCommandEncoder>)enc
{
    int iters = _preset.var_iters;
    if (iters <= 0) return YES;
    int w = _lw[l], h = _lh[l];
    OfParams P; memset(&P, 0, sizeof P);
    P.w = w; P.h = h;
    id<MTLBuffer> baseX = dir ? _u1x[l] : _u0x[l];
    id<MTLBuffer> baseY = dir ? _u1y[l] : _u0y[l];
    [enc setBuffer:baseX offset:0 atIndex:0];
    [enc setBuffer:_densX offset:0 atIndex:1];
    [enc setBytes:&P length:sizeof P atIndex:2];
    DISPATCH(copy_float, (NSUInteger)w, (NSUInteger)h, 16, 16);
    [enc setBuffer:baseY offset:0 atIndex:0];
    [enc setBuffer:_densY offset:0 atIndex:1];
    [enc setBytes:&P length:sizeof P atIndex:2];
    DISPATCH(copy_float, (NSUInteger)w, (NSUInteger)h, 16, 16);
    for (int which = 0; which < 2; which++) {
        [enc setBuffer:(which ? _varWy : _varWx) offset:0 atIndex:0];
        [enc setBytes:&P length:sizeof P atIndex:1];
        DISPATCH(zero_float, (NSUInteger)w, (NSUInteger)h, 16, 16);
    }
    for (int fp = 0; fp < iters; fp++) {
        [enc setBuffer:(dir ? _i1[l] : _i0[l]) offset:0 atIndex:0];
        [enc setBuffer:(dir ? _i0[l] : _i1[l]) offset:0 atIndex:1];
        [enc setBuffer:_densX offset:0 atIndex:2];
        [enc setBuffer:_densY offset:0 atIndex:3];
        [enc setBuffer:_varWx offset:0 atIndex:4];
        [enc setBuffer:_varWy offset:0 atIndex:5];
        [enc setBuffer:_varIz offset:0 atIndex:6];
        [enc setBuffer:_varIx offset:0 atIndex:7];
        [enc setBuffer:_varIy offset:0 atIndex:8];
        [enc setBytes:&P length:sizeof P atIndex:9];
        DISPATCH(var_warp_derivs, (NSUInteger)w, (NSUInteger)h, 16, 16);
        for (int pass = 0; pass < 2; pass++) {
            OfParams RP = P;
            RP.pass = pass;
            [enc setBuffer:_varWx offset:0 atIndex:0];
            [enc setBuffer:_varWy offset:0 atIndex:1];
            [enc setBuffer:_varIx offset:0 atIndex:2];
            [enc setBuffer:_varIy offset:0 atIndex:3];
            [enc setBuffer:_varIz offset:0 atIndex:4];
            [enc setBytes:&RP length:sizeof RP atIndex:5];
            DISPATCH(var_rb_pass, (NSUInteger)w, (NSUInteger)h, 16, 16);
        }
    }
    [enc setBuffer:_densX offset:0 atIndex:0];
    [enc setBuffer:_densY offset:0 atIndex:1];
    [enc setBuffer:_varWx offset:0 atIndex:2];
    [enc setBuffer:_varWy offset:0 atIndex:3];
    [enc setBuffer:baseX offset:0 atIndex:4];
    [enc setBuffer:baseY offset:0 atIndex:5];
    [enc setBytes:&P length:sizeof P atIndex:6];
    DISPATCH(var_add, (NSUInteger)w, (NSUInteger)h, 16, 16);
    return YES;
}

- (BOOL)encodeDensify:(id<MTLComputeCommandEncoder>)enc
{
    for (int dir = 0; dir < 2; dir++) {
        for (int l = 0; l < _levels; l++) {
            int w = _lw[l], h = _lh[l], ws = _ws[l], hs = _hs[l];
            OfParams P; memset(&P, 0, sizeof P);
            P.w = w; P.h = h; P.psz = 8; P.pstr = _preset.patch_stride;
            P.ws = ws; P.hs = hs;
            [enc setBuffer:(dir ? _i1[l] : _i0[l]) offset:0 atIndex:0];
            [enc setBuffer:(dir ? _i0[l] : _i1[l]) offset:0 atIndex:1];
            [enc setBuffer:(dir ? _sx1[l] : _sx0[l]) offset:0 atIndex:2];
            [enc setBuffer:(dir ? _sy1[l] : _sy0[l]) offset:0 atIndex:3];
            [enc setBuffer:(dir ? _u1x[l] : _u0x[l]) offset:0 atIndex:4];
            [enc setBuffer:(dir ? _u1y[l] : _u0y[l]) offset:0 atIndex:5];
            [enc setBytes:&P length:sizeof P atIndex:6];
            DISPATCH(densify, (NSUInteger)w, (NSUInteger)h, 16, 16);
        }
    }
    return YES;
}

- (BOOL)encodeVariational:(id<MTLComputeCommandEncoder>)enc
{
    int iters = _preset.var_iters;
    if (iters <= 0) return YES;
    for (int dir = 0; dir < 2; dir++) {
        for (int l = 0; l < _levels; l++) {
            int w = _lw[l], h = _lh[l];
            OfParams P; memset(&P, 0, sizeof P);
            P.w = w; P.h = h;
            id<MTLBuffer> baseX = dir ? _u1x[l] : _u0x[l];
            id<MTLBuffer> baseY = dir ? _u1y[l] : _u0y[l];
            [enc setBuffer:baseX offset:0 atIndex:0];
            [enc setBuffer:_densX offset:0 atIndex:1];
            [enc setBytes:&P length:sizeof P atIndex:2];
            DISPATCH(copy_float, (NSUInteger)w, (NSUInteger)h, 16, 16);
            [enc setBuffer:baseY offset:0 atIndex:0];
            [enc setBuffer:_densY offset:0 atIndex:1];
            [enc setBytes:&P length:sizeof P atIndex:2];
            DISPATCH(copy_float, (NSUInteger)w, (NSUInteger)h, 16, 16);
            for (int which = 0; which < 2; which++) {
                [enc setBuffer:(which ? _varWy : _varWx) offset:0 atIndex:0];
                [enc setBytes:&P length:sizeof P atIndex:1];
                DISPATCH(zero_float, (NSUInteger)w, (NSUInteger)h, 16, 16);
            }
            for (int fp = 0; fp < iters; fp++) {
                [enc setBuffer:(dir ? _i1[l] : _i0[l]) offset:0 atIndex:0];
                [enc setBuffer:(dir ? _i0[l] : _i1[l]) offset:0 atIndex:1];
                [enc setBuffer:_densX offset:0 atIndex:2];
                [enc setBuffer:_densY offset:0 atIndex:3];
                [enc setBuffer:_varWx offset:0 atIndex:4];
                [enc setBuffer:_varWy offset:0 atIndex:5];
                [enc setBuffer:_varIz offset:0 atIndex:6];
                [enc setBuffer:_varIx offset:0 atIndex:7];
                [enc setBuffer:_varIy offset:0 atIndex:8];
                [enc setBytes:&P length:sizeof P atIndex:9];
                DISPATCH(var_warp_derivs, (NSUInteger)w, (NSUInteger)h, 16, 16);
                for (int pass = 0; pass < 2; pass++) {
                    OfParams RP = P;
                    RP.pass = pass;
                    [enc setBuffer:_varWx offset:0 atIndex:0];
                    [enc setBuffer:_varWy offset:0 atIndex:1];
                    [enc setBuffer:_varIx offset:0 atIndex:2];
                    [enc setBuffer:_varIy offset:0 atIndex:3];
                    [enc setBuffer:_varIz offset:0 atIndex:4];
                    [enc setBytes:&RP length:sizeof RP atIndex:5];
                    DISPATCH(var_rb_pass, (NSUInteger)w, (NSUInteger)h, 16, 16);
                }
            }
            [enc setBuffer:_densX offset:0 atIndex:0];
            [enc setBuffer:_densY offset:0 atIndex:1];
            [enc setBuffer:_varWx offset:0 atIndex:2];
            [enc setBuffer:_varWy offset:0 atIndex:3];
            [enc setBuffer:baseX offset:0 atIndex:4];
            [enc setBuffer:baseY offset:0 atIndex:5];
            [enc setBytes:&P length:sizeof P atIndex:6];
            DISPATCH(var_add, (NSUInteger)w, (NSUInteger)h, 16, 16);
        }
    }
    return YES;
}

- (BOOL)encodeInterp:(id<MTLComputeCommandEncoder>)enc
                   t0:(id<MTLTexture>)t0 t1:(id<MTLTexture>)t1
                 outTex:(id<MTLTexture>)tout phase:(float)t
{
    OfParams P; memset(&P, 0, sizeof P);
    P.w = _width; P.h = _height; P.t = t;
    [enc setTexture:t0 atIndex:0];
    [enc setTexture:t1 atIndex:1];
    [enc setTexture:tout atIndex:2];
    [enc setBuffer:_u0x[0] offset:0 atIndex:0];
    [enc setBuffer:_u0y[0] offset:0 atIndex:1];
    [enc setBuffer:_u1x[0] offset:0 atIndex:2];
    [enc setBuffer:_u1y[0] offset:0 atIndex:3];
    [enc setBytes:&P length:sizeof P atIndex:4];
    DISPATCH(interpolate_tex, (NSUInteger)_width, (NSUInteger)_height, 16, 16);
    return YES;
}

- (int)runMode:(int)mode a:(CVPixelBufferRef)a b:(CVPixelBufferRef)b
             t:(float)t out:(CVPixelBufferRef)outPB
{
    if (!a || !b) { _lastError = @"null pixel buffer"; return -1; }
    if (self.profileOn) mode |= 4;
    int w = (int)CVPixelBufferGetWidth(a), h = (int)CVPixelBufferGetHeight(a);
    if ((int)CVPixelBufferGetWidth(b) != w || (int)CVPixelBufferGetHeight(b) != h) {
        _lastError = @"frame size mismatch"; return -1;
    }
    if (![self ensureWidth:w height:h]) return -1;
    CVMetalTextureRef cv0 = NULL, cv1 = NULL, cvOut = NULL;
    id<MTLTexture> t0 = [self textureForPB:a cvTex:&cv0];
    id<MTLTexture> t1 = [self textureForPB:b cvTex:&cv1];
    id<MTLTexture> tout = nil;
    if (!t0 || !t1) { if (cv0) CFRelease(cv0); if (cv1) CFRelease(cv1); return -1; }
    if (mode & 2) {
        size_t ow = CVPixelBufferGetWidth(outPB), oh = CVPixelBufferGetHeight(outPB);
        if ((int)ow != w || (int)oh != h) { _lastError = @"output size mismatch"; return -1; }
        tout = [self textureForPB:outPB cvTex:&cvOut];
        if (!tout) { CFRelease(cv0); CFRelease(cv1); return -1; }
    }
    __block double st0 = 0, st1 = 0, st2 = 0, st3 = 0, st4 = 0;
    double total0 = now_ms();
    __block BOOL failed = NO;
    __block NSString *failErr = nil;
    __block id<MTLCommandBuffer> cb = [_queue commandBuffer];
    __block id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    void (^flushStage)(int) = ^(int st) {
        if (!(mode & 4)) return; /* only profile mode flushes between stages */
        [enc endEncoding];
        double t0w = now_ms();
        [cb commit];
        [cb waitUntilCompleted];
        double t1w = now_ms();
        if (cb.status != MTLCommandBufferStatusCompleted) {
            failed = YES;
            failErr = cb.error.localizedDescription ?: @"command buffer failed";
            return;
        }
        if (st == 0) st0 += t1w - t0w;
        else if (st == 1) st1 += t1w - t0w;
        else if (st == 2) st2 += t1w - t0w;
        else if (st == 3) st3 += t1w - t0w;
        else if (st == 4) st4 += t1w - t0w;
        if (!(mode & 4) || st != 4) {
            cb = [_queue commandBuffer];
            enc = [cb computeCommandEncoder];
        }
    };
    if (mode & 1) {
        if (![self encodePrepWithTex0:t0 tex1:t1 enc:enc]) failed = YES;
        flushStage(0);
        for (int dir = 0; dir < 2 && !failed; dir++) {
            for (int l = _levels - 1; l >= 0 && !failed; l--) {
                if (![self encodeSearchLevel:dir level:l enc:enc]) failed = YES;
                flushStage(1);
                if (!failed && ![self encodeDensifyOne:dir level:l enc:enc]) failed = YES;
                flushStage(2);
                if (!failed && _preset.var_iters > 0 &&
                    ![self encodeVarOne:dir level:l enc:enc]) failed = YES;
                flushStage(3);
            }
        }
        _hasFlow = 1;
    }
    if (!failed && (mode & 2)) {
        if (![self encodeInterp:enc t0:t0 t1:t1 outTex:tout phase:t]) failed = YES;
    }
    if (!failed) {
        [enc endEncoding];
        double t0w = now_ms();
        [cb commit];
        [cb waitUntilCompleted];
        double t1w = now_ms();
        if (cb.status != MTLCommandBufferStatusCompleted) {
            failed = YES;
            failErr = cb.error.localizedDescription ?: @"command buffer failed";
        } else if (mode & 4) {
            st4 += t1w - t0w;
        }
    }
    if (mode & 4) {
        _stageMs[0] = st0; _stageMs[1] = st1; _stageMs[2] = st2;
        _stageMs[3] = st3; _stageMs[4] = st4;
    }
    _lastTotalMs = now_ms() - total0;
    if (cv0) CFRelease(cv0);
    if (cv1) CFRelease(cv1);
    if (cvOut) CFRelease(cvOut);
    CVMetalTextureCacheFlush(_texCache, 0);
    if (failed) {
        _lastError = failErr ?: @"GPU run failed";
        return -1;
    }
    return 0;
}

@end

struct ofm_ctx { void *obj; };

ofm_ctx *ofm_create(const char *preset)
{
    @autoreleasepool {
        const oflow_preset *p = &OF_PRESET_MEDIUM;
        if (preset) {
            if (!strcmp(preset, "ultrafast")) p = &OF_PRESET_ULTRAFAST;
            else if (!strcmp(preset, "fast")) p = &OF_PRESET_FAST;
            else if (!strcmp(preset, "medium")) p = &OF_PRESET_MEDIUM;
            else if (!strcmp(preset, "novar")) p = &OF_PRESET_NOVAR;
        }
        OFlowMetal *m = [[OFlowMetal alloc] initWithPreset:p];
        if (!m) return NULL;
        ofm_ctx *c = calloc(1, sizeof *c);
        c->obj = (void *)CFBridgingRetain(m);
        return c;
    }
}

void ofm_destroy(ofm_ctx *ctx)
{
    if (!ctx) return;
    @autoreleasepool {
        if (ctx->obj) { void *o = ctx->obj; CFBridgingRelease(o); }
        free(ctx);
    }
}

int ofm_width(const ofm_ctx *ctx)
{
    if (!ctx || !ctx->obj) return 0;
    return ((__bridge OFlowMetal *)ctx->obj).width;
}

int ofm_height(const ofm_ctx *ctx)
{
    if (!ctx || !ctx->obj) return 0;
    return ((__bridge OFlowMetal *)ctx->obj).height;
}

int ofm_flow(ofm_ctx *ctx, CVPixelBufferRef a, CVPixelBufferRef b)
{
    if (!ctx || !ctx->obj) return -1;
    @autoreleasepool {
        OFlowMetal *m = (__bridge OFlowMetal *)ctx->obj;
        return [m runMode:1 a:a b:b t:0.0f out:NULL];
    }
}

int ofm_interp(ofm_ctx *ctx, CVPixelBufferRef a, CVPixelBufferRef b, float t,
               CVPixelBufferRef out)
{
    if (!ctx || !ctx->obj || !out) return -1;
    @autoreleasepool {
        OFlowMetal *m = (__bridge OFlowMetal *)ctx->obj;
        if (!m.hasFlow) { m.lastError = @"ofm_interp before ofm_flow"; return -1; }
        return [m runMode:2 a:a b:b t:t out:out];
    }
}

int ofm_process(ofm_ctx *ctx, CVPixelBufferRef a, CVPixelBufferRef b, float t,
                CVPixelBufferRef out)
{
    if (!ctx || !ctx->obj || !out) return -1;
    @autoreleasepool {
        OFlowMetal *m = (__bridge OFlowMetal *)ctx->obj;
        return [m runMode:3 a:a b:b t:t out:out];
    }
}

int ofm_copy_flow(ofm_ctx *ctx, float *fx, float *fy, float *bfx, float *bfy)
{
    if (!ctx || !ctx->obj || !fx || !fy || !bfx || !bfy) return -1;
    @autoreleasepool {
        OFlowMetal *m = (__bridge OFlowMetal *)ctx->obj;
        if (!m.hasFlow) return -1;
        size_t n = (size_t)m.width * m.height * sizeof(float);
        id<MTLBuffer> s0 = [m.dev newBufferWithLength:n options:MTLResourceStorageModeShared];
        id<MTLBuffer> s1 = [m.dev newBufferWithLength:n options:MTLResourceStorageModeShared];
        id<MTLBuffer> s2 = [m.dev newBufferWithLength:n options:MTLResourceStorageModeShared];
        id<MTLBuffer> s3 = [m.dev newBufferWithLength:n options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [m.queue commandBuffer];
        id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
        [bl copyFromBuffer:m.u0x[0] sourceOffset:0 toBuffer:s0 destinationOffset:0 size:n];
        [bl copyFromBuffer:m.u0y[0] sourceOffset:0 toBuffer:s1 destinationOffset:0 size:n];
        [bl copyFromBuffer:m.u1x[0] sourceOffset:0 toBuffer:s2 destinationOffset:0 size:n];
        [bl copyFromBuffer:m.u1y[0] sourceOffset:0 toBuffer:s3 destinationOffset:0 size:n];
        [bl endEncoding];
        [cb commit]; [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) return -1;
        memcpy(fx, s0.contents, n);
        memcpy(fy, s1.contents, n);
        memcpy(bfx, s2.contents, n);
        memcpy(bfy, s3.contents, n);
        return 0;
    }
}

void ofm_set_profile(ofm_ctx *ctx, int on)
{
    if (!ctx || !ctx->obj) return;
    ((__bridge OFlowMetal *)ctx->obj).profileOn = on ? 1 : 0;
}

int ofm_get_profile(ofm_ctx *ctx, double times[6])
{
    if (!ctx || !ctx->obj || !times) return -1;
    @autoreleasepool {
        OFlowMetal *m = (__bridge OFlowMetal *)ctx->obj;
        [m getProfileTimes:times];
        return 0;
    }
}

int ofm_error(const ofm_ctx *ctx, char *buf, int len)
{
    if (!ctx || !ctx->obj || !buf || len <= 0) return -1;
    @autoreleasepool {
        OFlowMetal *m = (__bridge OFlowMetal *)ctx->obj;
        NSString *s = m.lastError ?: @"";
        const char *cs = s.UTF8String;
        snprintf(buf, (size_t)len, "%s", cs);
        return 0;
    }
}

int ofm_create_pb(int w, int h, CVPixelBufferRef *out)
{
    if (!out) return -1;
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)
    };
    CVReturn r = CVPixelBufferCreate(kCFAllocatorDefault, (size_t)w, (size_t)h,
                                     kCVPixelFormatType_32BGRA,
                                     (__bridge CFDictionaryRef)attrs, out);
    return r == kCVReturnSuccess ? 0 : -1;
}
