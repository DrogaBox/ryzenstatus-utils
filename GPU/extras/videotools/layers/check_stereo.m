/*
 * check_stereo.m - check a stereo MOV the way a reader does.
 *
 *   check_stereo <file.mov>
 *
 * Asks AVFoundation and CoreMedia whether the track is stereo MV-HEVC and
 * which layer belongs to which eye, checks the spatial metadata, and walks the
 * VPS extension bit by bit (H.265 F.7.3.2.1.1) to its last bit. Needs no
 * stereo decoder. Exit code 0 when every check passes.
 */
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>

static int failures;
static void check(BOOL ok, const char *what)
{
    if (!ok) { fprintf(stderr, "check_stereo: FAIL: %s\n", what); failures++; }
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
        fprintf(stderr, "check_stereo: FAIL: %s: profile %u compat %08x "
                "flags %04x is not Multiview Main\n", where, idc, compat, flags);
        failures++;
    }
}

/* Returns direct_dependency_flag[1][0], or -1. */
static int check_vps(NSData *nal, int width, int height)
{
    bits_t b = bits_open(nal);
    uint32_t compat, flags;
    u(&b, 6);
    check(u(&b, 6) == 1, "VPS declares two layers");
    check(u(&b, 3) == 0, "VPS has one temporal sub-layer");
    u(&b, 17);
    check(ptl(&b, &compat, &flags) == 1, "VPS general profile is Main");
    u(&b, 1); ue(&b); ue(&b); ue(&b);
    check(u(&b, 6) == 1, "vps_max_layer_id is 1");
    check(ue(&b) == 1, "VPS has two layer sets");
    check(u(&b, 2) == 3, "second layer set holds both layers");
    check(u(&b, 1) == 0, "VPS timing info absent");
    if (u(&b, 1) != 1) { check(NO, "VPS extension present"); return -1; }
    while (b.pos % 8) u(&b, 1);
    u(&b, 8);
    check(u(&b, 1) == 0, "splitting_flag is 0");
    check(u(&b, 16) == 0x4000, "the only scalability type is multiview");
    int len = (int)u(&b, 3) + 1;
    if (u(&b, 1)) check(u(&b, 6) == 1, "layer_id_in_nuh[1] is 1");
    check(u(&b, len) == 1, "second layer has view order index 1");
    int vlen = (int)u(&b, 4);
    check(vlen > 0 && u(&b, vlen) == 0 && u(&b, vlen) == 1, "view ids are 0 and 1");
    int dep = (int)u(&b, 1);
    if (!dep) check(ue(&b) == 0, "num_add_layer_sets is 0");
    check(u(&b, 2) == 0, "no sub-layer or temporal-id info");
    u(&b, 1);
    check(ue(&b) == 2, "three profile_tier_level structures");
    check(u(&b, 1) == 1, "second layer states its profile");
    check_multiview_ptl(&b, "VPS");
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
    if (!dep) check(u(&b, 1) == 0, "second layer IDR slices carry the POC");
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

static void check_config(NSDictionary *ext, CMVideoDimensions dim)
{
    NSDictionary *atoms = ext[(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms];
    NSData *hvcc = atoms[@"hvcC"], *lhvc = atoms[@"lhvC"];
    if (![hvcc isKindOfClass:NSData.class] || ![lhvc isKindOfClass:NSData.class]) {
        check(NO, "hvcC and lhvC present");
        return;
    }
    NSData *vps = find_nal(hvcc, 23, 32, 0), *sei = find_nal(hvcc, 23, 39, 0);
    NSData *sps1 = find_nal(lhvc, 6, 33, 1), *pps1 = find_nal(lhvc, 6, 34, 1);
    check(find_nal(hvcc, 23, 33, 0) && find_nal(hvcc, 23, 34, 0),
          "hvcC holds the base layer SPS and PPS");
    check(sei && ((const uint8_t *)sei.bytes)[2] == 176,
          "hvcC holds the 3D reference displays SEI (type 176)");
    check(sps1 && pps1, "lhvC holds the second layer SPS and PPS");
    int dep = vps ? check_vps(vps, dim.width, dim.height) : -1;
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
        if (argc != 2) { fprintf(stderr, "usage: check_stereo <file.mov>\n"); return 2; }
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:
            [NSURL fileURLWithPath:@(argv[1])] options:nil];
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
        if (!failures) printf("check_stereo: %s passes\n", argv[1]);
        return failures ? 1 : 0;
    }
}
