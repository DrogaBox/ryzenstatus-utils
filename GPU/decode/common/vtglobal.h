// IOSurfaces that other processes can look up by ID, when the client asks for
// them.
//
// Firefox hands each decoded frame to its GPU process by IOSurface ID, and that
// process opens it with IOSurfaceLookup, which only finds surfaces made with
// kIOSurfaceIsGlobal. Firefox asks for that flag in the destination attributes
// of its decompression session. Our decoders fill buffers from pools of their
// own, so they must carry the flag over: without it Firefox plays the sound and
// shows a black picture. Safari and Chrome pass surfaces by Mach port and never
// ask for it, so their surfaces stay private.
#pragma once
#include <CoreFoundation/CoreFoundation.h>
#include <CoreVideo/CoreVideo.h>
#include <stdbool.h>

// kIOSurfaceIsGlobal's value. The constant is deprecated, and naming it would
// pull in IOSurface's headers and framework for one string.
#define VCN_IOSURFACE_IS_GLOBAL CFSTR("IOSurfaceIsGlobal")

// Whether pixel buffer attributes (a client's destination attributes) ask for
// global IOSurfaces.
static inline bool vcn_attrs_want_global(CFDictionaryRef attrs) {
  if (!attrs || CFGetTypeID(attrs) != CFDictionaryGetTypeID()) return false;
  CFTypeRef io =
      CFDictionaryGetValue(attrs, kCVPixelBufferIOSurfacePropertiesKey);
  if (!io || CFGetTypeID(io) != CFDictionaryGetTypeID()) return false;
  CFTypeRef g =
      CFDictionaryGetValue((CFDictionaryRef)io, VCN_IOSURFACE_IS_GLOBAL);
  if (!g) return false;
  if (CFGetTypeID(g) == CFBooleanGetTypeID())
    return CFBooleanGetValue((CFBooleanRef)g);
  if (CFGetTypeID(g) == CFNumberGetTypeID()) {
    int v = 0;
    return CFNumberGetValue((CFNumberRef)g, kCFNumberIntType, &v) && v != 0;
  }
  return false;
}

// A copy of attrs whose IOSurface properties also hold IsGlobal = true, or NULL
// when out of memory. Everything else in attrs (the layout checked on the VCN)
// is kept as it is.
static inline CFDictionaryRef vcn_copy_attrs_global(CFDictionaryRef attrs) {
  CFMutableDictionaryRef a = CFDictionaryCreateMutableCopy(NULL, 0, attrs);
  if (!a) return NULL;
  CFTypeRef old = CFDictionaryGetValue(a, kCVPixelBufferIOSurfacePropertiesKey);
  CFMutableDictionaryRef io =
      old && CFGetTypeID(old) == CFDictionaryGetTypeID()
          ? CFDictionaryCreateMutableCopy(NULL, 0, (CFDictionaryRef)old)
          : CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                      &kCFTypeDictionaryValueCallBacks);
  if (!io) {
    CFRelease(a);
    return NULL;
  }
  CFDictionarySetValue(io, VCN_IOSURFACE_IS_GLOBAL, kCFBooleanTrue);
  CFDictionarySetValue(a, kCVPixelBufferIOSurfacePropertiesKey, io);
  CFRelease(io);
  return a;
}
