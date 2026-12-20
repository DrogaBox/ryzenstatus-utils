/* vtflow.h — interfaz C del plug-in macOS contra VTFrameProcessor
 * (trabajo 4, revisado contra la documentación pública de Apple;
 * lo marcado SUPUESTO no aparece en los docs públicos).
 *
 * Documentación relevada (developer.apple.com, consultada
 * 2026-12; URLs citadas en INFORME.md trabajo 4):
 *  - VTFrameProcessor / VTFrameProcessorSession (macOS 15.4+):
 *    https://developer.apple.com/documentation/videotoolbox/vtframeprocessor
 *  - VTOpticalFlowConfiguration y
 *    VTFrameProcessorOpticalFlowParameters.
 *  - VTFrameRateConversionConfiguration y
 *    VTFrameRateConversionParameters (interpolationPhase).
 *
 * Verificado en docs: interpolationPhase es Float entre 0 y 1
 * (0 = frame actual, 1 = siguiente) y el envío de frames es
 * secuencial, un frame por llamada al session.
 * SUPUESTO (no documentado): formatos de píxel aceptados por cada
 * configuración (asumidos 420f/420v como el resto de
 * VideoToolbox). SUPUESTO: convención de dirección y unidades del
 * flujo (asumida: forward = del frame actual al siguiente, en
 * píxeles de la resolución del frame, float16 de dos canales, un
 * CVPixelBuffer por dirección). SUPUESTO: valores exactos de
 * frameStorageMethod/delta en macOS 26.
 */
#ifndef VTFLOW_H
#define VTFLOW_H
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif

/* un frame: tres planos + strides (bytes por línea) */
typedef struct { const uint8_t *y, *u, *v; int ystride, cstride, w, h; } vt_pic;

/* flujo denso float16 (half), dos canales (u=dx, v=dy) */
typedef struct { const uint8_t *data; int stride; int ch; } vt_flow16;

/* fase de interpolación: 0 = frame actual, 1 = frame siguiente
 * (VTFrameRateConversionParameters.interpolationPhase, float 0..1) */
int vtflow_interpolate(const vt_pic *cur, const vt_pic *next,
                       const vt_flow16 *forward, const vt_flow16 *backward,
                       double phase, vt_pic *dst);

/* cálculo de flujo aparte (como VTOpticalFlowParameters) */
int vtflow_flow(const vt_pic *cur, const vt_pic *next,
                vt_flow16 *forward_out, vt_flow16 *backward_out);

#ifdef __cplusplus
}
#endif
#endif
