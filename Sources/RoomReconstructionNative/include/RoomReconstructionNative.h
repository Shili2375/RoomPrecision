#ifndef ROOM_RECONSTRUCTION_NATIVE_H
#define ROOM_RECONSTRUCTION_NATIVE_H

#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32) && defined(RPR_BUILD_DLL)
#define RPR_API __declspec(dllexport)
#else
#define RPR_API
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RPRContext RPRContext;

typedef struct {
    uint32_t inputFaces, mergedVertices, invalidFaces, duplicateFaces, fragments, contradictedFaces;
    uint32_t reorientedFaces, adjustedVertices, repairFaces, openEdges, structuralFaces, instances;
    uint32_t depthFrames, photoFrames, texturedFaces, observedTexels, insideTexels;
    float maxAdjustmentM, texturedAreaFraction, exposureMin, exposureMax;
} RPRStats;

typedef struct {
    const float *positions;
    const uint32_t *indices;
    const uint8_t *classes;
    size_t vertexCount, faceCount;
} RPRMesh;

typedef struct {
    const float *uv;             /* Top-left origin, 6 floats per reconstructed face. */
    const uint8_t *hasPhoto;     /* One byte per face. */
    const uint8_t *rgba;
    uint32_t width, height;
} RPRTexture;

typedef struct {
    float minimum[3], maximum[3];
    uint8_t classification;
} RPRInstance;

RPR_API RPRContext *rpr_create(void);
RPR_API void rpr_destroy(RPRContext *context);
RPR_API const char *rpr_error(const RPRContext *context);

/* Arrays are copied. The rigid pose uses ARKit column order, +Y up and -Z forward. */
RPR_API int rpr_add_frame(RPRContext *context, const double *pose, const double *intrinsics,
                  uint32_t imageWidth, uint32_t imageHeight,
                  const float *depth, const uint8_t *confidence, uint32_t depthWidth, uint32_t depthHeight,
                  const uint8_t *rgba, uint32_t colorWidth, uint32_t colorHeight);

/* Result pointers remain owned by the context until another run or destruction. */
RPR_API int rpr_run(RPRContext *context, RPRMesh input, uint32_t atlasResolution);
/* A workstation TSDF already passed display deviation checks. Preserve its
   vertices and triangles exactly when adding structure and photo assets. */
RPR_API int rpr_texture_tsdf(RPRContext *context, RPRMesh input, uint32_t atlasResolution);
RPR_API RPRMesh rpr_surface(const RPRContext *context);
RPR_API RPRMesh rpr_structure(const RPRContext *context);
RPR_API RPRTexture rpr_texture(const RPRContext *context);
/* Static, non-owning status for the most recent successful run. */
RPR_API const char *rpr_texture_status(const RPRContext *context);
RPR_API RPRStats rpr_stats(const RPRContext *context);
RPR_API const float *rpr_gaps(const RPRContext *context, size_t *count);
RPR_API const RPRInstance *rpr_instances(const RPRContext *context, size_t *count);

#ifdef __cplusplus
}
#endif
#endif
