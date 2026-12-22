/*
 * check_layers.m - check a two-layer MOV the way a reader does.
 *
 *   check_layers stereo <file.mov>
 *   check_layers alpha  <file.mov> [source-image-dir]
 *
 * Both modes read the track with AVFoundation and CoreMedia, check hvcC, and
 * walk the VPS extension bit by bit (H.265 F.7.3.2.1.1) to its last bit.
 * stereo checks which layer belongs to which eye and the spatial metadata; it
 * needs no stereo decoder. alpha checks the points of Apple's "HEVC Video with
 * Alpha Interoperability Profile", decodes every frame to BGRA and, given the
 * source images, compares colour and transparency with them.
 * Exit code 0 when every check passes.
 */
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

static int failures;
static void check(BOOL ok, const char *what)
{
    if (!ok) { fprintf(stderr, "check_layers: FAIL: %s\n", what); failures++; }
}

/* ---------- bit reader over a NAL without emulation prevention ---------- */
typedef struct { NSData *d; size_t pos, end; BOOL bad; } bits_t;

static bits_t bits_open(NSData *nal)
{
    const uint8_t *p = nal.bytes;
    NSMutableData *r = [NSMutableData data];
    int zeros = 0;
    for (NSUInteger i = 2; i < nal.length; i++) {
        if (zeros >= 2 && p[i] == 3) { zeros = 0; continue; }
        [r appendBytes:p + i length:1];
        zeros = p[i] ? 0 : zeros + 1;
    }
    bits_t b = { r, 0, r.length * 8, NO };
    const uint8_t *q = r.bytes;
    while (b.end && !((q[(b.end - 1) / 8] >> (7 - (b.end - 1) % 8)) & 1)) b.end--;
    if (b.end) b.end--;          /* drop rbsp_stop_one_bit */
    return b;
}

static uint32_t u(bits_t *b, int n)
{
    uint32_t v = 0;
    const uint8_t *q = b->d.bytes;
    while (n--) {
        if (b->pos >= b->end) { b->bad = YES; return 0; }
        v = (v << 1) | ((q[b->pos / 8] >> (7 - b->pos % 8)) & 1);
        b->pos++;
    }
    return v;
}

static uint32_t ue(bits_t *b)
{
    int z = 0;
    while (!b->bad && u(b, 1) == 0) z++;
    if (b->bad || z > 31) { b->bad = YES; return 0; }
    return (uint32_t)((1ull << z) - 1 + u(b, z));
}

/* profile_tier_level with the profile present; returns general_profile_idc. */
static uint32_t ptl(bits_t *b, uint32_t *compat, uint32_t *flags)
{
    u(b, 3);
    uint32_t idc = u(b, 5);
    *compat = u(b, 32);
    *flags = u(b, 16);
    u(b, 32);
    u(b, 8);
    return idc;
}

static void check_multiview_ptl(bits_t *b, const char *where)
{
    uint32_t compat, flags;
    uint32_t idc = ptl(b, &compat, &flags);
    if (idc != 6 || !(compat & (1u << 25)) || (flags & 0x0FFF) != 0x0F88) {
        fprintf(stderr, "check_layers: FAIL: %s: profile %u compat %08x "
                "flags %04x is not Multiview Main\n", where, idc, compat, flags);
        failures++;
    }
}

static void check_main_ptl(bits_t *b, const char *what)
{
    uint32_t compat, flags;
    check(ptl(b, &compat, &flags) == 1 && (compat & (1u << 30)), what);
}

/* Returns direct_dependency_flag[1][0], or -1. */
static int check_vps(NSData *nal, int width, int height, BOOL alpha)
{
    bits_t b = bits_open(nal);
    check(u(&b, 4) == 0, "VPS id is 0");
    u(&b, 2);
    check(u(&b, 6) == 1, "VPS declares two layers");
    check(u(&b, 3) == 0, "VPS has one temporal sub-layer");
    u(&b, 17);
    check_main_ptl(&b, "VPS general profile is Main");
    u(&b, 1); ue(&b); ue(&b); ue(&b);
    check(u(&b, 6) == 1, "vps_max_layer_id is 1");
    check(ue(&b) == 1, "VPS has two layer sets");
    check(u(&b, 2) == 3, "second layer set holds both layers");
    check(u(&b, 1) == 0, "VPS timing info absent");
    if (u(&b, 1) != 1) { check(NO, "VPS extension present"); return -1; }
    while (b.pos % 8) u(&b, 1);
    u(&b, 8);
    check(u(&b, 1) == 0, "splitting_flag is 0");
    check(u(&b, 16) == (alpha ? 0x1000 : 0x4000),
          alpha ? "the only scalability type is auxiliary"
                : "the only scalability type is multiview");
    int len = (int)u(&b, 3) + 1;
    if (u(&b, 1)) check(u(&b, 6) == 1, "layer_id_in_nuh[1] is 1");
    check(u(&b, len) == 1, alpha ? "second layer has AuxId 1 (alpha)"
                                 : "second layer has view order index 1");
    int vlen = (int)u(&b, 4);
    if (alpha) check(vlen == 0, "no view ids");
    else check(vlen > 0 && u(&b, vlen) == 0 && u(&b, vlen) == 1, "view ids are 0 and 1");
    int dep = (int)u(&b, 1);
    if (alpha) check(dep == 0, "alpha does not depend on the base layer");
    if (!dep) check(ue(&b) == 0, "num_add_layer_sets is 0");
    check(u(&b, 2) == 0, "no sub-layer or temporal-id info");
    u(&b, 1);
    check(ue(&b) == 2, "three profile_tier_level structures");
    check(u(&b, 1) == 1, "second layer states its profile");
    if (alpha) check_main_ptl(&b, "VPS alpha layer profile is Main");
    else check_multiview_ptl(&b, "VPS");
    check(ue(&b) == 0, "no added output layer sets");
    check(u(&b, 2) == 0, "both layers are output");
    check(u(&b, 2) == 1 && u(&b, 2) == 2, "profile indexes are 1 and 2");
    check(ue(&b) == 0, "one representation format");
    uint32_t w = u(&b, 16), h = u(&b, 16);
    check(u(&b, 1) == 1, "representation format states chroma and depth");
    check(u(&b, 2) == 1 && u(&b, 8) == 0, "4:2:0, 8 bit");
    if (u(&b, 1)) {
        uint32_t l = ue(&b), r = ue(&b), t = ue(&b), o = ue(&b);
        w -= 2 * (l + r); h -= 2 * (t + o);
    }
    check(w == (uint32_t)width && h == (uint32_t)height,
          "VPS picture size matches the track");
    u(&b, 2);
    if (!dep) check(u(&b, 1) == (alpha ? 1 : 0), "poc_lsb_not_present_flag matches the slices");
    u(&b, 1); ue(&b); ue(&b); ue(&b); ue(&b);
    check(ue(&b) == 0, "direct_dep_type_len_minus2 is 0");
    BOOL all = u(&b, 1);
    if (all || dep) check(u(&b, 2) <= 2, "dependency type is valid");
    check(ue(&b) == 0, "no VPS extension data");
    check(u(&b, 1) == 0, "no VPS VUI");
    check(u(&b, 1) == 0, "vps_extension2_flag is 0");
    check(!b.bad && b.pos == b.end, "VPS extension ends at its last bit");
    return dep;
}

/* Parameter sets of an hvcC or lhvC record, by NAL type and layer. */
static NSData *find_nal(NSData *rec, size_t header, int type, int layer)
{
    const uint8_t *p = rec.bytes;
    if (rec.length < header) return nil;
    size_t i = header;
    for (int a = 0; a < p[header - 1]; a++) {
        if (i + 3 > rec.length) return nil;
        int count = p[i + 1] << 8 | p[i + 2];
        i += 3;
        for (; count > 0; count--) {
            if (i + 2 > rec.length) return nil;
            size_t n = (size_t)(p[i] << 8 | p[i + 1]);
            i += 2;
            if (n < 2 || i + n > rec.length) return nil;
            if (((p[i] >> 1) & 63) == type &&
                ((p[i] & 1) << 5 | p[i + 1] >> 3) == layer)
                return [rec subdataWithRange:NSMakeRange(i, n)];
            i += n;
        }
    }
    return nil;
}

/* array_completeness of hvcC: 1 for parameter sets, 0 for SEI ('hvc1'). */
static void check_arrays(NSData *hvcc)
{
    const uint8_t *p = hvcc.bytes;
    size_t i = 23;
    for (int a = 0; a < p[22] && i + 3 <= hvcc.length; a++) {
        check((p[i] >> 7) == ((p[i] & 63) < 39), "hvcC array_completeness");
        int count = p[i + 1] << 8 | p[i + 2];
        i += 3;
        for (; count > 0 && i + 2 <= hvcc.length; count--)
            i += 2 + (size_t)(p[i] << 8 | p[i + 1]);
    }
    check(i == hvcc.length, "hvcC arrays fill the record");
}

static void check_config(NSDictionary *ext, CMVideoDimensions dim)
{
    NSDictionary *atoms = ext[(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms];
    NSData *hvcc = atoms[@"hvcC"], *lhvc = atoms[@"lhvC"];
    if (![hvcc isKindOfClass:NSData.class] || hvcc.length < 23 ||
        ![lhvc isKindOfClass:NSData.class]) {
        check(NO, "hvcC and lhvC present");
        return;
    }
    check_arrays(hvcc);
    NSData *vps = find_nal(hvcc, 23, 32, 0), *sei = find_nal(hvcc, 23, 39, 0);
    NSData *sps1 = find_nal(lhvc, 6, 33, 1), *pps1 = find_nal(lhvc, 6, 34, 1);
    check(find_nal(hvcc, 23, 33, 0) && find_nal(hvcc, 23, 34, 0),
          "hvcC holds the base layer SPS and PPS");
    check(sei && ((const uint8_t *)sei.bytes)[2] == 176,
          "hvcC holds the 3D reference displays SEI (type 176)");
    check(sps1 && pps1, "lhvC holds the second layer SPS and PPS");
    int dep = vps ? check_vps(vps, dim.width, dim.height, NO) : -1;
    check(vps != nil, "hvcC holds the VPS");
    if (!sps1) return;
    bits_t b = bits_open(sps1);
    check(u(&b, 4) == 0, "second layer SPS refers to VPS 0");
    uint32_t sub = u(&b, 3);
    if (dep == 1) {
        check(sub == 7, "dependent layer uses the short SPS form");
    } else {
        check(sub == 0, "independent layer uses the full SPS form");
        u(&b, 1);
        check_multiview_ptl(&b, "second layer SPS");
    }
    check(ue(&b) == 1, "second layer SPS id is 1");
}

/* SPS of an alpha file: full form, Main, 4:2:0, 8 bit, stated range, colour. */
static void check_alpha_sps(NSData *nal, int id, CMVideoDimensions dim,
                            BOOL full_range, const char *layer)
{
    char msg[128];
#define SPS_CHECK(ok, what) \
    (snprintf(msg, sizeof(msg), "%s SPS: %s", layer, what), check(ok, msg))
    bits_t b = bits_open(nal);
    SPS_CHECK(u(&b, 4) == 0, "refers to VPS 0");
    SPS_CHECK(u(&b, 3) == 0, "full form, one temporal layer");
    u(&b, 1);
    check_main_ptl(&b, layer);
    SPS_CHECK(ue(&b) == (uint32_t)id, "id");
    SPS_CHECK(ue(&b) == 1, "4:2:0");
    uint32_t w = ue(&b), h = ue(&b);
    if (u(&b, 1)) {
        uint32_t l = ue(&b), r = ue(&b), t = ue(&b), o = ue(&b);
        w -= 2 * (l + r); h -= 2 * (t + o);
    }
    SPS_CHECK(w == (uint32_t)dim.width && h == (uint32_t)dim.height, "size");
    SPS_CHECK(ue(&b) == 0 && ue(&b) == 0, "8 bit");
    ue(&b); u(&b, 1);
    for (int i = 0; i < 9; i++) ue(&b);  /* DPB, block sizes, depths */
    SPS_CHECK(u(&b, 1) == 0, "no scaling lists");
    u(&b, 2);
    SPS_CHECK(u(&b, 1) == 0, "no PCM");
    uint32_t sets = ue(&b), refs = 0;
    for (uint32_t s = 0; s < sets && !b.bad; s++) {
        if (s && u(&b, 1)) {             /* predicted from the previous set */
            uint32_t n = 0;
            u(&b, 1); ue(&b);
            for (uint32_t i = 0; i <= refs; i++)
                if (u(&b, 1) || u(&b, 1)) n++;
            refs = n;
        } else {
            refs = ue(&b); refs += ue(&b);
            for (uint32_t i = 0; i < refs && !b.bad; i++) { ue(&b); u(&b, 1); }
        }
    }
    SPS_CHECK(u(&b, 1) == 0, "no long-term references");
    u(&b, 2);
    SPS_CHECK(u(&b, 1) == 1, "VUI present");
    if (u(&b, 1) && u(&b, 8) == 255) u(&b, 32);
    if (u(&b, 1)) u(&b, 1);
    SPS_CHECK(u(&b, 1) == 1, "video signal type present");
    u(&b, 3);
    SPS_CHECK(u(&b, 1) == (full_range ? 1 : 0), full_range ? "full range" : "video range");
    SPS_CHECK(u(&b, 1) == 1, "colour description");
    SPS_CHECK(!b.bad, "readable");
#undef SPS_CHECK
}

static void check_alpha_config(NSDictionary *ext, CMVideoDimensions dim)
{
    NSDictionary *atoms = ext[(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms];
    NSData *hvcc = atoms[@"hvcC"];
    if (![hvcc isKindOfClass:NSData.class] || hvcc.length < 23) {
        check(NO, "hvcC present");
        return;
    }
    check_arrays(hvcc);
    check(!atoms[@"lhvC"], "alpha layer is not in lhvC");
    NSData *vps = find_nal(hvcc, 23, 32, 0), *sei = find_nal(hvcc, 23, 39, 0);
    NSData *sps0 = find_nal(hvcc, 23, 33, 0), *sps1 = find_nal(hvcc, 23, 33, 1);
    NSData *pps0 = find_nal(hvcc, 23, 34, 0), *pps1 = find_nal(hvcc, 23, 34, 1);
    check(vps && sps0 && sps1 && pps0 && pps1, "hvcC holds VPS and SPS, PPS of both layers");
    if (vps) check_vps(vps, dim.width, dim.height, YES);
    if (sps0) check_alpha_sps(sps0, 0, dim, NO, "colour layer");
    if (sps1) check_alpha_sps(sps1, 1, dim, YES, "alpha layer");
    for (int i = 0; i < 2; i++) {
        if (!(i ? pps1 : pps0)) continue;
        bits_t b = bits_open(i ? pps1 : pps0);
        check(ue(&b) == (uint32_t)i && ue(&b) == (uint32_t)i,
              i ? "alpha PPS id and SPS id are 1" : "colour PPS id and SPS id are 0");
    }
    /* hvcC states the same profile, flags and level as the VPS and base SPS. */
    if (vps && sps0) {
        bits_t v = bits_open(vps), s = bits_open(sps0);
        const uint8_t *vp = v.d.bytes, *sp = s.d.bytes, *h = hvcc.bytes;
        check(!memcmp(h + 1, vp + 4, 12) && !memcmp(h + 1, sp + 1, 12),
              "hvcC, VPS and SPS state the same profile and level");
    }
    /* alpha_channel_info: not cancelled, straight, 8 bit, transparent 0,
       opaque 255, no increment, no clipping. */
    static const uint8_t want[] = { 0x4E, 0x01, 165, 4, 0x00, 0x00, 0x7F, 0x90, 0x80 };
    check([sei isEqualToData:[NSData dataWithBytes:want length:sizeof(want)]],
          "hvcC holds the alpha channel SEI for straight alpha");
}

/* Source image as straight BGRA; the caller frees it. */
static uint8_t *load_bgra(NSString *path, size_t w, size_t h)
{
    CGImageSourceRef src = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    CGImageRef img = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
    if (src) CFRelease(src);
    if (!img || CGImageGetWidth(img) != w || CGImageGetHeight(img) != h) {
        if (img) CGImageRelease(img);
        return NULL;
    }
    uint8_t *px = calloc(w * h, 4);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, w, h, 8, w * 4, cs,
        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img);
    CGContextRelease(ctx); CGColorSpaceRelease(cs); CGImageRelease(img);
    for (size_t i = 0; i < w * h; i++) {
        int a = px[i * 4 + 3];
        if (a) for (int c = 0; c < 3; c++)
            px[i * 4 + (size_t)c] = (uint8_t)MIN(255, (px[i * 4 + (size_t)c] * 255 + a / 2) / a);
    }
    return px;
}

static void check_alpha_pixels(AVAsset *asset, AVAssetTrack *track, NSString *dir)
{
    NSMutableArray<NSString *> *images = nil;
    if (dir) {
        images = [NSMutableArray array];
        for (NSString *n in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil])
            if ([n.pathExtension.lowercaseString isEqual:@"png"])
                [images addObject:[dir stringByAppendingPathComponent:n]];
        [images sortUsingSelector:@selector(localizedStandardCompare:)];
    }
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:nil];
    AVAssetReaderTrackOutput *out = [AVAssetReaderTrackOutput
        assetReaderTrackOutputWithTrack:track
        outputSettings:@{ (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA) }];
    [reader addOutput:out];
    [reader startReading];
    int lo = 255, hi = 0;
    NSUInteger frames = 0;
    double alphaErr = 0, colourErr = 0, alphaN = 0, colourN = 0;
    CMSampleBufferRef sb;
    while ((sb = [out copyNextSampleBuffer])) {
        CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
        if (!pb) { CFRelease(sb); continue; }
        CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        size_t w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb);
        size_t bpr = CVPixelBufferGetBytesPerRow(pb);
        const uint8_t *px = CVPixelBufferGetBaseAddress(pb);
        uint8_t *want = frames < images.count ? load_bgra(images[frames], w, h) : NULL;
        for (size_t y = 0; y < h; y++) for (size_t x = 0; x < w; x++) {
            const uint8_t *q = px + y * bpr + x * 4;
            lo = MIN(lo, q[3]); hi = MAX(hi, q[3]);
            if (!want) continue;
            const uint8_t *e = want + (y * w + x) * 4;
            alphaErr += abs(q[3] - e[3]); alphaN++;
            if (e[3] < 250) continue;
            for (int c = 0; c < 3; c++) colourErr += abs(q[c] - e[c]);
            colourN += 3;
        }
        free(want);
        CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        CFRelease(sb);
        frames++;
    }
    check(reader.status == AVAssetReaderStatusCompleted && frames > 0,
          "every frame decodes to BGRA");
    check(lo < 16 && hi > 239, "decoded alpha goes from transparent to opaque");
    if (!dir) return;
    check(images.count == frames && alphaN > 0 && colourN > 0,
          "one decoded frame for each source image");
    alphaErr /= MAX(alphaN, 1); colourErr /= MAX(colourN, 1);
    printf("check_layers: mean error against the source: alpha %.2f, colour %.2f\n",
           alphaErr, colourErr);
    check(alphaErr < 4, "decoded alpha matches the source");
    check(colourErr < 6, "decoded colour matches the source");
}

static void check_alpha(AVAsset *asset, AVAssetTrack *track, const char *path, NSString *dir)
{
    CMFormatDescriptionRef fd =
        (__bridge CMFormatDescriptionRef)track.formatDescriptions.firstObject;
    NSDictionary *ext = (__bridge NSDictionary *)CMFormatDescriptionGetExtensions(fd);
    check(CMFormatDescriptionGetMediaSubType(fd) == 'hvc1', "sample entry is hvc1");
    check([ext[(id)kCMFormatDescriptionExtension_ContainsAlphaChannel] boolValue],
          "CoreMedia reports an alpha channel");
    check([ext[(id)kCMFormatDescriptionExtension_AlphaChannelMode]
              isEqual:(id)kCMFormatDescriptionAlphaChannelMode_StraightAlpha],
          "straight alpha");
    check([track hasMediaCharacteristic:AVMediaCharacteristicContainsAlphaChannel],
          "AVFoundation reports an alpha channel");
    check(ext[(id)kCMFormatDescriptionExtension_ColorPrimaries] &&
          ext[(id)kCMFormatDescriptionExtension_TransferFunction] &&
          ext[(id)kCMFormatDescriptionExtension_YCbCrMatrix], "colour description");
    NSData *head = [[NSFileHandle fileHandleForReadingAtPath:@(path)] readDataOfLength:64];
    const uint8_t *f = head.bytes;
    size_t len = head.length > 8 ? (size_t)(f[2] << 8 | f[3]) : 0;
    BOOL muxa = NO;
    for (size_t i = 16; i + 4 <= MIN(len, head.length); i += 4)
        if (!memcmp(f + i, "muxa", 4)) muxa = YES;
    check(muxa, "ftyp lists the muxa brand");
    check_alpha_config(ext, CMVideoFormatDescriptionGetDimensions(fd));
    check_alpha_pixels(asset, track, dir);
}

static void check_tags(CMFormatDescriptionRef fd)
{
    CFArrayRef arr = NULL;
    OSStatus st = CMVideoFormatDescriptionCopyTagCollectionArray(fd, &arr);
    check(st == noErr && arr && CFArrayGetCount(arr) == 2,
          "CoreMedia maps two layers to the eyes");
    if (st != noErr || !arr) return;
    const CMStereoViewComponents eye[2] = { kCMStereoView_LeftEye, kCMStereoView_RightEye };
    for (CFIndex i = 0; i < CFArrayGetCount(arr) && i < 2; i++) {
        CMTagCollectionRef c = CFArrayGetValueAtIndex(arr, i);
        check(CMTagCollectionContainsTag(c, CMTagMakeWithSInt64Value(
                  kCMTagCategory_VideoLayerID, i)) &&
              CMTagCollectionContainsTag(c, CMTagMakeWithFlagsValue(
                  kCMTagCategory_StereoView, eye[i])),
              i ? "layer 1 is the right eye" : "layer 0 is the left eye");
    }
    CFRelease(arr);
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        BOOL alpha = argc > 1 && !strcmp(argv[1], "alpha");
        BOOL stereo = argc > 1 && !strcmp(argv[1], "stereo");
        if (!(alpha && (argc == 3 || argc == 4)) && !(stereo && argc == 3)) {
            fprintf(stderr, "usage: check_layers stereo <file.mov>\n"
                            "       check_layers alpha  <file.mov> [source-image-dir]\n");
            return 2;
        }
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:
            [NSURL fileURLWithPath:@(argv[2])] options:nil];
        __block NSArray<AVAssetTrack *> *tracks = nil;
        __block BOOL multiview = NO;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [asset loadTracksWithMediaCharacteristic:AVMediaCharacteristicContainsStereoMultiviewVideo
                               completionHandler:^(NSArray<AVAssetTrack *> *t, NSError *e) {
            (void)e; multiview = t.count == 1; dispatch_semaphore_signal(sem);
        }];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        [asset loadTracksWithMediaType:AVMediaTypeVideo
                     completionHandler:^(NSArray<AVAssetTrack *> *t, NSError *e) {
            (void)e; tracks = t; dispatch_semaphore_signal(sem);
        }];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        if (tracks.count != 1) { check(NO, "one video track"); return 1; }
        if (alpha) {
            check_alpha(asset, tracks[0], argv[2], argc == 4 ? @(argv[3]) : nil);
            if (!failures) printf("check_layers: %s passes\n", argv[2]);
            return failures ? 1 : 0;
        }
        check(multiview, "AVFoundation reports stereo multiview video");
        CMFormatDescriptionRef fd =
            (__bridge CMFormatDescriptionRef)tracks[0].formatDescriptions.firstObject;
        NSDictionary *ext = (__bridge NSDictionary *)CMFormatDescriptionGetExtensions(fd);
        check([ext[(id)kCMFormatDescriptionExtension_HasLeftStereoEyeView] boolValue] &&
              [ext[(id)kCMFormatDescriptionExtension_HasRightStereoEyeView] boolValue],
              "both eyes declared");
        check([ext[(id)kCMFormatDescriptionExtension_StereoCameraBaseline] intValue] > 0,
              "camera baseline");
        check(ext[(id)kCMFormatDescriptionExtension_HorizontalDisparityAdjustment] != nil,
              "disparity adjustment");
        check([ext[(id)kCMFormatDescriptionExtension_HorizontalFieldOfView] intValue] > 0,
              "horizontal field of view");
        check([ext[(id)kCMFormatDescriptionExtension_ProjectionKind]
                  isEqual:(id)kCMFormatDescriptionProjectionKind_Rectilinear],
              "rectilinear projection");
        check(ext[(id)kCMFormatDescriptionExtension_ColorPrimaries] &&
              ext[(id)kCMFormatDescriptionExtension_TransferFunction] &&
              ext[(id)kCMFormatDescriptionExtension_YCbCrMatrix], "colour description");
        check_tags(fd);
        check_config(ext, CMVideoFormatDescriptionGetDimensions(fd));
        if (!failures) printf("check_layers: %s passes\n", argv[2]);
        return failures ? 1 : 0;
    }
}
