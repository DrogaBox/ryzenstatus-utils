// Probes public VideoToolbox support that decides which video features can be
// built without touching Apple's drivers.
// Build: clang -O2 -fobjc-arc -framework Foundation -framework VideoToolbox \
//   -framework CoreMedia -framework CoreVideo -framework Metal vtprobe.m -o vtprobe
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTFrameProcessor.h>
#import <VideoToolbox/VTMotionEstimationSession.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#include <stdio.h>

static int g_frames = 0, g_bytes = 0;
static void cb(void *ref, void *src, OSStatus st, VTEncodeInfoFlags flags,
               CMSampleBufferRef sbuf) {
    (void)ref; (void)src; (void)flags;
    if (st != noErr || !sbuf) return;
    g_frames++;
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sbuf);
    if (bb) g_bytes += (int)CMBlockBufferGetDataLength(bb);
}

static void test_encoder_list(void) {
    CFArrayRef list = NULL;
    OSStatus st = VTCopyVideoEncoderList(NULL, &list);
    printf("encoder list status=%d count=%ld\n", (int)st, list ? (long)CFArrayGetCount(list) : 0L);
    if (list) {
        for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
            CFDictionaryRef d = CFArrayGetValueAtIndex(list, i);
            CFStringRef id = CFDictionaryGetValue(d, kVTVideoEncoderList_EncoderID);
            CFStringRef name = CFDictionaryGetValue(d, kVTVideoEncoderList_DisplayName);
            CFNumberRef ct = CFDictionaryGetValue(d, kVTVideoEncoderList_CodecType);
            int codec = 0;
            if (ct) CFNumberGetValue(ct, kCFNumberIntType, &codec);
            char ids[256] = "", names[256] = "";
            if (id) CFStringGetCString(id, ids, sizeof(ids), kCFStringEncodingUTF8);
            if (name) CFStringGetCString(name, names, sizeof(names), kCFStringEncodingUTF8);
            if (codec == kCMVideoCodecType_HEVC || strstr(ids, "hevc") || strstr(ids, "Hevc") ||
                strstr(ids, "alpha") || strstr(ids, "Alpha") || codec == kCMVideoCodecType_AV1)
                printf("  encoder codec=%4s id=%s name=%s\n", (char *)&codec, ids, names);
        }
        CFRelease(list);
    }
    CFStringRef eid = NULL;
    CFDictionaryRef props = NULL;
    st = VTCopySupportedPropertyDictionaryForEncoder(640, 360, kCMVideoCodecType_HEVC, NULL, &eid, &props);
    printf("HEVC 640x360 property dict status=%d id=%s\n", (int)st,
           eid ? [(__bridge NSString *)eid UTF8String] : "(null)");
    if (props) {
        CFStringRef keys[] = {
            kVTCompressionPropertyKey_PreserveAlphaChannel,
            kVTCompressionPropertyKey_AlphaChannelMode,
            kVTCompressionPropertyKey_MVHEVCVideoLayerIDs,
            kVTCompressionPropertyKey_MVHEVCViewIDs,
            kVTCompressionPropertyKey_MVHEVCLeftAndRightViewIDs,
            kVTCompressionPropertyKey_HeroEye,
            kVTCompressionPropertyKey_HasLeftStereoEyeView,
        };
        for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++)
            printf("  supports %s: %s\n", [(__bridge NSString *)keys[i] UTF8String],
                   CFDictionaryContainsKey(props, keys[i]) ? "yes" : "no");
        CFRelease(props);
    }
    if (eid) CFRelease(eid);
}

static void test_caps(void) {
    printf("hw decode: HEVC=%d AV1=%d VP9=%d\n",
           VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC),
           VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1),
           VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9));
    printf("MV-HEVC stereo decode supported=%d encode supported=%d\n",
           VTIsStereoMVHEVCDecodeSupported(), VTIsStereoMVHEVCEncodeSupported());
}

static void test_alpha_encode(void) {
    const int W = 320, H = 240;
    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(kCFAllocatorDefault, W, H, kCVPixelFormatType_32BGRA, NULL, &pb);
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *base = CVPixelBufferGetBaseAddress(pb);
    size_t stride = CVPixelBufferGetBytesPerRow(pb);
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++) {
            uint8_t *p = base + y * stride + x * 4;
            p[0] = (uint8_t)(x * 255 / W); p[1] = (uint8_t)(y * 255 / H);
            p[2] = 128; p[3] = (uint8_t)((x + y) * 255 / (W + H));
        }
    CVPixelBufferUnlockBaseAddress(pb, 0);

    VTCompressionSessionRef s = NULL;
    g_frames = g_bytes = 0;
    OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault, W, H,
        kCMVideoCodecType_HEVC, NULL, NULL, NULL, cb, NULL, &s);
    printf("alpha encode session create status=%d (0 ok, -12908 unsupported)\n", (int)st);
    if (st == noErr && s) {
        CFStringRef eid = NULL;
        if (VTSessionCopyProperty(s, kVTCompressionPropertyKey_EncoderID, kCFAllocatorDefault, &eid) == noErr && eid) {
            printf("  session encoder=%s\n", [(__bridge NSString *)eid UTF8String]);
            CFRelease(eid);
        }
        st = VTSessionSetProperty(s, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
        printf("  set RealTime=%d\n", (int)st);
        st = VTSessionSetProperty(s, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
        printf("  set AllowFrameReordering=%d\n", (int)st);
        st = VTSessionSetProperty(s, kVTCompressionPropertyKey_PreserveAlphaChannel, kCFBooleanTrue);
        printf("  set PreserveAlphaChannel=%d\n", (int)st);
        st = VTSessionSetProperty(s, kVTCompressionPropertyKey_AlphaChannelMode,
                                  kVTAlphaChannelMode_StraightAlpha);
        printf("  set AlphaChannelMode=Straight=%d\n", (int)st);
        st = VTSessionSetProperty(s, kVTCompressionPropertyKey_MVHEVCVideoLayerIDs,
                                  (__bridge CFArrayRef)@[@0, @1]);
        printf("  set MVHEVCVideoLayerIDs (plain session)=%d\n", (int)st);
        VTCompressionSessionPrepareToEncodeFrames(s);
        for (int i = 0; i < 3; i++) {
            CMTime pts = CMTimeMake(i, 30);
            st = VTCompressionSessionEncodeFrame(s, pb, pts, CMTimeMake(1, 30), NULL, NULL, NULL);
            if (st != noErr) { printf("  encode frame %d status=%d\n", i, (int)st); break; }
        }
        VTCompressionSessionCompleteFrames(s, kCMTimeInvalid);
        printf("  alpha encode frames=%d bytes=%d\n", g_frames, g_bytes);
        VTCompressionSessionInvalidate(s);
        CFRelease(s);
    }

    /* Apple exposes a separate muxed-alpha encoder; try it by ID. */
    CFStringRef alphaID = CFSTR("com.apple.videotoolbox.videoencoder.hevc-with-alpha:com.apple.videotoolbox.videoencoder.hevc.gva");
    NSDictionary *spec = @{(__bridge NSString *)kVTVideoEncoderSpecification_EncoderID: (__bridge NSString *)alphaID};
    VTCompressionSessionRef as = NULL;
    g_frames = g_bytes = 0;
    OSStatus ast = VTCompressionSessionCreate(kCFAllocatorDefault, W, H,
        kCMVideoCodecType_HEVC, (__bridge CFDictionaryRef)spec, NULL, NULL, cb, NULL, &as);
    printf("alpha encoder (%s) create status=%d\n", [@"hevc-with-alpha:hevc.gva" UTF8String], (int)ast);
    if (ast == noErr && as) {
        CFStringRef eid = NULL;
        if (VTSessionCopyProperty(as, kVTCompressionPropertyKey_EncoderID, kCFAllocatorDefault, &eid) == noErr && eid) {
            printf("  alpha session encoder=%s\n", [(__bridge NSString *)eid UTF8String]);
            CFRelease(eid);
        }
        printf("  alpha set RealTime=%d\n", (int)VTSessionSetProperty(as, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue));
        printf("  alpha set PreserveAlphaChannel=%d\n", (int)VTSessionSetProperty(as, kVTCompressionPropertyKey_PreserveAlphaChannel, kCFBooleanTrue));
        printf("  alpha set AlphaChannelMode=Straight=%d\n", (int)VTSessionSetProperty(as, kVTCompressionPropertyKey_AlphaChannelMode, kVTAlphaChannelMode_StraightAlpha));
        VTCompressionSessionPrepareToEncodeFrames(as);
        for (int i = 0; i < 3; i++) {
            ast = VTCompressionSessionEncodeFrame(as, pb, CMTimeMake(i, 30), CMTimeMake(1, 30), NULL, NULL, NULL);
            if (ast != noErr) { printf("  alpha encode frame %d status=%d\n", i, (int)ast); break; }
        }
        VTCompressionSessionCompleteFrames(as, kCMTimeInvalid);
        printf("  alpha encoder frames=%d bytes=%d\n", g_frames, g_bytes);
        VTCompressionSessionInvalidate(as);
        CFRelease(as);
    }
    CFStringRef swID = CFSTR("com.apple.videotoolbox.videoencoder.hevc-with-alpha:com.apple.videotoolbox.videoencoder.hevc.vcp");
    NSDictionary *swSpec = @{(__bridge NSString *)kVTVideoEncoderSpecification_EncoderID: (__bridge NSString *)swID};
    as = NULL; g_frames = g_bytes = 0;
    ast = VTCompressionSessionCreate(kCFAllocatorDefault, W, H,
        kCMVideoCodecType_HEVC, (__bridge CFDictionaryRef)swSpec, NULL, NULL, cb, NULL, &as);
    printf("alpha software encoder create status=%d\n", (int)ast);
    if (ast == noErr && as) {
        printf("  sw alpha set PreserveAlphaChannel=%d\n", (int)VTSessionSetProperty(as, kVTCompressionPropertyKey_PreserveAlphaChannel, kCFBooleanTrue));
        VTCompressionSessionPrepareToEncodeFrames(as);
        for (int i = 0; i < 3; i++) {
            ast = VTCompressionSessionEncodeFrame(as, pb, CMTimeMake(i, 30), CMTimeMake(1, 30), NULL, NULL, NULL);
            if (ast != noErr) { printf("  sw alpha encode frame %d status=%d\n", i, (int)ast); break; }
        }
        VTCompressionSessionCompleteFrames(as, kCMTimeInvalid);
        printf("  sw alpha encoder frames=%d bytes=%d\n", g_frames, g_bytes);
        VTCompressionSessionInvalidate(as);
        CFRelease(as);
    }
    CVPixelBufferRelease(pb);
}

static void test_frame_processor(void) {
    printf("VTFrameProcessor classes: FRC=%d OpticalFlow=%d SuperRes=%d TemporalNoise=%d LowLatencyFI=%d\n",
           [VTFrameRateConversionConfiguration isSupported],
           [VTOpticalFlowConfiguration isSupported],
           [VTSuperResolutionScalerConfiguration isSupported],
           [VTTemporalNoiseFilterConfiguration isSupported],
           [VTLowLatencyFrameInterpolationConfiguration isSupported]);
    NSError *err = nil;
    VTFrameProcessor *fp = [[VTFrameProcessor alloc] init];
    VTFrameRateConversionConfiguration *cfg =
        [[VTFrameRateConversionConfiguration alloc] initWithFrameWidth:640 frameHeight:360
                                                  usePrecomputedFlow:NO
                                               qualityPrioritization:VTFrameRateConversionConfigurationQualityPrioritizationNormal
                                                            revision:VTFrameRateConversionConfigurationRevision1];
    printf("FRC config=%s\n", cfg ? "created" : "nil");
    BOOL ok = cfg ? [fp startSessionWithConfiguration:cfg error:&err] : NO;
    printf("FRC startSession=%d error=%s\n", ok,
           err ? [err.localizedDescription UTF8String] : "(none)");
    if (ok) [fp endSession];

    err = nil;
    VTOpticalFlowConfiguration *ofc =
        [[VTOpticalFlowConfiguration alloc] initWithFrameWidth:640 frameHeight:360
                                          qualityPrioritization:VTOpticalFlowConfigurationQualityPrioritizationNormal
                                                       revision:VTOpticalFlowConfigurationRevision1];
    ok = ofc ? [fp startSessionWithConfiguration:ofc error:&err] : NO;
    printf("OpticalFlow startSession=%d config=%s error=%s\n", ok,
           ofc ? "created" : "nil", err ? [err.localizedDescription UTF8String] : "(none)");
    if (ok) [fp endSession];

    err = nil;
    VTSuperResolutionScalerConfiguration *src =
        [[VTSuperResolutionScalerConfiguration alloc] initWithFrameWidth:640 frameHeight:360 scaleFactor:2
            inputType:VTSuperResolutionScalerConfigurationInputTypeVideo
            usePrecomputedFlow:NO
            qualityPrioritization:VTSuperResolutionScalerConfigurationQualityPrioritizationNormal
            revision:VTSuperResolutionScalerConfigurationRevision1];
    ok = src ? [fp startSessionWithConfiguration:src error:&err] : NO;
    printf("SuperResolution startSession=%d config=%s error=%s\n", ok,
           src ? "created" : "nil", err ? [err.localizedDescription UTF8String] : "(none)");
    if (ok) [fp endSession];

    err = nil;
    VTTemporalNoiseFilterConfiguration *tn =
        [[VTTemporalNoiseFilterConfiguration alloc] initWithFrameWidth:640 frameHeight:360
                                                     sourcePixelFormat:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange];
    ok = tn ? [fp startSessionWithConfiguration:tn error:&err] : NO;
    printf("TemporalNoise startSession=%d config=%s error=%s\n", ok,
           tn ? "created" : "nil", err ? [err.localizedDescription UTF8String] : "(none)");
    if (ok) [fp endSession];

    VTMotionEstimationSessionRef ms = NULL;
    OSStatus st = VTMotionEstimationSessionCreate(kCFAllocatorDefault, NULL, 640, 360, &ms);
    printf("VTMotionEstimationSessionCreate status=%d (0 ok, -19350 not supported)\n", (int)st);
    if (ms) CFRelease(ms);
}

int main(void) {
    @autoreleasepool {
        test_encoder_list();
        test_caps();
        test_alpha_encode();
        test_frame_processor();
    }
    return 0;
}
