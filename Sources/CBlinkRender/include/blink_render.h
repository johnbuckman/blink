// blink render's 3D engine for Linux (and any machine without Metal or SceneKit):
// a BVH ray caster on the CPU. The Photo look is the Metal path tracer of
// STLPathTracer.swift ported to C; Fast, Shaded and Studio imitate the SceneKit looks
// of STLViewer.swift with rays (shadow and ambient-occlusion rays stand in for
// SceneKit's shadow maps and screen-space ambient occlusion).
//
// Everything is in SceneKit's world: Y up, the model centred over the origin, its
// bottom on the floor plane y = floorY. Colours are linear RGB.
#ifndef BLINK_RENDER_H
#define BLINK_RENDER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct BRScene BRScene;
typedef struct BREnv BREnv;

/// The model: three corners per triangle, world space. Optional per-corner normals
/// (smooth shading), and the file's own look: a material per triangle (linear colour and
/// a picture index or -1), picture positions and RGBA colours per corner.
typedef struct {
    const float *verts;              // 9 floats per triangle
    int triangles;
    const float *cornerNormals;      // 3 per corner, or NULL
    const uint16_t *triMaterial;     // per triangle, or NULL
    const float *materials;          // 4 per material: linear rgb, picture index (-1 none)
    int materialCount;
    const float *uvs;                // 2 per corner, or NULL
    const uint32_t *colours;         // per corner, red in the low byte, or NULL
} BRMeshDesc;

BRScene *br_scene_create(const BRMeshDesc *desc);
/// A picture for the file's look: RGBA, 8 bits, sRGB, top row first. Returns its index.
int br_scene_add_picture(BRScene *s, const uint8_t *rgba, int w, int h);
void br_scene_free(BRScene *s);

/// A lighting panorama: linear RGB floats, 3 per pixel, top row first.
BREnv *br_env_create(const float *rgb, int w, int h);
void br_env_free(BREnv *e);

typedef struct {
    float pos[3], right[3], up[3], fwd[3];   // camera, unit vectors; looks along fwd
    float tanHalfFov;                        // vertical
    float orthoHalf;                         // > 0: orthographic, half the visible height
    int width, height;
} BRCamera;

enum { BR_FAST = 0, BR_SHADED = 1, BR_STUDIO = 2, BR_PHOTO = 3 };
enum { BR_OPAQUE = 0, BR_GLASS = 1, BR_RESIN = 2 };

/// Number of tuning knobs (see BR_T_* in blink_render.c); BRParams.tune holds them.
#define BR_TUNE_COUNT 48

typedef struct {
    int look;
    float albedo[3];                 // the finish, linear
    float roughness, metalness;
    int kind;                        // BR_OPAQUE, BR_GLASS, BR_RESIN
    int useFile;                     // the file's colours and pictures instead of the finish
    float floorY, radius, homeDistance;
    int lightBackdrop, glossyFloor, transparent;
    float section[4];                // plane normal, w: 1 = cut
    float background[3];             // the window colour, linear
    float backdrop[3];               // Photo: what floor and sky fade into
    float floorAlbedo[3];            // Photo
    float aperture, focus;           // Photo: depth of field (0 = sharp)
    // The panorama: turn (radians), brightness, lift (fraction of its height), sun gain.
    float envRotation, envBrightness, envLift, envGain;
    // SceneKit looks: directional lights, as the direction light travels, and intensity
    // (SceneKit units / 1000). Light 0 is the key light; it casts the shadow.
    float lights[4][4];
    int lightCount;
    int keyShadow;                   // the key light casts a shadow
    float shadowAlpha;               // SceneKit shadowColor alpha
    float shadowRadius;              // SceneKit shadowRadius (softness)
    float iblIntensity;              // SceneKit lightingEnvironment.intensity
    float ambient;                   // Fast: ambient light
    float specular, shininess;       // Fast: Blinn specular colour and SceneKit shininess
    int samples;                     // SceneKit looks: samples per pixel (anti-aliasing)
    uint32_t seed;
    float tune[BR_TUNE_COUNT];
} BRParams;

/// Default tuning values (fills tune[]).
void br_tune_defaults(float *tune);
/// Name of tuning knob i, for BLINK_TUNE=name=value,... overrides.
const char *br_tune_name(int i);

/// SceneKit looks: rows y0..y1-1 into rgba (linear, premultiplied, 4 floats per pixel)
/// and depth (distance along fwd of the model hit, or 1e30; may be NULL).
void br_shade_rows(const BRScene *s, const BREnv *env, const BRParams *p, const BRCamera *c,
                   int y0, int y1, float *rgba, float *depth);

/// Edge lines: segments (6 floats each, world space) drawn over rgba where they are not
/// hidden behind the model (depth test against depth). colour is linear, with alpha.
void br_draw_lines(float *rgba, const float *depth, const BRCamera *c, const float *segments, int count,
                   const float colour[4], const float section[4], float tolerance, float width);

/// Photo look: adds `count` samples per pixel for rows y0..y1-1 to accum (4 floats per
/// pixel, premultiplied sums). frame = samples already in accum. The first frame also
/// writes the first hit's normal and distance (gbuf, 4 floats) and colour (albedo, 4 floats).
void br_trace_rows(const BRScene *s, const BREnv *env, const BRParams *p, const BRCamera *c,
                   int y0, int y1, uint32_t frame, int count, float *accum, float *gbuf, float *albedo);

/// The denoiser and tone mapping of the Photo look, row by row.
void br_resolve_rows(const float *accum, float *out, int w, int y0, int y1, uint32_t frames);
void br_atrous_rows(const float *src, float *dst, const float *gbuf, const float *albedo,
                    int w, int h, int step, int y0, int y1);
void br_finish_rows(const float *accum, const float *denoised, uint8_t *out, int w, int y0, int y1,
                    uint32_t frames, float blend, int transparent);

/// SceneKit looks: linear premultiplied floats to 8-bit sRGB RGBA (straight alpha).
void br_to_srgb8(const float *rgba, uint8_t *out, int count);

#ifdef __cplusplus
}
#endif

/// Resizes an RGBA8 picture (sRGB, straight alpha) to dw x dh with a Lanczos-3 filter
/// (widened when shrinking), on premultiplied sRGB values as CoreGraphics does.
void br_resize_rgba8(const uint8_t *src, int sw, int sh, uint8_t *dst, int dw, int dh);

#endif
