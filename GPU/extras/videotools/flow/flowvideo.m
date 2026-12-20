/* flowvideo.m — video in, interpolated video out at 2x or an absolute
 * fps (24 -> 60), GPU flow/interpolation and VideoToolbox HEVC encode.
 * uso: flowvideo in.mov out.mov [--fps 2x|60] [--preset medium|fast] */
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>
#include "flowmetal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <math.h>

static double now_s(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

static int copy_bgra(CVPixelBufferRef src, CVPixelBufferRef dst)
{
    if (CVPixelBufferGetPixelFormatType(src) != kCVPixelFormatType_32BGRA ||
        CVPixelBufferGetPixelFormatType(dst) != kCVPixelFormatType_32BGRA) return -1;
    size_t w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src);
    if (CVPixelBufferGetWidth(dst) != w || CVPixelBufferGetHeight(dst) != h) return -1;
    CVPixelBufferLockBaseAddress(src, 1);
    CVPixelBufferLockBaseAddress(dst, 0);
    uint8_t *db = CVPixelBufferGetBaseAddress(dst);
    const uint8_t *sb = CVPixelBufferGetBaseAddress(src);
    size_t ds = CVPixelBufferGetBytesPerRow(dst), ss = CVPixelBufferGetBytesPerRow(src);
    if (!sb || !db) { CVPixelBufferUnlockBaseAddress(dst, 0); CVPixelBufferUnlockBaseAddress(src, 1); return -1; }
    for (size_t y = 0; y < h; y++) memcpy(db + y * ds, sb + y * ss, w * 4);
    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, 1);
    return 0;
}

static CVPixelBufferRef make_out_pb(AVAssetWriterInputPixelBufferAdaptor *adaptor, int w, int h)
{
    CVPixelBufferRef pb = NULL;
    CVPixelBufferPoolRef pool = adaptor.pixelBufferPool;
    if (pool) {
        if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess && pb) return pb;
    }
    if (ofm_create_pb(w, h, &pb) != 0) return NULL;
    return pb;
}

static int append_pb(AVAssetWriterInput *input, AVAssetWriterInputPixelBufferAdaptor *adaptor,
                     CVPixelBufferRef pb, int k, double outFps)
{
    while (!input.readyForMoreMediaData) usleep(1000);
    CMTime t = CMTimeMake((int64_t)llround(k * 60000.0 / outFps), 60000);
    return [adaptor appendPixelBuffer:pb withPresentationTime:t] ? 0 : -1;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "uso: flowvideo in.mov out.mov [--fps 2x|60] [--preset medium|fast]\n");
            return 2;
        }
        NSString *inPath = [NSString stringWithUTF8String:argv[1]];
        NSString *outPath = [NSString stringWithUTF8String:argv[2]];
        NSString *fpsArg = @"2x";
        const char *preset = "medium";
        for (int i = 3; i < argc; i++) {
            if (!strcmp(argv[i], "--fps") && i + 1 < argc) fpsArg = [NSString stringWithUTF8String:argv[++i]];
            else if (!strcmp(argv[i], "--preset") && i + 1 < argc) preset = argv[++i];
        }
        [[NSFileManager defaultManager] removeItemAtPath:outPath error:nil];
        NSURL *inURL = [NSURL fileURLWithPath:inPath];
        NSURL *outURL = [NSURL fileURLWithPath:outPath];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:inURL options:nil];
        NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
        if (tracks.count == 0) { fprintf(stderr, "sin pista de video\n"); return 1; }
        AVAssetTrack *vtrack = tracks[0];
        CGSize sz = vtrack.naturalSize;
        int w = (int)sz.width, h = (int)sz.height;
        float srcFps = vtrack.nominalFrameRate > 0 ? vtrack.nominalFrameRate : 24.0f;
        double outFps;
        NSString *fpsLow = fpsArg.lowercaseString;
        if ([fpsLow hasSuffix:@"x"]) {
            outFps = srcFps * [[fpsLow substringToIndex:fpsLow.length - 1] doubleValue];
        } else {
            outFps = [fpsLow doubleValue];
        }
        if (outFps <= 0) { fprintf(stderr, "fps invalido\n"); return 1; }
        double ratio = outFps / srcFps;

        NSError *err = nil;
        AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
        if (!reader) { fprintf(stderr, "reader: %s\n", err.localizedDescription.UTF8String); return 1; }
        AVAssetReaderTrackOutput *rout = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:vtrack
            outputSettings:@{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) }];
        rout.alwaysCopiesSampleData = NO;
        [reader addOutput:rout];
        if (![reader startReading]) { fprintf(stderr, "startReading: %s\n", reader.error.localizedDescription.UTF8String); return 1; }

        NSDictionary *comp = @{
            AVVideoAverageBitRateKey: @(12000000),
            AVVideoExpectedSourceFrameRateKey: @(outFps),
            AVVideoMaxKeyFrameIntervalKey: @((int)llround(outFps * 2.0)),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
        };
        (void)comp;
        NSDictionary *settings = @{
            AVVideoCodecKey: AVVideoCodecTypeHEVC,
            AVVideoWidthKey: @(w),
            AVVideoHeightKey: @(h),
            AVVideoCompressionPropertiesKey: @{
                AVVideoAverageBitRateKey: @(12000000),
                AVVideoExpectedSourceFrameRateKey: @(outFps),
                AVVideoMaxKeyFrameIntervalKey: @((int)llround(outFps * 2.0))
            }
        };
        AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:outURL fileType:AVFileTypeQuickTimeMovie error:&err];
        if (!writer) { fprintf(stderr, "writer: %s\n", err.localizedDescription.UTF8String); return 1; }
        AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
        input.expectsMediaDataInRealTime = NO;
        NSDictionary *pba = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey: @(w),
            (id)kCVPixelBufferHeightKey: @(h),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
        };
        AVAssetWriterInputPixelBufferAdaptor *adaptor =
            [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                sourcePixelBufferAttributes:pba];
        [writer addInput:input];
        if (![writer startWriting]) { fprintf(stderr, "startWriting: %s\n", writer.error.localizedDescription.UTF8String); return 1; }
        [writer startSessionAtSourceTime:kCMTimeZero];

        ofm_ctx *flow = ofm_create(preset);
        if (!flow) { fprintf(stderr, "ofm_create fallo\n"); return 1; }
        CVPixelBufferRef prev = NULL;
        int inFrames = 0, outFrames = 0;
        double t0 = now_s();
        double flowMs = 0, interpMs = 0;
        BOOL failed = NO;
        while (reader.status == AVAssetReaderStatusReading) {
            CMSampleBufferRef sb = [rout copyNextSampleBuffer];
            if (!sb) break;
            CVImageBufferRef img = CMSampleBufferGetImageBuffer(sb);
            if (!img) { CFRelease(sb); continue; }
            CVPixelBufferRef cur = (CVPixelBufferRef)CFRetain(img);
            int i = inFrames;
            if (i == 0) {
                CVPixelBufferRef op = make_out_pb(adaptor, w, h);
                if (!op || copy_bgra(cur, op) || append_pb(input, adaptor, op, 0, outFps)) { failed = YES; }
                if (op) CVPixelBufferRelease(op);
                if (failed) { CVPixelBufferRelease(cur); CFRelease(sb); break; }
            } else {
                int k_start = (int)floor((i - 1) * ratio + 1e-9) + 1;
                int k_end = (int)ceil(i * ratio - 1e-9) - 1;
                if (k_start <= k_end) {
                    double f0 = now_s();
                    if (ofm_flow(flow, prev, cur) != 0) {
                        char eb[256]; ofm_error(flow, eb, sizeof eb);
                        fprintf(stderr, "ofm_flow: %s\n", eb); failed = YES;
                    }
                    flowMs += (now_s() - f0) * 1000.0;
                    for (int k = k_start; k <= k_end && !failed; k++) {
                        double phase = k / ratio - (i - 1);
                        if (phase <= 0.0) phase = 1e-6;
                        if (phase >= 1.0) phase = 0.999999;
                        CVPixelBufferRef op = make_out_pb(adaptor, w, h);
                        double f1 = now_s();
                        int rc = op ? ofm_interp(flow, prev, cur, (float)phase, op) : -1;
                        interpMs += (now_s() - f1) * 1000.0;
                        if (rc != 0) {
                            char eb[256]; ofm_error(flow, eb, sizeof eb);
                            fprintf(stderr, "ofm_interp: %s\n", eb); failed = YES;
                        } else if (append_pb(input, adaptor, op, k, outFps)) {
                            fprintf(stderr, "append interp failed\n"); failed = YES;
                        } else outFrames++;
                        if (op) CVPixelBufferRelease(op);
                    }
                }
                /* exact original frame at the input timestamp when ratio*i is integral */
                double km = i * ratio;
                if (!failed && fabs(km - round(km)) < 1e-6) {
                    int k = (int)llround(km);
                    /* skip if already produced by phase loop (phase==0) */
                    CVPixelBufferRef op = make_out_pb(adaptor, w, h);
                    if (!op || copy_bgra(cur, op) || append_pb(input, adaptor, op, k, outFps)) {
                        fprintf(stderr, "append original failed\n"); failed = YES;
                    } else outFrames++;
                    if (op) CVPixelBufferRelease(op);
                }
                if (prev) CVPixelBufferRelease(prev);
            }
            prev = cur;
            inFrames++;
            CFRelease(sb);
            if (failed) break;
        }
        if (prev) CVPixelBufferRelease(prev);
        [input markAsFinished];
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(sem); }];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        double elapsed = now_s() - t0;
        if (writer.status != AVAssetWriterStatusCompleted) {
            fprintf(stderr, "writer status %ld: %s\n", (long)writer.status,
                    writer.error.localizedDescription.UTF8String ?: "error");
            failed = YES;
        }
        printf("flowvideo: %s -> %s | src %.3f fps, out %.3f fps (%.2fx), preset=%s\n",
               inPath.lastPathComponent.UTF8String, outPath.lastPathComponent.UTF8String,
               srcFps, outFps, ratio, preset);
        printf("  frames in=%d out=%d | wall %.3f s | end-to-end %.2f fps | %.2fx realtime | flow %.1f ms, interp %.1f ms\n",
               inFrames, outFrames, elapsed, outFrames / elapsed,
               (outFrames / outFps) / elapsed, flowMs, interpMs);
        ofm_destroy(flow);
        return failed ? 1 : 0;
    }
}
