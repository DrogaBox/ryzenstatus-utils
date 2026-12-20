/* vtflow.h — la interfaz C que usaría el plug-in de macOS contra la API
 * VTFrameProcessor (macOS 15.4+/26; ver INFORME.md trabajo C por las
 * citas de la documentación pública de Apple). El plug-in recibe
 * CVPixelBuffers IOSurface-backed (420f/420v según la configuración),
 * flujo bidireccional como dos buffers float16 de un canal por
 * componente (u=dx, v=dy, "forward flow" = del frame actual al
 * siguiente, "backward" = al anterior; VTFrameProcessorOpticalFlow
 * envuelve un CVPixelBuffer por dirección), e interpola en fases
 * float 0..1 como VTFrameRateConversionParameters.interpolationPhase. */
#ifndef VTFLOW_H
#define VTFLOW_H
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
/* un frame: tres planos intercalados o planares + dimensiones (bytes por línea) */
typedef struct { const uint8_t *y, *u, *v; int ystride, cstride, w, h; } vt_pic;
/* flujo denso en float16 (half) dos canales, mismo tamaño que el frame */
typedef struct { const uint8_t *data; int stride; int ch; } vt_flow16;
/* fase de interpolación: 0 = frame actual, 1 = frame siguiente (QVT:
 * interpolationPhase [Float] entre 0 y 1) */
int vtflow_interpolate(const vt_pic *cur, const vt_pic *next,
                       const vt_flow16 *forward, const vt_flow16 *backward,
                       double phase, vt_pic *dst);
/* flujo (para pedirlo aparte de interpolar, como VTOpticalFlowParameters) */
int vtflow_flow(const vt_pic *cur, const vt_pic *next,
                vt_flow16 *forward_out, vt_flow16 *backward_out);
#ifdef __cplusplus
}
#endif
#endif
