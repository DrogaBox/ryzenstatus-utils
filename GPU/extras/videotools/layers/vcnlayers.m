/*
 * vcnlayers.m - HEVC with alpha and MV-HEVC stereo from VCN hardware encodes.
 *
 * Encodes one or two ordinary single-layer HEVC streams with the hardware
 * VideoToolbox HEVC encoder (same GOP, no reordering, forced keyframes), joins
 * them with layerjoin.c, and writes a QuickTime file with movwrite.c.
 *
 *   vcnlayers alpha  <input> <out.mov> [--fps=N] [--bitrate=bps]
 *                    [--keyint=N] [--keep=dir] [--premultiplied]
 *   vcnlayers stereo <left> <right> <out.mov> [--fps=N] [--bitrate=bps]
 *                    [--keyint=N] [--baseline=um] [--dadj=val]
 *                    [--fov=deg] [--keep=dir]
 *   vcnlayers join-alpha  <color.hevc> <alpha.hevc> <out.mov> [--fps=N]
 *   vcnlayers join-stereo <left.hevc> <right.hevc> <out.mov> [--fps=N]
 *                         [--baseline=um] [--dadj=val] [--fov=deg]
 *   vcnlayers split <in.hevc> <base.hevc> <layer1.hevc>
 *
 * Inputs may be a directory with an image sequence (png/jpg/tiff, sorted by
 * name) or a video file read through AVFoundation. For alpha the image alpha
 * channel is the alpha layer; color is unpremultiplied before encoding.
 */
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>

extern int join_alpha_streams(const char *, const char *, const char *, int *);
extern int join_stereo_streams(const char *, const char *, const char *, int, int *);
extern int split_layers(const char *, const char *, const char *);
extern int mov_write_alpha(const char *, const char *, int, const int *);
extern int mov_write_stereo(const char *, const char *, int, int, int, int,
                            const int *);

static void fail(NSString *msg)
{
    fprintf(stderr, "vcnlayers: %s\n", msg.UTF8String);
    exit(1);
}

static uint8_t clamp8(double v)
{
    if (v < 0.0) return 0;
    if (v > 255.0) return 255;
    return (uint8_t)lrint(v);
}

/* Repeat the last column and row of a locked NV12 buffer into its extended
   pixels. Left unset, they leak into the visible edge: the alpha layer got
   chroma other than 128 there, which Apple's alpha profile does not allow. */
static void extend_edges(CVPixelBufferRef pb)
{
    size_t left = 0, right = 0, top = 0, bottom = 0;
    CVPixelBufferGetExtendedPixels(pb, &left, &right, &top, &bottom);
    for (size_t plane = 0; plane < 2; plane++) {
        uint8_t *d = CVPixelBufferGetBaseAddressOfPlane(pb, plane);
        size_t bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, plane);
        size_t h = CVPixelBufferGetHeightOfPlane(pb, plane);
        size_t w = CVPixelBufferGetWidth(pb);   /* bytes in both planes */
        size_t step = plane + 1;                /* Y, then CbCr pairs */
        for (size_t y = 0; y < h; y++)
            for (size_t x = w; x < w + right; x++)
                d[y * bpr + x] = d[y * bpr + x - step];
        for (size_t y = h; y < h + bottom / step; y++)
            memcpy(d + y * bpr, d + (h - 1) * bpr, w + right);
    }
}

/* Convert BGRA bytes to limited-range BT.709 NV12 (420v). */
static void bgra_to_nv12(const uint8_t *bgra, size_t bpr, int w, int h,
                         CVPixelBufferRef out, BOOL unpremultiply)
{
    CVPixelBufferLockBaseAddress(out, 0);
    uint8_t *dy = CVPixelBufferGetBaseAddressOfPlane(out, 0);
    size_t dys = CVPixelBufferGetBytesPerRowOfPlane(out, 0);
    uint8_t *dc = CVPixelBufferGetBaseAddressOfPlane(out, 1);
    size_t dcs = CVPixelBufferGetBytesPerRowOfPlane(out, 1);
    for (int y = 0; y < h; y++) {
        const uint8_t *src = bgra + (size_t)y * bpr;
        for (int x = 0; x < w; x++) {
            const uint8_t *p = src + (size_t)x * 4;
            double b = p[0], g = p[1], r = p[2], a = p[3];
            if (unpremultiply && a > 0.0 && a < 255.0) {
                b = fmin(255.0, b * 255.0 / a);
                g = fmin(255.0, g * 255.0 / a);
                r = fmin(255.0, r * 255.0 / a);
            }
            dy[(size_t)y * dys + x] =
                clamp8(16.0 + (219.0 / 255.0) *
                (0.2126 * r + 0.7152 * g + 0.0722 * b));
        }
    }
    for (int y = 0; y < h; y += 2) {
        for (int x = 0; x < w; x += 2) {
            double r = 0, g = 0, b = 0;
            int n = 0;
            for (int dyi = 0; dyi < 2 && y + dyi < h; dyi++) {
                for (int dxi = 0; dxi < 2 && x + dxi < w; dxi++) {
                    const uint8_t *p = bgra + (size_t)(y + dyi) * bpr +
                                       (size_t)(x + dxi) * 4;
                    double bb = p[0], gg = p[1], rr = p[2], aa = p[3];
                    if (unpremultiply && aa > 0.0 && aa < 255.0) {
                        bb = fmin(255.0, bb * 255.0 / aa);
                        gg = fmin(255.0, gg * 255.0 / aa);
                        rr = fmin(255.0, rr * 255.0 / aa);
                    }
                    r += rr; g += gg; b += bb; n++;
                }
            }
            r /= n; g /= n; b /= n;
            uint8_t u = clamp8(128.0 + (224.0 / 255.0) *
                (-0.114572 * r - 0.385428 * g + 0.5 * b));
            uint8_t v = clamp8(128.0 + (224.0 / 255.0) *
                (0.5 * r - 0.454153 * g - 0.045847 * b));
            uint8_t *cp = dc + (size_t)(y / 2) * dcs + (size_t)(x / 2) * 2;
            cp[0] = u;
            cp[1] = v;
        }
    }
    extend_edges(out);
    CVPixelBufferUnlockBaseAddress(out, 0);
}

/* Alpha plane: Y = alpha (full range values), U = V = 128. */
static void bgra_to_alpha(const uint8_t *bgra, size_t bpr, int w, int h,
                          CVPixelBufferRef out)
{
    CVPixelBufferLockBaseAddress(out, 0);
    uint8_t *dy = CVPixelBufferGetBaseAddressOfPlane(out, 0);
    size_t dys = CVPixelBufferGetBytesPerRowOfPlane(out, 0);
    uint8_t *dc = CVPixelBufferGetBaseAddressOfPlane(out, 1);
    size_t dcs = CVPixelBufferGetBytesPerRowOfPlane(out, 1);
    for (int y = 0; y < h; y++) {
        const uint8_t *src = bgra + (size_t)y * bpr;
        for (int x = 0; x < w; x++)
            dy[(size_t)y * dys + x] = src[(size_t)x * 4 + 3];
    }
    for (int y = 0; y < (h + 1) / 2; y++) {
        for (int x = 0; x < (w + 1) / 2; x++) {
            dc[(size_t)y * dcs + (size_t)x * 2] = 128;
            dc[(size_t)y * dcs + (size_t)x * 2 + 1] = 128;
        }
    }
    extend_edges(out);
    CVPixelBufferUnlockBaseAddress(out, 0);
}

/* The encoder reads whole 16x16 blocks, so it needs the rows and columns that
   complete the last ones; see extend_edges(). */
static CVPixelBufferRef make_nv12(int w, int h)
{
    NSDictionary *attrs = @{
        (id)kCVPixelBufferExtendedPixelsRightKey : @((16 - w % 16) % 16),
        (id)kCVPixelBufferExtendedPixelsBottomKey : @((16 - h % 16) % 16),
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{}
    };
    CVPixelBufferRef pb = NULL;
    CVReturn r = CVPixelBufferCreate(kCFAllocatorDefault, (size_t)w, (size_t)h,
                                     kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                     (__bridge CFDictionaryRef)attrs, &pb);
    if (r != kCVReturnSuccess || !pb) fail(@"cannot allocate YUV pixel buffer");
    return pb;
}

/* ---------- frame source ---------- */
@interface VCNFrameSource : NSObject {
    BOOL _isDir;
    BOOL _unpremultiply;
    NSString *_dirPath;
    NSArray<NSString *> *_paths;
    NSUInteger _idx;
    AVAssetReader *_reader;
    AVAssetReaderTrackOutput *_output;
    CMSampleBufferRef _firstBuffer;
    int _width;
    int _height;
    double _fps;
}
@property(readonly) int width;
@property(readonly) int height;
@property(readonly) double fps;
@property(readonly) BOOL unpremultiply;
- (instancetype)initWithPath:(NSString *)path defaultFps:(double)defFps
                unpremultiply:(BOOL)unpre;
- (CVPixelBufferRef)nextFrame CF_RETURNS_RETAINED;
@end

static CVPixelBufferRef load_image_bgra(NSString *path, int *outW, int *outH)
{
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) fail([NSString stringWithFormat:@"cannot open image %@", path]);
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!img) fail([NSString stringWithFormat:@"cannot decode image %@", path]);
    int w = (int)CGImageGetWidth(img), h = (int)CGImageGetHeight(img);
    if (w <= 0 || h <= 0 || (w & 1) || (h & 1)) {
        CGImageRelease(img);
        fail(@"image dimensions must be positive and even");
    }
    CVPixelBufferRef pb = NULL;
    CVReturn r = CVPixelBufferCreate(kCFAllocatorDefault, (size_t)w, (size_t)h,
                                     kCVPixelFormatType_32BGRA, NULL, &pb);
    if (r != kCVReturnSuccess || !pb) {
        CGImageRelease(img);
        fail(@"cannot allocate BGRA pixel buffer");
    }
    CVPixelBufferLockBaseAddress(pb, 0);
    void *base = CVPixelBufferGetBaseAddress(pb);
    size_t bpr = CVPixelBufferGetBytesPerRow(pb);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(base, (size_t)w, (size_t)h, 8, bpr,
                            cs, kCGImageAlphaPremultipliedFirst |
                                kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    if (!ctx) {
        CVPixelBufferUnlockBaseAddress(pb, 0);
        CVBufferRelease(pb);
        CGImageRelease(img);
        fail(@"cannot create bitmap context");
    }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    /* Replace pixels instead of source-over blending into recycled buffers. */
    CGContextSetBlendMode(ctx, kCGBlendModeCopy);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img);
    CGContextRelease(ctx);
    CGImageRelease(img);
    CVPixelBufferUnlockBaseAddress(pb, 0);
    if (outW) *outW = w;
    if (outH) *outH = h;
    return pb;
}

@implementation VCNFrameSource
- (instancetype)initWithPath:(NSString *)path defaultFps:(double)defFps
                unpremultiply:(BOOL)unpre
{
    self = [super init];
    if (!self) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:path isDirectory:&isDir])
        fail([NSString stringWithFormat:@"input not found: %@", path]);
    if (isDir) {
        _isDir = YES;
        _unpremultiply = YES; /* CGContext bitmap is premultiplied */
        _dirPath = [path copy];
        NSArray<NSString *> *all = [fm contentsOfDirectoryAtPath:path error:nil];
        NSMutableArray<NSString *> *imgs = [NSMutableArray array];
        NSSet<NSString *> *exts = [NSSet setWithObjects:@"png", @"jpg", @"jpeg",
                                   @"tif", @"tiff", nil];
        for (NSString *name in all) {
            if ([name hasPrefix:@"."]) continue;
            if ([exts containsObject:name.pathExtension.lowercaseString])
                [imgs addObject:name];
        }
        [imgs sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [a localizedStandardCompare:b];
        }];
        if (imgs.count == 0) fail(@"image directory is empty");
        _paths = [imgs copy];
        CVPixelBufferRef first = load_image_bgra(
            [path stringByAppendingPathComponent:_paths[0]], &_width, &_height);
        CVPixelBufferRelease(first);
        _fps = defFps > 0 ? defFps : 12.0;
        return self;
    }
    _isDir = NO;
    _unpremultiply = unpre;
    NSURL *url = [NSURL fileURLWithPath:path];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSArray<AVAssetTrack *> *tracks = nil;
    __block NSError *lerr = nil;
    [asset loadTracksWithMediaType:AVMediaTypeVideo
                 completionHandler:^(NSArray<AVAssetTrack *> *t, NSError *e) {
        tracks = t; lerr = e; dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (lerr || tracks.count == 0)
        fail([NSString stringWithFormat:@"no video track in %@", path]);
    AVAssetTrack *track = tracks.firstObject;
    float nominal = track.nominalFrameRate;
    _fps = nominal > 0.0f ? (double)nominal : defFps;
    NSError *err = nil;
    _reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
    if (!_reader || err) fail(@"cannot create asset reader");
    NSDictionary *settings = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA)
    };
    _output = [[AVAssetReaderTrackOutput alloc]
               initWithTrack:track outputSettings:settings];
    _output.alwaysCopiesSampleData = NO;
    if (![_reader canAddOutput:_output]) fail(@"cannot add reader output");
    [_reader addOutput:_output];
    if (![_reader startReading]) fail(@"cannot start reading input video");
    CMSampleBufferRef sb = [_output copyNextSampleBuffer];
    if (!sb) fail(@"input video has no frames");
    CVImageBufferRef ib = CMSampleBufferGetImageBuffer(sb);
    if (!ib) { CFRelease(sb); fail(@"input video frame has no image buffer"); }
    _width = (int)CVPixelBufferGetWidth(ib);
    _height = (int)CVPixelBufferGetHeight(ib);
    if ((_width & 1) || (_height & 1))
        fail(@"video dimensions must be even");
    _firstBuffer = sb;
    return self;
}

- (int)width { return _width; }
- (int)height { return _height; }
- (double)fps { return _fps; }
- (BOOL)unpremultiply { return _unpremultiply; }

- (CVPixelBufferRef)nextFrame
{
    if (_isDir) {
        if (_idx >= _paths.count) return NULL;
        NSString *p = [_dirPath stringByAppendingPathComponent:_paths[_idx++]];
        int w = 0, h = 0;
        CVPixelBufferRef pb = load_image_bgra(p, &w, &h);
        if (w != _width || h != _height) {
            CVPixelBufferRelease(pb);
            fail(@"all images in a sequence must have the same dimensions");
        }
        return pb;
    }
    CMSampleBufferRef sb = NULL;
    if (_firstBuffer) {
        sb = _firstBuffer;
        _firstBuffer = NULL;
    } else {
        sb = [_output copyNextSampleBuffer];
    }
    if (!sb) return NULL;
    CVImageBufferRef ib = CMSampleBufferGetImageBuffer(sb);
    if (!ib) { CFRelease(sb); return NULL; }
    CVPixelBufferRef pb = (CVPixelBufferRef)CFRetain(ib);
    CFRelease(sb);
    return pb;
}

- (void)dealloc
{
    if (_firstBuffer) CFRelease(_firstBuffer);
}
@end

/* ---------- hardware encoder ---------- */
@class VCNEncoder;
static void vcn_encode_callback(void *refcon, void *srcRef, OSStatus status,
                                VTEncodeInfoFlags flags,
                                CMSampleBufferRef sb);

@interface VCNEncoder : NSObject {
    VTCompressionSessionRef _session;
    NSMutableArray *_frames;
    NSMutableArray *_params;
    NSInteger _n;
    BOOL _failed;
    NSString *_errMsg;
    int _fps;
    int _keyint;
    int _width;
    int _height;
    NSString *_encoderID;
    BOOL _hardware;
    NSString *_outPath;
    NSSet *_forceKeys;
    NSMutableIndexSet *_keyIndexes;
}
@property(readonly) NSString *encoderID;
@property(readonly) BOOL hardware;
@property(readonly) NSArray<NSNumber *> *keyframes;
- (instancetype)initWithWidth:(int)w height:(int)h fps:(int)fps
                       keyint:(int)keyint bitrate:(int)bitrate
                   outputPath:(NSString *)outPath
                     forceKeys:(NSSet<NSNumber *> *)forceKeys;
- (void)encodePixelBuffer:(CVPixelBufferRef)pb index:(NSInteger)idx;
- (void)finish;
- (void)handleStatus:(OSStatus)status sourceRef:(void *)src
              sample:(CMSampleBufferRef)sb;
@end

static void vcn_encode_callback(void *refcon, void *srcRef, OSStatus status,
                                VTEncodeInfoFlags flags,
                                CMSampleBufferRef sb)
{
    (void)flags;
    VCNEncoder *e = (__bridge VCNEncoder *)refcon;
    [e handleStatus:status sourceRef:srcRef sample:sb];
}

static void append_start_code(NSMutableData *d)
{
    static const uint8_t sc[4] = {0, 0, 0, 1};
    [d appendBytes:sc length:4];
}

@implementation VCNEncoder
- (instancetype)initWithWidth:(int)w height:(int)h fps:(int)fps
                       keyint:(int)keyint bitrate:(int)bitrate
                   outputPath:(NSString *)outPath
                     forceKeys:(NSSet<NSNumber *> *)forceKeys
{
    self = [super init];
    if (!self) return nil;
    _width = w; _height = h; _fps = fps; _keyint = keyint;
    _outPath = [outPath copy];
    _forceKeys = [forceKeys copy] ?: [NSSet set];
    _keyIndexes = [NSMutableIndexSet indexSet];
    _frames = [NSMutableArray array];
    _params = [NSMutableArray array];
    CFMutableDictionaryRef spec = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(spec,
        kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder,
        kCFBooleanTrue);
    OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault, w, h,
        kCMVideoCodecType_HEVC, spec, NULL, NULL, vcn_encode_callback,
        (__bridge void *)self, &_session);
    CFRelease(spec);
    if (st != noErr || !_session)
        fail([NSString stringWithFormat:@"VTCompressionSessionCreate failed (%d)", (int)st]);
    CFTypeRef v = NULL;
    if (VTSessionCopyProperty(_session, CFSTR("EncoderID"), kCFAllocatorDefault,
                              &v) == noErr && v) {
        _encoderID = [NSString stringWithFormat:@"%@", (__bridge id)v];
        CFRelease(v);
    } else {
        _encoderID = @"unknown";
    }
    NSNumber *nkey = @(keyint), *nfps = @(fps), *nbr = @(bitrate);
    st = VTSessionSetProperty(_session,
        kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    if (st == noErr)
        st = VTSessionSetProperty(_session,
            kVTCompressionPropertyKey_MaxKeyFrameInterval,
            (__bridge CFTypeRef)nkey);
    if (st == noErr)
        st = VTSessionSetProperty(_session,
            kVTCompressionPropertyKey_ProfileLevel,
            kVTProfileLevel_HEVC_Main_AutoLevel);
    if (st == noErr)
        st = VTSessionSetProperty(_session,
            kVTCompressionPropertyKey_RealTime, kCFBooleanFalse);
    if (st == noErr)
        st = VTSessionSetProperty(_session,
            kVTCompressionPropertyKey_ExpectedFrameRate,
            (__bridge CFTypeRef)nfps);
    if (st == noErr)
        st = VTSessionSetProperty(_session,
            kVTCompressionPropertyKey_AverageBitRate,
            (__bridge CFTypeRef)nbr);
    if (st != noErr)
        fail([NSString stringWithFormat:@"encoder property failed (%d)", (int)st]);
    st = VTCompressionSessionPrepareToEncodeFrames(_session);
    if (st != noErr)
        fail([NSString stringWithFormat:@"PrepareToEncodeFrames failed (%d)", (int)st]);
    CFTypeRef hw = NULL;
    _hardware = NO;
    if (VTSessionCopyProperty(_session,
            CFSTR("UsingHardwareAcceleratedVideoEncoder"),
            kCFAllocatorDefault, &hw) == noErr && hw) {
        _hardware = CFBooleanGetValue((CFBooleanRef)hw) ? YES : NO;
        CFRelease(hw);
    }
    if (!_hardware)
        fail(@"hardware-accelerated HEVC encoder is not in use");
    return self;
}

- (NSString *)encoderID { return _encoderID; }
- (BOOL)hardware { return _hardware; }
- (NSArray<NSNumber *> *)keyframes
{
    NSMutableArray<NSNumber *> *a = [NSMutableArray array];
    [_keyIndexes enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) {
        (void)stop;
        [a addObject:@(idx)];
    }];
    return a;
}

- (void)handleStatus:(OSStatus)status sourceRef:(void *)src
              sample:(CMSampleBufferRef)sb
{
    @synchronized(self) {
        if (status != noErr || !sb) {
            _failed = YES;
            _errMsg = [NSString stringWithFormat:@"encode callback status %d", (int)status];
            return;
        }
        NSInteger idx = (NSInteger)(intptr_t)src;
        while ((NSInteger)_frames.count <= idx) {
            [_frames addObject:[NSNull null]];
            [_params addObject:[NSNull null]];
        }
        CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
        if (!bb) {
            _failed = YES;
            _errMsg = @"encoded sample has no block buffer";
            return;
        }
        size_t total = CMBlockBufferGetDataLength(bb);
        uint8_t *tmp = malloc(total);
        if (!tmp) fail(@"out of memory");
        if (CMBlockBufferCopyDataBytes(bb, 0, total, tmp) != kCMBlockBufferNoErr) {
            free(tmp);
            _failed = YES;
            _errMsg = @"cannot copy encoded data";
            return;
        }
        NSMutableData *ab = [NSMutableData data];
        size_t off = 0;
        while (off + 4 <= total) {
            uint32_t len = ((uint32_t)tmp[off] << 24) |
                           ((uint32_t)tmp[off+1] << 16) |
                           ((uint32_t)tmp[off+2] << 8) |
                           (uint32_t)tmp[off+3];
            off += 4;
            if (len == 0 || off + len > total) break;
            append_start_code(ab);
            [ab appendBytes:tmp + off length:len];
            off += len;
        }
        free(tmp);
        if (ab.length == 0) {
            _failed = YES;
            _errMsg = @"empty encoded sample";
            return;
        }
        _frames[idx] = [ab copy];
        BOOL key = NO;
        CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
        if (att && CFArrayGetCount(att) > 0) {
            CFDictionaryRef d = CFArrayGetValueAtIndex(att, 0);
            CFBooleanRef ns = d ? CFDictionaryGetValue(d, kCMSampleAttachmentKey_NotSync) : NULL;
            key = (ns && CFBooleanGetValue(ns)) ? NO : YES;
        } else {
            key = YES;
        }
        if (key) {
            [_keyIndexes addIndex:(NSUInteger)idx];
            CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
            size_t count = 0;
            int nalLen = 0;
            if (fd && CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                          fd, 0, NULL, NULL, &count, &nalLen) == noErr) {
                NSMutableData *ps = [NSMutableData data];
                for (size_t i = 0; i < count; i++) {
                    const uint8_t *p = NULL;
                    size_t sz = 0;
                    if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                            fd, i, &p, &sz, NULL, NULL) == noErr && p && sz) {
                        append_start_code(ps);
                        [ps appendBytes:p length:sz];
                    }
                }
                if (ps.length) _params[idx] = [ps copy];
            }
        }
        if (idx + 1 > _n) _n = idx + 1;
    }
}

- (void)encodePixelBuffer:(CVPixelBufferRef)pb index:(NSInteger)idx
{
    CFMutableDictionaryRef opts = NULL;
    if (idx == 0 || (idx % _keyint) == 0 ||
        [_forceKeys containsObject:@(idx)]) {
        opts = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(opts, kVTEncodeFrameOptionKey_ForceKeyFrame,
                             kCFBooleanTrue);
    }
    CMTime pts = CMTimeMake((int64_t)idx, (int32_t)_fps);
    CMTime dur = CMTimeMake(1, (int32_t)_fps);
    OSStatus st = VTCompressionSessionEncodeFrame(_session, pb, pts, dur,
        opts, (void *)(intptr_t)idx, NULL);
    if (opts) CFRelease(opts);
    if (st != noErr)
        fail([NSString stringWithFormat:@"EncodeFrame failed at %ld (%d)",
              (long)idx, (int)st]);
}

- (void)finish
{
    OSStatus st = VTCompressionSessionCompleteFrames(_session, kCMTimeInvalid);
    if (st != noErr)
        fail([NSString stringWithFormat:@"CompleteFrames failed (%d)", (int)st]);
    if (_failed) fail(_errMsg ?: @"encoder failed");
    if (_session) {
        VTCompressionSessionInvalidate(_session);
        CFRelease(_session);
        _session = NULL;
    }
    NSMutableData *out = [NSMutableData data];
    for (NSInteger i = 0; i < _n; i++) {
        if (i >= (NSInteger)_frames.count ||
            ![_frames[i] isKindOfClass:[NSData class]])
            fail(@"missing encoded frame");
        id ps = _params[i];
        if ([ps isKindOfClass:[NSData class]]) [out appendData:ps];
        [out appendData:_frames[i]];
    }
    if (![out writeToFile:_outPath atomically:YES])
        fail([NSString stringWithFormat:@"cannot write %@", _outPath]);
    printf("vcnlayers: encoded %ld frames -> %s (encoder %s)\n",
           (long)_n, _outPath.UTF8String, _encoderID.UTF8String);
}

- (void)dealloc
{
    if (_session) {
        VTCompressionSessionInvalidate(_session);
        CFRelease(_session);
        _session = NULL;
    }
}
@end

/* ---------- helpers ---------- */
static NSString *make_workdir(NSString *keep)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    if (keep.length) {
        NSError *err = nil;
        if (![fm createDirectoryAtPath:keep withIntermediateDirectories:YES
                            attributes:nil error:&err])
            fail([NSString stringWithFormat:@"cannot create %@", keep]);
        return keep;
    }
    NSString *d = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"vcnlayers-%@", NSUUID.UUID.UUIDString]];
    NSError *err = nil;
    if (![fm createDirectoryAtPath:d withIntermediateDirectories:YES
                        attributes:nil error:&err])
        fail(@"cannot create temporary directory");
    return d;
}

static int pick_fps(int requested, double sourceFps)
{
    int fps = requested;
    if (fps <= 0) {
        fps = sourceFps > 0 ? (int)lround(sourceFps) : 12;
        if (fps <= 0) fps = 12;
    }
    if (fps > 0 && 600 % fps == 0) return fps;
    fail([NSString stringWithFormat:
          @"fps %d must divide 600; pass --fps with a supported rate", fps]);
    return 12;
}

static void parse_common_option(NSString *a, int argc, char **argv, int *i,
                                int *fps, int *bitrate, int *keyint,
                                int *baseline, int *dadj, double *fov,
                                NSString **keep, BOOL *unpre)
{
    #define NEXTVAL(nm) (([a isEqualToString:nm] && *i + 1 < argc) ? [NSString stringWithUTF8String:argv[++(*i)]] : nil)
    NSString *v;
    if ([a isEqualToString:@"--premultiplied"]) { *unpre = YES; return; }
    if ((v = NEXTVAL(@"--fps"))) { *fps = atoi(v.UTF8String); return; }
    if ([a hasPrefix:@"--fps="]) { *fps = atoi(a.UTF8String + 6); return; }
    if ((v = NEXTVAL(@"--bitrate"))) { *bitrate = atoi(v.UTF8String); return; }
    if ([a hasPrefix:@"--bitrate="]) { *bitrate = atoi(a.UTF8String + 10); return; }
    if ((v = NEXTVAL(@"--keyint"))) { *keyint = atoi(v.UTF8String); return; }
    if ([a hasPrefix:@"--keyint="]) { *keyint = atoi(a.UTF8String + 9); return; }
    if ((v = NEXTVAL(@"--baseline"))) { *baseline = atoi(v.UTF8String); return; }
    if ([a hasPrefix:@"--baseline="]) { *baseline = atoi(a.UTF8String + 11); return; }
    if ((v = NEXTVAL(@"--dadj"))) { *dadj = atoi(v.UTF8String); return; }
    if ([a hasPrefix:@"--dadj="]) { *dadj = atoi(a.UTF8String + 7); return; }
    if ((v = NEXTVAL(@"--fov"))) { *fov = atof(v.UTF8String); return; }
    if ([a hasPrefix:@"--fov="]) { *fov = atof(a.UTF8String + 6); return; }
    if ((v = NEXTVAL(@"--keep"))) { *keep = v; return; }
    if ([a hasPrefix:@"--keep="]) { *keep = [a substringFromIndex:7]; return; }
    #undef NEXTVAL
    fail([NSString stringWithFormat:@"unknown option %@", a]);
}

static void usage(void)
{
    fprintf(stderr,
        "usage: vcnlayers alpha  <input> <out.mov> [--fps=N] [--bitrate=bps]\n"
        "                           [--keyint=N] [--keep=dir] [--premultiplied]\n"
        "       vcnlayers stereo <left> <right> <out.mov> [--fps=N]\n"
        "                           [--bitrate=bps] [--keyint=N]\n"
        "                           [--baseline=um] [--dadj=val] [--fov=deg]\n"
        "                           [--keep=dir]\n"
        "       vcnlayers join-alpha  <color.hevc> <alpha.hevc> <out.mov> [--fps=N]\n"
        "       vcnlayers join-stereo <left.hevc> <right.hevc> <out.mov> [--fps=N]\n"
        "                             [--baseline=um] [--dadj=val] [--fov=deg]\n"
        "       vcnlayers split <in.hevc> <base.hevc> <layer1.hevc>\n");
    exit(2);
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc < 2) usage();
        NSString *cmd = [NSString stringWithUTF8String:argv[1]];
        int fps = 0, bitrate = 1000000, keyint = 12;
        int baseline = 64000, dadj = 200;
        double fov = 90.0;
        NSString *keep = nil;
        BOOL unpre = NO;
        NSMutableArray<NSString *> *pos = [NSMutableArray array];
        for (int i = 2; i < argc; i++) {
            NSString *a = [NSString stringWithUTF8String:argv[i]];
            if ([a hasPrefix:@"--"]) {
                parse_common_option(a, argc, argv, &i, &fps, &bitrate, &keyint,
                                    &baseline, &dadj, &fov, &keep, &unpre);
            } else {
                [pos addObject:a];
            }
        }
        int hfov_milli = (int)llround(fov * 1000.0);
        if (hfov_milli <= 0) fail(@"--fov must be positive");
        if ([cmd isEqualToString:@"split"]) {
            if (pos.count != 3) usage();
            return split_layers(pos[0].UTF8String, pos[1].UTF8String,
                                pos[2].UTF8String);
        }
        if ([cmd isEqualToString:@"join-alpha"]) {
            if (pos.count != 3) usage();
            int f = fps > 0 ? fps : 12;
            if (600 % f) fail(@"fps must divide 600");
            NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                [NSString stringWithFormat:@"vcnlayers-join-%@.hevc", NSUUID.UUID.UUIDString]];
            int colour[3] = {1, 1, 1};
            int rc = join_alpha_streams(pos[0].UTF8String, pos[1].UTF8String,
                                        tmp.UTF8String, colour);
            if (rc == 0)
                rc = mov_write_alpha(tmp.UTF8String, pos[2].UTF8String, f, colour);
            [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
            return rc;
        }
        if ([cmd isEqualToString:@"join-stereo"]) {
            if (pos.count != 3) usage();
            int f = fps > 0 ? fps : 24;
            if (600 % f) fail(@"fps must divide 600");
            NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                [NSString stringWithFormat:@"vcnlayers-join-%@.hevc", NSUUID.UUID.UUIDString]];
            int colour[4] = {1, 1, 1, 0};
            int rc = join_stereo_streams(pos[0].UTF8String, pos[1].UTF8String,
                                         tmp.UTF8String, 0, colour);
            if (rc == 0)
                rc = mov_write_stereo(tmp.UTF8String, pos[2].UTF8String, f,
                                      baseline, dadj, hfov_milli, colour);
            [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
            return rc;
        }
        BOOL alphaMode = [cmd isEqualToString:@"alpha"];
        BOOL stereoMode = [cmd isEqualToString:@"stereo"];
        if (!alphaMode && !stereoMode) usage();
        if ((alphaMode && pos.count != 2) || (stereoMode && pos.count != 3))
            usage();
        if (keyint <= 0) fail(@"--keyint must be positive");
        if (bitrate <= 0) fail(@"--bitrate must be positive");

        NSString *srcA = pos[0];
        NSString *srcB = stereoMode ? pos[1] : nil;
        NSString *outPath = pos[alphaMode ? 1 : 2];
        /* Probe dimensions and frame rate before allocating encoders. */
        VCNFrameSource *probe = [[VCNFrameSource alloc] initWithPath:srcA
            defaultFps:(alphaMode ? 12.0 : 24.0) unpremultiply:unpre];
        int w = probe.width, h = probe.height;
        int f = pick_fps(fps, probe.fps);
        probe = nil;
        if (stereoMode) {
            VCNFrameSource *probe2 = [[VCNFrameSource alloc] initWithPath:srcB
                defaultFps:24.0 unpremultiply:NO];
            if (probe2.width != w || probe2.height != h)
                fail(@"left and right eye dimensions differ");
            probe2 = nil;
        }
        NSString *work = make_workdir(keep);
        NSString *p1 = [work stringByAppendingPathComponent:
                        alphaMode ? @"color.hevc" : @"left.hevc"];
        NSString *p2 = [work stringByAppendingPathComponent:
                        alphaMode ? @"alpha.hevc" : @"right.hevc"];
        NSString *pj = [work stringByAppendingPathComponent:@"joined.hevc"];
        NSArray<NSNumber *> *keys1 = nil, *keys2 = nil;
        NSSet<NSNumber *> *force = [NSSet set];
        NSInteger n = 0;
        for (int attempt = 0; attempt < 4; attempt++) {
            VCNFrameSource *s1 = [[VCNFrameSource alloc] initWithPath:srcA
                defaultFps:(alphaMode ? 12.0 : 24.0) unpremultiply:unpre];
            VCNFrameSource *s2 = stereoMode ? [[VCNFrameSource alloc] initWithPath:srcB
                defaultFps:24.0 unpremultiply:NO] : nil;
            VCNEncoder *enc1 = [[VCNEncoder alloc] initWithWidth:w height:h fps:f
                keyint:keyint bitrate:bitrate outputPath:p1 forceKeys:force];
            VCNEncoder *enc2 = [[VCNEncoder alloc] initWithWidth:w height:h fps:f
                keyint:keyint bitrate:bitrate outputPath:p2 forceKeys:force];
            if (attempt == 0)
                printf("vcnlayers: %dx%d %d fps, keyint %d, encoder %s\n",
                       w, h, f, keyint, enc1.encoderID.UTF8String);
            n = 0;
            NSMutableArray<NSValue *> *held1 = [NSMutableArray array];
            NSMutableArray<NSValue *> *held2 = [NSMutableArray array];
            for (;;) {
                CVPixelBufferRef b1 = [s1 nextFrame];
                CVPixelBufferRef b2 = stereoMode ? [s2 nextFrame] : NULL;
                if (!b1 && !b2) break;
                if (!b1 || (stereoMode && !b2)) {
                    if (b1) CVPixelBufferRelease(b1);
                    if (b2) CVPixelBufferRelease(b2);
                    fail(@"left and right inputs have different frame counts");
                }
                CVPixelBufferRef y1 = make_nv12(w, h);
                CVPixelBufferRef y2 = make_nv12(w, h);
                CVPixelBufferLockBaseAddress(b1, kCVPixelBufferLock_ReadOnly);
                const uint8_t *base1 = CVPixelBufferGetBaseAddress(b1);
                size_t bpr1 = CVPixelBufferGetBytesPerRow(b1);
                if (alphaMode) {
                    bgra_to_nv12(base1, bpr1, w, h, y1, s1.unpremultiply);
                    bgra_to_alpha(base1, bpr1, w, h, y2);
                } else {
                    bgra_to_nv12(base1, bpr1, w, h, y1, NO);
                    CVPixelBufferLockBaseAddress(b2, kCVPixelBufferLock_ReadOnly);
                    const uint8_t *base2 = CVPixelBufferGetBaseAddress(b2);
                    size_t bpr2 = CVPixelBufferGetBytesPerRow(b2);
                    bgra_to_nv12(base2, bpr2, w, h, y2, NO);
                    CVPixelBufferUnlockBaseAddress(b2, kCVPixelBufferLock_ReadOnly);
                }
                CVPixelBufferUnlockBaseAddress(b1, kCVPixelBufferLock_ReadOnly);
                /* Keep the NV12 buffers alive until the hardware encoder is done. */
                [held1 addObject:[NSValue valueWithPointer:y1]];
                [held2 addObject:[NSValue valueWithPointer:y2]];
                CVPixelBufferRelease(b1);
                if (b2) CVPixelBufferRelease(b2);
                n++;
            }
            if (n == 0) fail(@"no frames to encode");
            /* Feed one hardware session at a time; concurrent sessions on the
               VCN encoder can corrupt in-flight frames. */
            for (NSInteger i = 0; i < n; i++)
                [enc1 encodePixelBuffer:(CVPixelBufferRef)held1[i].pointerValue index:i];
            [enc1 finish];
            for (NSInteger i = 0; i < n; i++)
                [enc2 encodePixelBuffer:(CVPixelBufferRef)held2[i].pointerValue index:i];
            [enc2 finish];
            for (NSValue *v in held1)
                CVPixelBufferRelease((CVPixelBufferRef)v.pointerValue);
            for (NSValue *v in held2)
                CVPixelBufferRelease((CVPixelBufferRef)v.pointerValue);
            held1 = nil; held2 = nil;
            keys1 = enc1.keyframes;
            keys2 = enc2.keyframes;
            if ([keys1 isEqualToArray:keys2]) break;
            NSMutableSet<NSNumber *> *u = [NSMutableSet setWithArray:keys1];
            [u addObjectsFromArray:keys2];
            force = [u copy];
            if (attempt == 3)
                fail(@"encoders could not agree on keyframe positions");
            printf("vcnlayers: layer keyframes differ (%s vs %s); retrying with forced keyframes\n",
                   [keys1.description UTF8String], [keys2.description UTF8String]);
        }
        int rc;
        if (alphaMode) {
            int colour[3] = {1, 1, 1};
            rc = join_alpha_streams(p1.UTF8String, p2.UTF8String, pj.UTF8String,
                                    colour);
            if (rc == 0)
                rc = mov_write_alpha(pj.UTF8String, outPath.UTF8String, f, colour);
        } else {
            int colour[4] = {1, 1, 1, 0};
            rc = join_stereo_streams(p1.UTF8String, p2.UTF8String,
                                     pj.UTF8String, 0, colour);
            if (rc == 0)
                rc = mov_write_stereo(pj.UTF8String, outPath.UTF8String, f,
                                      baseline, dadj, hfov_milli, colour);
        }
        if (keep.length) {
            printf("vcnlayers: kept streams in %s\n", work.UTF8String);
        } else {
            [[NSFileManager defaultManager] removeItemAtPath:work error:nil];
        }
        if (rc != 0) fail(@"join or mux failed");
        printf("vcnlayers: wrote %s (%ld frames)\n", outPath.UTF8String, (long)n);
        return 0;
    }
}
