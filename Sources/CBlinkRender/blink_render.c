// See blink_render.h. The Photo look follows the Metal kernel in STLPathTracer.swift
// statement by statement; change both together.
#include "blink_render.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <float.h>
#include <pthread.h>
#include <unistd.h>

#define PI 3.14159265f

// MARK: Vectors

typedef struct { float x, y, z; } v3;
static inline v3 V(float x, float y, float z) { v3 r = { x, y, z }; return r; }
static inline v3 vl(const float *a) { return V(a[0], a[1], a[2]); }
static inline v3 add(v3 a, v3 b) { return V(a.x + b.x, a.y + b.y, a.z + b.z); }
static inline v3 sub(v3 a, v3 b) { return V(a.x - b.x, a.y - b.y, a.z - b.z); }
static inline v3 mul(v3 a, v3 b) { return V(a.x * b.x, a.y * b.y, a.z * b.z); }
static inline v3 scl(v3 a, float s) { return V(a.x * s, a.y * s, a.z * s); }
static inline v3 vneg(v3 a) { return V(-a.x, -a.y, -a.z); }
static inline float dot(v3 a, v3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
static inline v3 cross(v3 a, v3 b) { return V(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x); }
static inline float len(v3 a) { return sqrtf(dot(a, a)); }
static inline v3 norm(v3 a) { float l = len(a); return l > 0 ? scl(a, 1.0f / l) : a; }
static inline v3 vmin(v3 a, v3 b) { return V(fminf(a.x, b.x), fminf(a.y, b.y), fminf(a.z, b.z)); }
static inline v3 vmax(v3 a, v3 b) { return V(fmaxf(a.x, b.x), fmaxf(a.y, b.y), fmaxf(a.z, b.z)); }
static inline v3 splat(float s) { return V(s, s, s); }
static inline v3 vexp(v3 a) { return V(expf(a.x), expf(a.y), expf(a.z)); }
static inline v3 vsqrt(v3 a) { return V(sqrtf(a.x), sqrtf(a.y), sqrtf(a.z)); }
static inline v3 vmix(v3 a, v3 b, float t) { return add(scl(a, 1 - t), scl(b, t)); }
static inline float clampf(float x, float a, float b) { return x < a ? a : x > b ? b : x; }
static inline float mixf(float a, float b, float t) { return a + (b - a) * t; }
static inline float smoothstepf(float a, float b, float x) { float t = clampf((x - a) / (b - a), 0, 1); return t * t * (3 - 2 * t); }
static inline float lum(v3 c) { return c.x * 0.2126f + c.y * 0.7152f + c.z * 0.0722f; }
static inline v3 reflect3(v3 d, v3 n) { return sub(d, scl(n, 2 * dot(d, n))); }
static inline v3 refract3(v3 i, v3 n, float eta) {
    float k = 1.0f - eta * eta * (1.0f - dot(n, i) * dot(n, i));
    if (k < 0) return splat(0);
    return sub(scl(i, eta), scl(n, eta * dot(n, i) + sqrtf(k)));
}
static inline float srgb2lin(float c) { return c <= 0.04045f ? c / 12.92f : powf((c + 0.055f) / 1.055f, 2.4f); }
static inline float lin2srgb(float c) { return c <= 0.0031308f ? c * 12.92f : 1.055f * powf(c, 1.0f / 2.4f) - 0.055f; }

// PCG hash random numbers, as the kernel.
static inline uint32_t pcg(uint32_t *s) { *s = *s * 747796405u + 2891336453u; uint32_t w = ((*s >> ((*s >> 28u) + 4u)) ^ *s) * 277803737u; return (w >> 22u) ^ w; }
static inline float rnd(uint32_t *s) { return (float)pcg(s) * (1.0f / 4294967296.0f); }

static v3 basisDir(v3 n, float a, float b, float c) {
    v3 t = fabsf(n.y) < 0.99f ? norm(cross(n, V(0, 1, 0))) : norm(cross(n, V(1, 0, 0)));
    v3 bt = cross(n, t);
    return norm(add(add(scl(t, a), scl(bt, b)), scl(n, c)));
}
static v3 cosineDir(v3 n, uint32_t *s) {
    float u = rnd(s), v = rnd(s);
    float r = sqrtf(u), phi = 2.0f * PI * v;
    return basisDir(n, r * cosf(phi), r * sinf(phi), sqrtf(fmaxf(0.0f, 1.0f - u)));
}
static v3 sphereDir(uint32_t *s) {
    float z = 1.0f - 2.0f * rnd(s), phi = 2.0f * PI * rnd(s), r = sqrtf(fmaxf(0.0f, 1.0f - z * z));
    return V(r * cosf(phi), r * sinf(phi), z);
}

// MARK: Tuning knobs (SceneKit imitation constants), overridable with BLINK_TUNE

enum {
    T_DIRECT, T_IBL, T_IBL_ROT, T_SPEC, T_AO, T_AO_RADIUS, T_AO_RAYS, T_SHADOW_RAYS, T_SHADOW_SOFT,
    T_FLOOR_AO, T_FAST_EXP, T_FAST_DIFFUSE, T_EXPOSURE, T_FRESNEL_EXP, T_GLOSS_REFLECT, T_SHADOW_MODEL,
    T_TONEMAP, T_IBL_DIFFUSE, T_FAST_SPEC, T_FLOOR_LIGHT, T_FAST_AMBIENT, T_AO_FLOOR_RADIUS, T_GLASS_TINT,
    T_SHADOW_FLOOR, T_SPEC_DIRECT, T_LIGHT_FLOOR_IBL, T_FOG_START, T_FOG_END, T_IBL_LIFT, T_EDGE_WIDTH,
    T_GLASS_OPACITY, T_RESIN_OPACITY, T_IBL_FLIP, T_FLOOR_ALBEDO_LIGHT, T_FLOOR_ALBEDO_DARK,
    T_AO_SPEC, T_METAL_SPEC,
    T_COUNT
};
_Static_assert(T_COUNT <= BR_TUNE_COUNT, "more tune knobs than BRParams.tune holds");

static const char *tuneNames[T_COUNT] = {
    "direct", "ibl", "iblrot", "spec", "ao", "aoradius", "aorays", "shadowrays", "shadowsoft",
    "floorao", "fastexp", "fastdiffuse", "exposure", "fresnelexp", "glossreflect", "shadowmodel",
    "tonemap", "ibldiffuse", "fastspec", "floorlight", "fastambient", "aofloorradius", "glasstint",
    "shadowfloor", "specdirect", "flooribl", "fogstart", "fogend", "ibllift", "edgewidth",
    "glassopacity", "resinopacity", "iblflip", "floorlight_albedo", "floordark_albedo",
    "aospec", "metalspec",
};
static const float tuneDefaults[T_COUNT] = {
    // Fitted to the Mac pictures with tools/linux/tune.py.
    0.625f,     // direct
    1.0f,         // ibl
    -1.5708f,   // iblrot
    0.7f,       // spec
    0.6f,       // ao
    0.02f,      // aoradius
    12.0f,        // aorays
    12.0f,        // shadowrays
    0.004f,     // shadowsoft
    0.6f,       // floorao
    128.0f,       // fastexp
    1.0f,         // fastdiffuse
    1.0f,         // exposure
    0.5f,         // fresnelexp
    0.18f,      // glossreflect
    0.75f,      // shadowmodel
    0.0f,         // tonemap
    1.25f,      // ibldiffuse
    1.0f,         // fastspec
    1.375f,     // floorlight
    1.0f,         // fastambient
    0.15f,      // aofloorradius
    1.0f,         // glasstint
    0.6f,       // shadowfloor
    1.75f,      // specdirect
    1.0f,         // flooribl
    1.5f,       // fogstart
    7.0f,         // fogend
    0.0f,         // ibllift
    1.0f,         // edgewidth
    0.55f,      // glassopacity
    1.0f,       // resinopacity
    0.0f,         // iblflip
    0.66f,      // floorlight_albedo
    0.12f,      // floordark_albedo
    1.0f,         // aospec
    1.25f,         // metalspec
};
void br_tune_defaults(float *tune) {
    for (int i = 0; i < BR_TUNE_COUNT; i++) tune[i] = i < T_COUNT ? tuneDefaults[i] : 0;
}
const char *br_tune_name(int i) { return i >= 0 && i < T_COUNT ? tuneNames[i] : ""; }

// MARK: Scene and BVH

typedef struct { float lo[3], hi[3]; int start, count; } Node;   // count 0: inner, children start, start+1

typedef struct { float *rgb, *white, *alpha; int w, h; } Picture;   // linear colour; over white (Photo); alpha

struct BRScene {
    int tris;
    float *v0, *e1, *e2;        // per triangle (3 floats each), in BVH order
    float *fn;                  // face normals, 3 per triangle
    int *order;                 // BVH position -> original triangle
    Node *nodes; int nodeCount;
    float *cn;                  // corner normals (original order), or NULL
    uint16_t *triMat;
    float *mats; int matCount;
    float *uvs;
    uint32_t *colours;
    Picture pics[64]; int picCount;
    float lo[3], hi[3];
};

typedef struct { float lo[3], hi[3], c[3]; } Prim;

static void boundsOf(const Prim *p, const int *idx, int n, float *lo, float *hi, float *clo, float *chi) {
    for (int k = 0; k < 3; k++) { lo[k] = clo[k] = FLT_MAX; hi[k] = chi[k] = -FLT_MAX; }
    for (int i = 0; i < n; i++) {
        const Prim *q = &p[idx[i]];
        for (int k = 0; k < 3; k++) {
            lo[k] = fminf(lo[k], q->lo[k]); hi[k] = fmaxf(hi[k], q->hi[k]);
            clo[k] = fminf(clo[k], q->c[k]); chi[k] = fmaxf(chi[k], q->c[k]);
        }
    }
}
static float area(const float *lo, const float *hi) {
    float x = hi[0] - lo[0], y = hi[1] - lo[1], z = hi[2] - lo[2];
    return x < 0 ? 0 : 2 * (x * y + y * z + z * x);
}

#define BINS 16
static void build(BRScene *s, const Prim *p, int *idx, int start, int n, int node) {
    Node *nd = &s->nodes[node];
    float clo[3], chi[3];
    boundsOf(p, idx + start, n, nd->lo, nd->hi, clo, chi);
    if (n <= 4) { nd->start = start; nd->count = n; return; }
    // Binned surface-area split.
    float best = FLT_MAX; int bestAxis = -1, bestBin = 0;
    for (int a = 0; a < 3; a++) {
        float ext = chi[a] - clo[a];
        if (ext <= 0) continue;
        int cnt[BINS] = {0}; float blo[BINS][3], bhi[BINS][3];
        for (int b = 0; b < BINS; b++) for (int k = 0; k < 3; k++) { blo[b][k] = FLT_MAX; bhi[b][k] = -FLT_MAX; }
        for (int i = 0; i < n; i++) {
            const Prim *q = &p[idx[start + i]];
            int b = (int)((q->c[a] - clo[a]) / ext * BINS); if (b >= BINS) b = BINS - 1;
            cnt[b]++;
            for (int k = 0; k < 3; k++) { blo[b][k] = fminf(blo[b][k], q->lo[k]); bhi[b][k] = fmaxf(bhi[b][k], q->hi[k]); }
        }
        float rArea[BINS]; int rCnt[BINS];
        float lo[3] = { FLT_MAX, FLT_MAX, FLT_MAX }, hi[3] = { -FLT_MAX, -FLT_MAX, -FLT_MAX }; int c = 0;
        for (int b = BINS - 1; b > 0; b--) {
            c += cnt[b];
            for (int k = 0; k < 3; k++) { lo[k] = fminf(lo[k], blo[b][k]); hi[k] = fmaxf(hi[k], bhi[b][k]); }
            rArea[b] = area(lo, hi); rCnt[b] = c;
        }
        for (int k = 0; k < 3; k++) { lo[k] = FLT_MAX; hi[k] = -FLT_MAX; }
        c = 0;
        for (int b = 0; b < BINS - 1; b++) {
            c += cnt[b];
            for (int k = 0; k < 3; k++) { lo[k] = fminf(lo[k], blo[b][k]); hi[k] = fmaxf(hi[k], bhi[b][k]); }
            if (c == 0 || rCnt[b + 1] == 0) continue;
            float cost = area(lo, hi) * c + rArea[b + 1] * rCnt[b + 1];
            if (cost < best) { best = cost; bestAxis = a; bestBin = b; }
        }
    }
    int mid;
    if (bestAxis < 0 || best >= area(nd->lo, nd->hi) * n) {
        if (n <= 8 || bestAxis < 0) {
            if (bestAxis < 0 && n > 8) {     // all centres in one place: split in half
                mid = start + n / 2;
                goto split;
            }
            nd->start = start; nd->count = n; return;
        }
    }
    {
        float ext = chi[bestAxis] - clo[bestAxis];
        int i = start, j = start + n - 1;
        while (i <= j) {
            const Prim *q = &p[idx[i]];
            int b = (int)((q->c[bestAxis] - clo[bestAxis]) / ext * BINS); if (b >= BINS) b = BINS - 1;
            if (b <= bestBin) i++; else { int t = idx[i]; idx[i] = idx[j]; idx[j] = t; j--; }
        }
        mid = i;
        if (mid == start || mid == start + n) mid = start + n / 2;
    }
split:;
    int l = s->nodeCount; s->nodeCount += 2;
    s->nodes[node].start = l; s->nodes[node].count = 0;
    build(s, p, idx, start, mid - start, l);
    build(s, p, idx, mid, start + n - mid, l + 1);
}

BRScene *br_scene_create(const BRMeshDesc *d) {
    if (!d || d->triangles <= 0) return NULL;
    int n = d->triangles;
    BRScene *s = calloc(1, sizeof(BRScene));
    s->tris = n;
    Prim *p = malloc(sizeof(Prim) * n);
    int *idx = malloc(sizeof(int) * n);
    for (int k = 0; k < 3; k++) { s->lo[k] = FLT_MAX; s->hi[k] = -FLT_MAX; }
    for (int t = 0; t < n; t++) {
        const float *a = d->verts + t * 9;
        for (int k = 0; k < 3; k++) {
            p[t].lo[k] = fminf(a[k], fminf(a[3 + k], a[6 + k]));
            p[t].hi[k] = fmaxf(a[k], fmaxf(a[3 + k], a[6 + k]));
            p[t].c[k] = (p[t].lo[k] + p[t].hi[k]) * 0.5f;
            s->lo[k] = fminf(s->lo[k], p[t].lo[k]); s->hi[k] = fmaxf(s->hi[k], p[t].hi[k]);
        }
        idx[t] = t;
    }
    s->nodes = malloc(sizeof(Node) * (2 * n + 1));
    s->nodeCount = 1;
    build(s, p, idx, 0, n, 0);
    s->v0 = malloc(sizeof(float) * 9 * n); s->e1 = s->v0 + 3 * n; s->e2 = s->v0 + 6 * n;
    s->fn = malloc(sizeof(float) * 3 * n);
    s->order = idx;
    for (int i = 0; i < n; i++) {
        const float *a = d->verts + idx[i] * 9;
        v3 A = vl(a), B = vl(a + 3), C = vl(a + 6);
        v3 e1 = sub(B, A), e2 = sub(C, A);
        memcpy(s->v0 + 3 * i, &A, 12); memcpy(s->e1 + 3 * i, &e1, 12); memcpy(s->e2 + 3 * i, &e2, 12);
        v3 f = cross(e1, e2); float l = len(f);
        f = l > 0 ? scl(f, 1 / l) : V(0, 1, 0);
        memcpy(s->fn + 3 * i, &f, 12);
    }
    free(p);
    if (d->cornerNormals) { s->cn = malloc(sizeof(float) * 9 * n); memcpy(s->cn, d->cornerNormals, sizeof(float) * 9 * n); }
    if (d->triMaterial) { s->triMat = malloc(2 * n); memcpy(s->triMat, d->triMaterial, 2 * n); }
    if (d->materials && d->materialCount > 0) {
        s->matCount = d->materialCount;
        s->mats = malloc(sizeof(float) * 4 * s->matCount); memcpy(s->mats, d->materials, sizeof(float) * 4 * s->matCount);
    }
    if (d->uvs) { s->uvs = malloc(sizeof(float) * 6 * n); memcpy(s->uvs, d->uvs, sizeof(float) * 6 * n); }
    if (d->colours) { s->colours = malloc(4 * 3 * n); memcpy(s->colours, d->colours, 4 * 3 * n); }
    return s;
}

int br_scene_add_picture(BRScene *s, const uint8_t *rgba, int w, int h) {
    if (!s || s->picCount >= 64 || w <= 0 || h <= 0) return -1;
    float lut[256];
    for (int i = 0; i < 256; i++) lut[i] = srgb2lin(i / 255.0f);
    Picture *pic = &s->pics[s->picCount];
    pic->w = w; pic->h = h;
    pic->rgb = malloc(sizeof(float) * 3 * w * h);
    pic->white = malloc(sizeof(float) * 3 * w * h);
    pic->alpha = malloc(sizeof(float) * w * h);
    for (int i = 0; i < w * h; i++) {
        float a = rgba[i * 4 + 3] / 255.0f;
        pic->alpha[i] = a;
        for (int k = 0; k < 3; k++) {
            pic->rgb[i * 3 + k] = lut[rgba[i * 4 + k]];
            // As the Mac draws pictures for the path tracer: over white, blended in sRGB.
            pic->white[i * 3 + k] = srgb2lin((rgba[i * 4 + k] / 255.0f) * a + (1 - a));
        }
    }
    return s->picCount++;
}

void br_scene_free(BRScene *s) {
    if (!s) return;
    free(s->v0); free(s->fn); free(s->order); free(s->nodes); free(s->cn); free(s->triMat);
    free(s->mats); free(s->uvs); free(s->colours);
    for (int i = 0; i < s->picCount; i++) { free(s->pics[i].rgb); free(s->pics[i].white); free(s->pics[i].alpha); }
    free(s);
}

typedef struct { float t; v3 n; int kind; int front; int prim; float u, v; } Hit;   // kind 0 none, 1 model, 2 floor, 3 cut face

static inline int boxHit(const Node *nd, v3 o, v3 inv, float tmax, float *tnear) {
    float t0 = (nd->lo[0] - o.x) * inv.x, t1 = (nd->hi[0] - o.x) * inv.x;
    float tmin = fminf(t0, t1), tm = fmaxf(t0, t1);
    t0 = (nd->lo[1] - o.y) * inv.y; t1 = (nd->hi[1] - o.y) * inv.y;
    tmin = fmaxf(tmin, fminf(t0, t1)); tm = fminf(tm, fmaxf(t0, t1));
    t0 = (nd->lo[2] - o.z) * inv.z; t1 = (nd->hi[2] - o.z) * inv.z;
    tmin = fmaxf(tmin, fminf(t0, t1)); tm = fminf(tm, fmaxf(t0, t1));
    *tnear = tmin;
    return tm >= fmaxf(tmin, 0) && tmin < tmax;
}

/// Nearest triangle in (tmin, tmax), skipping points past the cut plane. any: stop at the first.
static int intersect(const BRScene *s, v3 o, v3 d, float tmin, float tmax, const float *cut, int any,
                     float *tOut, int *prim, float *uo, float *vo) {
    v3 inv = V(1.0f / d.x, 1.0f / d.y, 1.0f / d.z);
    int stack[96], sp = 0, found = 0;
    float best = tmax;
    stack[sp++] = 0;
    int useCut = cut && cut[3] > 0.5f;
    while (sp) {
        const Node *nd = &s->nodes[stack[--sp]];
        float tn;
        if (!boxHit(nd, o, inv, best, &tn)) continue;
        if (nd->count) {
            for (int i = nd->start; i < nd->start + nd->count; i++) {
                const float *a = s->v0 + 3 * i, *e1 = s->e1 + 3 * i, *e2 = s->e2 + 3 * i;
                v3 E1 = vl(e1), E2 = vl(e2);
                v3 pv = cross(d, E2);
                float det = dot(E1, pv);
                if (fabsf(det) < 1e-20f) continue;
                float id = 1.0f / det;
                v3 tv = sub(o, vl(a));
                float u = dot(tv, pv) * id;
                if (u < 0 || u > 1) continue;
                v3 qv = cross(tv, E1);
                float v = dot(d, qv) * id;
                if (v < 0 || u + v > 1) continue;
                float t = dot(E2, qv) * id;
                if (t <= tmin || t >= best) continue;
                if (useCut) {
                    v3 hp = add(o, scl(d, t));
                    if (hp.x * cut[0] + hp.y * cut[1] + hp.z * cut[2] > 0) continue;
                }
                best = t; *prim = i; *uo = u; *vo = v; found = 1;
                if (any) { *tOut = t; return 1; }
            }
        } else {
            // Nearer child first.
            const Node *l = &s->nodes[nd->start], *r = &s->nodes[nd->start + 1];
            float tl, tr;
            int hl = boxHit(l, o, inv, best, &tl), hr = boxHit(r, o, inv, best, &tr);
            if (hl && hr) {
                if (tl <= tr) { stack[sp++] = nd->start + 1; stack[sp++] = nd->start; }
                else { stack[sp++] = nd->start; stack[sp++] = nd->start + 1; }
            } else if (hl) stack[sp++] = nd->start;
            else if (hr) stack[sp++] = nd->start + 1;
            if (sp > 92) sp = 92;     // never happens with a sane tree
        }
    }
    if (found) *tOut = best;
    return found;
}

// MARK: Panorama

#define IRR_W 32
#define IRR_H 16
#define SPEC_W 64
#define SPEC_H 32
#define SPEC_LEVELS 5     // roughness 0.2, 0.4, 0.6, 0.8, 1.0

struct BREnv {
    float *rgb; int w, h;        // clamped to 2000
    float *cdf; float total;
    float *small; int sw, sh;    // 128 x 64 average
    float irr[IRR_W * IRR_H * 3];
    float *spec[SPEC_LEVELS];
};

static const float lightThreshold = 1.5f;

static v3 dirOf(float u, float v) {      // panorama position (0..1) to direction, as sky() reads it
    float th = v * PI, ph = (u - 0.5f) * 2.0f * PI;
    return V(sinf(th) * sinf(ph), cosf(th), -sinf(th) * cosf(ph));
}

/// One blurred copy of the panorama: each texel is the cosine-power-weighted mean of the small copy
/// around its direction (cosine: the diffuse irradiance, divided by pi).
typedef struct { float *out; int ow, oh; float exponent; int cosine; } FilterLevel;
typedef struct {
    const BREnv *e; const float *dirs, *wts; int n;
    FilterLevel *levels; int levelCount, rowCount;
    int next;                                   // next (level, row) job, taken atomically
} FilterJobs;

static void filterRow(const FilterJobs *j, const FilterLevel *L, int y) {
    const BREnv *e = j->e;
    for (int x = 0; x < L->ow; x++) {
        v3 r = dirOf((x + 0.5f) / L->ow, (y + 0.5f) / L->oh);
        double sr = 0, sg = 0, sb = 0, sw = 0;
        for (int i = 0; i < j->n; i++) {
            float c = r.x * j->dirs[i * 3] + r.y * j->dirs[i * 3 + 1] + r.z * j->dirs[i * 3 + 2];
            if (c <= 0) continue;
            float w = (L->cosine ? c : powf(c, L->exponent)) * j->wts[i];
            sr += e->small[i * 3] * w; sg += e->small[i * 3 + 1] * w; sb += e->small[i * 3 + 2] * w; sw += w;
        }
        float k = L->cosine ? (float)(1.0 / PI) : (sw > 0 ? (float)(1.0 / sw) : 0);
        float *o = L->out + (y * L->ow + x) * 3;
        o[0] = (float)(sr * k); o[1] = (float)(sg * k); o[2] = (float)(sb * k);
    }
}

static void *filterWorker(void *arg) {
    FilterJobs *j = arg;
    for (;;) {
        int k = __atomic_fetch_add(&j->next, 1, __ATOMIC_RELAXED);
        if (k >= j->levelCount * j->rowCount) break;
        const FilterLevel *L = &j->levels[k / j->rowCount];
        int y = k % j->rowCount;
        if (y < L->oh) filterRow(j, L, y);
    }
    return NULL;
}

/// Fills every level, using all the processors.
static void filterLevels(const BREnv *e, FilterLevel *levels, int count) {
    int n = e->sw * e->sh;
    float *dirs = malloc(sizeof(float) * 3 * n), *wts = malloc(sizeof(float) * n);
    for (int y = 0; y < e->sh; y++) for (int x = 0; x < e->sw; x++) {
        v3 d = dirOf((x + 0.5f) / e->sw, (y + 0.5f) / e->sh);
        int i = y * e->sw + x;
        dirs[i * 3] = d.x; dirs[i * 3 + 1] = d.y; dirs[i * 3 + 2] = d.z;
        wts[i] = sinf((y + 0.5f) / e->sh * PI) * (2 * PI / e->sw) * (PI / e->sh);
    }
    int rows = 0;
    for (int l = 0; l < count; l++) if (levels[l].oh > rows) rows = levels[l].oh;
    FilterJobs j = { e, dirs, wts, n, levels, count, rows, 0 };
    long cpus = sysconf(_SC_NPROCESSORS_ONLN);
    int threads = cpus < 1 ? 1 : cpus > 64 ? 64 : (int)cpus;
    pthread_t t[64];
    int started = 0;
    for (int i = 1; i < threads; i++) if (pthread_create(&t[started], NULL, filterWorker, &j) == 0) started++;
    filterWorker(&j);
    for (int i = 0; i < started; i++) pthread_join(t[i], NULL);
    free(dirs); free(wts);
}

BREnv *br_env_create(const float *rgb, int w, int h) {
    if (!rgb || w < 2 || h < 2) return NULL;
    BREnv *e = calloc(1, sizeof(BREnv));
    e->w = w; e->h = h;
    e->rgb = malloc(sizeof(float) * 3 * w * h);
    e->cdf = malloc(sizeof(float) * w * h);
    double sum = 0;
    for (int y = 0; y < h; y++) {
        double sinT = sin((y + 0.5) / h * M_PI);
        for (int x = 0; x < w; x++) {
            int i = y * w + x;
            for (int k = 0; k < 3; k++) e->rgb[i * 3 + k] = fminf(fmaxf(rgb[i * 3 + k], 0), 2000);
            float l = 0.2126f * e->rgb[i * 3] + 0.7152f * e->rgb[i * 3 + 1] + 0.0722f * e->rgb[i * 3 + 2];
            sum += fmax(l - lightThreshold, 0) * sinT;
            e->cdf[i] = (float)sum;
        }
    }
    e->total = (float)(sum > 0 ? sum : 1);
    // The SceneKit looks' image-based light: a small copy, blurred for each roughness.
    e->sw = 128; e->sh = 64;
    e->small = calloc(3 * e->sw * e->sh, sizeof(float));
    for (int y = 0; y < e->sh; y++) for (int x = 0; x < e->sw; x++) {
        int x0 = x * w / e->sw, x1 = (x + 1) * w / e->sw, y0 = y * h / e->sh, y1 = (y + 1) * h / e->sh;
        double r = 0, g = 0, b = 0; int c = 0;
        for (int yy = y0; yy < y1; yy++) for (int xx = x0; xx < x1; xx++) {
            const float *p = e->rgb + (yy * w + xx) * 3; r += p[0]; g += p[1]; b += p[2]; c++;
        }
        float *o = e->small + (y * e->sw + x) * 3;
        if (c) { o[0] = (float)(r / c); o[1] = (float)(g / c); o[2] = (float)(b / c); }
    }
    FilterLevel levels[SPEC_LEVELS + 1];
    levels[0] = (FilterLevel){ e->irr, IRR_W, IRR_H, 0, 1 };
    for (int l = 0; l < SPEC_LEVELS; l++) {
        float rough = 0.2f * (l + 1), a = rough * rough;
        float exponent = fmaxf(2.0f / (a * a) - 2.0f, 1.0f);
        e->spec[l] = malloc(sizeof(float) * 3 * SPEC_W * SPEC_H);
        levels[l + 1] = (FilterLevel){ e->spec[l], SPEC_W, SPEC_H, exponent, 0 };
    }
    filterLevels(e, levels, SPEC_LEVELS + 1);
    return e;
}

void br_env_free(BREnv *e) {
    if (!e) return;
    free(e->rgb); free(e->cdf); free(e->small);
    for (int l = 0; l < SPEC_LEVELS; l++) free(e->spec[l]);
    free(e);
}

/// Bilinear, wrapping across, clamped top and bottom (address::repeat in x; y is clamped before).
static v3 bilinear(const float *img, int w, int h, float u, float v) {
    float x = u * w - 0.5f, y = v * h - 0.5f;
    int x0 = (int)floorf(x), y0 = (int)floorf(y);
    float fx = x - x0, fy = y - y0;
    int y1 = y0 + 1;
    if (y0 < 0) y0 = 0; if (y1 < 0) y1 = 0; if (y0 >= h) y0 = h - 1; if (y1 >= h) y1 = h - 1;
    int xa = ((x0 % w) + w) % w, xb = (xa + 1) % w;
    const float *a = img + (y0 * w + xa) * 3, *b = img + (y0 * w + xb) * 3, *c = img + (y1 * w + xa) * 3, *d = img + (y1 * w + xb) * 3;
    v3 r;
    r.x = (a[0] * (1 - fx) + b[0] * fx) * (1 - fy) + (c[0] * (1 - fx) + d[0] * fx) * fy;
    r.y = (a[1] * (1 - fx) + b[1] * fx) * (1 - fy) + (c[1] * (1 - fx) + d[1] * fx) * fy;
    r.z = (a[2] * (1 - fx) + b[2] * fx) * (1 - fy) + (c[2] * (1 - fx) + d[2] * fx) * fy;
    return r;
}

/// Where direction d lands on the panorama, turned by rot and raised by lift.
static void envUV(v3 d, float rot, float lift, float *u, float *v) {
    float c = cosf(rot), sn = sinf(rot);
    v3 r = V(c * d.x + sn * d.z, d.y, -sn * d.x + c * d.z);
    *u = atan2f(r.x, -r.z) / (2.0f * PI) + 0.5f;
    *v = clampf(acosf(clampf(r.y, -1.0f, 1.0f)) / PI + lift, 0.0f, 1.0f);
}

// MARK: The file's own look

static v3 surfaceColour(const BRScene *s, const BRParams *p, const Hit *h, v3 finish) {
    if (!p->useFile) return finish;
    int orig = s->order[h->prim];
    float w0 = 1.0f - h->u - h->v, w1 = h->u, w2 = h->v;
    v3 c = splat(1);
    int hasMat = s->mats && s->triMat;
    if (hasMat) {
        int m = s->triMat[orig]; if (m >= s->matCount) m = 0;
        const float *mt = s->mats + m * 4;
        c = vl(mt);
        int pic = (int)mt[3];
        if (pic >= 0 && pic < s->picCount && s->uvs) {
            const float *uv = s->uvs + orig * 6;
            float u = uv[0] * w0 + uv[2] * w1 + uv[4] * w2, v = uv[1] * w0 + uv[3] * w1 + uv[5] * w2;
            const Picture *pc = &s->pics[pic];
            v = v - floorf(v);
            c = mul(c, bilinear(p->look == BR_PHOTO ? pc->white : pc->rgb, pc->w, pc->h, u - floorf(u), v));
        }
    }
    if (s->colours) {
        const uint32_t *cc = s->colours + orig * 3;
        v3 vc = splat(0);
        float ws[3] = { w0, w1, w2 };
        for (int k = 0; k < 3; k++) {
            uint32_t q = cc[k];
            vc = add(vc, scl(V((q & 255) / 255.0f, ((q >> 8) & 255) / 255.0f, ((q >> 16) & 255) / 255.0f), ws[k]));
        }
        c = mul(c, V(srgb2lin(vc.x), srgb2lin(vc.y), srgb2lin(vc.z)));
    } else if (!hasMat) c = finish;
    return vmin(c, splat(0.95f));
}

/// The picture's coverage where the ray hit (SceneKit looks: see-through parts of pictures).
static float surfaceAlpha(const BRScene *s, const BRParams *p, const Hit *h) {
    if (!p->useFile || !s->mats || !s->triMat || !s->uvs || p->look == BR_PHOTO) return 1;
    int orig = s->order[h->prim];
    int m = s->triMat[orig]; if (m >= s->matCount) m = 0;
    int pic = (int)s->mats[m * 4 + 3];
    if (pic < 0 || pic >= s->picCount) return 1;
    const float *uv = s->uvs + orig * 6;
    float w0 = 1.0f - h->u - h->v, w1 = h->u, w2 = h->v;
    float u = uv[0] * w0 + uv[2] * w1 + uv[4] * w2, v = uv[1] * w0 + uv[3] * w1 + uv[5] * w2;
    const Picture *pc = &s->pics[pic];
    u -= floorf(u); v -= floorf(v);
    int x = (int)(u * pc->w), y = (int)(v * pc->h);
    if (x >= pc->w) x = pc->w - 1; if (y >= pc->h) y = pc->h - 1;
    return pc->alpha[y * pc->w + x];
}

static v3 shadingNormal(const BRScene *s, const Hit *h) {
    if (!s->cn || h->kind != 1) return h->n;
    int orig = s->order[h->prim];
    const float *c = s->cn + orig * 9;
    float w0 = 1.0f - h->u - h->v, w1 = h->u, w2 = h->v;
    v3 ns = add(add(scl(vl(c), w0), scl(vl(c + 3), w1)), scl(vl(c + 6), w2));
    float l = len(ns);
    if (l < 1e-6f) return h->n;
    ns = scl(ns, 1 / l);
    if (dot(ns, h->n) < 0) ns = vneg(ns);
    return dot(ns, h->n) > 0.2f ? ns : h->n;
}

static Hit hitModel(const BRScene *s, const BRParams *p, v3 o, v3 d, float tmax) {
    Hit h; h.t = INFINITY; h.kind = 0; h.n = V(0, 1, 0); h.front = 1; h.prim = 0; h.u = h.v = 0;
    float eps = p->radius * 1e-4f, t, u, v; int prim;
    if (!intersect(s, o, d, eps, tmax, p->section, 0, &t, &prim, &u, &v)) return h;
    v3 n = vl(s->fn + 3 * prim);
    h.t = t; h.front = dot(n, d) < 0; h.prim = prim; h.u = u; h.v = v;
    h.n = h.front ? n : vneg(n);
    h.kind = (p->section[3] > 0.5f && !h.front && p->kind == BR_OPAQUE) ? 3 : 1;
    return h;
}

// MARK: Photo look (the Metal kernel, ported)

static v3 brightPart(v3 c, float t) { float l = lum(c); return l > t ? scl(c, (l - t) / l) : splat(0); }

static v3 sky(const BREnv *e, const BRParams *p, v3 d, int all) {
    float u, v;
    envUV(d, p->envRotation, p->envLift, &u, &v);
    v3 L = bilinear(e->rgb, e->w, e->h, u, v);
    v3 b = brightPart(L, lightThreshold);
    L = all ? add(L, scl(brightPart(L, 50.0f), p->envGain - 1.0f)) : sub(L, b);
    return scl(L, p->envBrightness);
}

static Hit hitScene(const BRScene *s, const BRParams *p, v3 o, v3 d) {
    Hit h = hitModel(s, p, o, d, INFINITY);
    if (d.y < 0) {
        float tf = (p->floorY - o.y) / d.y;
        if (tf > p->radius * 1e-4f && tf < h.t) { h.t = tf; h.kind = 2; h.n = V(0, 1, 0); h.front = 1; }
    }
    return h;
}

static v3 passes(const BRScene *s, const BRParams *p, v3 o, v3 d) {
    float t, u, v; int prim;
    if (!intersect(s, o, d, p->radius * 1e-4f, INFINITY, p->section, 1, &t, &prim, &u, &v)) return splat(1);
    if (p->kind == BR_GLASS) return scl(vl(p->albedo), 0.75f);
    if (p->kind == BR_RESIN) return scl(vl(p->albedo), 0.3f);
    return splat(0);
}

static v3 pickLight(const BREnv *e, const BRParams *p, uint32_t *s, v3 *dir, float *pdf) {
    uint32_t W = e->w, H = e->h, N = W * H;
    float x = rnd(s) * e->total;
    uint32_t lo = 0, hi = N - 1;
    while (lo < hi) { uint32_t mid = (lo + hi) / 2; if (e->cdf[mid] > x) hi = mid; else lo = mid + 1; }
    uint32_t ix = lo % W, iy = lo / W;
    v3 raw = vl(e->rgb + (iy * W + ix) * 3);
    v3 Lb = brightPart(raw, lightThreshold);
    float bl = lum(Lb);
    Lb = add(Lb, scl(brightPart(raw, 50.0f), p->envGain - 1.0f));
    float th = (((float)iy + rnd(s)) / (float)H - p->envLift) * PI;
    if (th <= 0.0f) { *pdf = 0; *dir = V(0, 1, 0); return splat(0); }
    float ph = (((float)ix + rnd(s)) / (float)W - 0.5f) * 2.0f * PI;
    v3 r = V(sinf(th) * sinf(ph), cosf(th), -sinf(th) * cosf(ph));
    float c = cosf(p->envRotation), sn = sinf(p->envRotation);
    *dir = V(c * r.x - sn * r.z, r.y, sn * r.x + c * r.z);
    *pdf = bl * (float)N / (e->total * 2.0f * PI * PI);
    return scl(Lb, p->envBrightness);
}

static v3 envLight(const BRScene *s, const BREnv *e, const BRParams *p, v3 pt, v3 n, uint32_t *rs) {
    v3 d; float pdf;
    v3 L = pickLight(e, p, rs, &d, &pdf);
    float cosv = dot(n, d);
    if (cosv <= 0 || pdf <= 0) return splat(0);
    v3 t = passes(s, p, pt, d);
    if (lum(t) <= 0) return splat(0);
    return scl(mul(L, t), cosv / (PI * pdf));
}

static float fade(v3 pt, const BRParams *p) {
    return smoothstepf(1.4f * p->radius, 4.5f * p->radius, sqrtf(pt.x * pt.x + pt.z * pt.z));
}
static float fresnel(float cosi, float f0) { return f0 + (1.0f - f0) * powf(1.0f - clampf(cosi, 0.0f, 1.0f), 5.0f); }
static v3 glossy(v3 r, v3 n, float rough, uint32_t *s) {
    v3 g = add(r, scl(sphereDir(s), rough * rough * 1.2f));
    return dot(g, n) > 0 ? norm(g) : r;
}

static void radiance(const BRScene *s, const BREnv *e, const BRParams *p, v3 o, v3 d, uint32_t *rs,
                     float *outC, float *firstHit, v3 *firstColour) {
    v3 colour = splat(0), through = splat(1);
    float alpha = 1.0f;
    int transparent = p->transparent;
    int matteBefore = 0, inside = 0, anyMatte = 0, floorMirror = 0;
    int kind = p->kind;
    float radius = p->radius;
    v3 albedoF = vl(p->albedo);
    int surfaces = 0;
    for (int step = 0; step < 64 && surfaces < 8; step++) {
        Hit h = hitScene(s, p, o, d);
        if (step == 0) {
            firstHit[0] = h.n.x; firstHit[1] = h.n.y; firstHit[2] = h.n.z; firstHit[3] = h.kind == 0 ? 1e9f : h.t;
            *firstColour = h.kind == 1 ? surfaceColour(s, p, &h, albedoF) : splat(h.kind == 3 ? 0.5f : 1.0f);
        }
        if (inside && kind == BR_RESIN) {
            float sigma = 25.0f / radius;
            float ts = -logf(fmaxf(rnd(rs), 1e-7f)) / sigma;
            if (ts < h.t) {
                o = add(o, scl(d, ts));
                through = mul(through, add(scl(albedoF, 0.12f), scl(vsqrt(albedoF), 0.88f)));
                v3 ld; float pdf;
                v3 L = pickLight(e, p, rs, &ld, &pdf);
                if (pdf > 0) {
                    Hit out = hitModel(s, p, o, ld, INFINITY);
                    if (out.kind != 0) {
                        v3 exitP = add(add(o, scl(ld, out.t)), scl(ld, radius * 2e-4f));
                        Hit beyond = hitModel(s, p, exitP, ld, INFINITY);
                        if (beyond.kind == 0)
                            colour = add(colour, scl(mul(through, L), expf(-sigma * out.t) * 0.96f / (4.0f * PI * pdf)));
                    }
                }
                d = sphereDir(rs);
                matteBefore = 1;
                if (lum(through) < 0.02f) break;
                continue;
            }
        }
        surfaces++;
        anyMatte = anyMatte || matteBefore;
        if (h.kind == 0) {
            if (step == 0) {
                if (transparent) { outC[0] = outC[1] = outC[2] = outC[3] = 0; return; }
                colour = add(colour, vl(p->backdrop));
            } else {
                colour = add(colour, mul(through, floorMirror ? scl(vl(p->backdrop), 0.9f) : sky(e, p, d, !matteBefore && !anyMatte)));
            }
            break;
        }
        if (inside && kind == BR_GLASS) through = mul(through, vexp(scl(sub(splat(1), albedoF), -4.0f / radius * h.t)));
        v3 hp = add(o, scl(d, h.t));
        v3 n = h.n;
        v3 pt = add(hp, scl(n, radius * 2e-4f));
        if (h.kind == 2) {
            float f = fade(hp, p);
            if (step == 0 && transparent) {
                v3 ld; float pdf;
                pickLight(e, p, rs, &ld, &pdf);
                float shadow = (ld.y > 0 && lum(passes(s, p, pt, ld)) < 0.5f) ? 1.0f : 0.0f;
                v3 ad = cosineDir(n, rs);
                Hit occ = hitModel(s, p, pt, ad, radius * 2.0f);
                float ao = occ.kind != 0 ? 1.0f : 0.0f;
                outC[0] = outC[1] = outC[2] = 0; outC[3] = (0.55f * shadow + 0.35f * ao) * (1.0f - f);
                return;
            }
            colour = add(colour, scl(mul(through, vl(p->backdrop)), f));
            if (f >= 0.999f) break;
            through = scl(through, 1.0f - f);
            if (p->glossyFloor && rnd(rs) < fresnel(dot(vneg(d), n), 0.06f) + 0.1f) {
                d = glossy(reflect3(d, n), n, 0.12f, rs);
                matteBefore = 0;
                floorMirror = 1;
            } else {
                through = mul(through, vl(p->floorAlbedo));
                colour = add(colour, mul(through, envLight(s, e, p, pt, n, rs)));
                d = cosineDir(n, rs);
                matteBefore = 1;
            }
            o = pt;
        } else if (h.kind == 3) {
            through = mul(through, V(0.75f, 0.16f, 0.12f));
            colour = add(colour, mul(through, envLight(s, e, p, pt, n, rs)));
            d = cosineDir(n, rs);
            matteBefore = 1;
            o = pt;
        } else if (kind == BR_GLASS || kind == BR_RESIN) {
            float eta = h.front ? 1.0f / 1.5f : 1.5f;
            float cosi = dot(vneg(d), n);
            float F = fresnel(cosi, 0.04f);
            v3 t = refract3(d, n, eta);
            if (rnd(rs) < F || len(t) < 0.01f) {
                d = reflect3(d, n);
                o = pt;
            } else {
                d = norm(t);
                o = sub(hp, scl(n, radius * 2e-4f));
                inside = h.front;
            }
            if (!(kind == BR_RESIN && matteBefore && !h.front)) matteBefore = 0;
        } else {
            v3 alb = surfaceColour(s, p, &h, albedoF);
            n = shadingNormal(s, &h);
            float metal = p->metalness, rough = fmaxf(p->roughness, 0.02f);
            float F = fresnel(dot(vneg(d), n), 0.04f);
            float pSpec = mixf(F, 1.0f, metal);
            if (rnd(rs) < pSpec) {
                d = glossy(reflect3(d, n), n, rough, rs);
                through = mul(through, vmix(splat(1), alb, metal));
                matteBefore = rough >= 0.35f;
                if (matteBefore) colour = add(colour, mul(through, envLight(s, e, p, pt, n, rs)));
            } else {
                through = mul(through, alb);
                colour = add(colour, mul(through, envLight(s, e, p, pt, n, rs)));
                d = cosineDir(n, rs);
                matteBefore = 1;
            }
            o = pt;
        }
        if (surfaces >= 4) {
            float q = clampf(fmaxf(through.x, fmaxf(through.y, through.z)), 0.05f, 1.0f);
            if (rnd(rs) > q) break;
            through = scl(through, 1.0f / q);
        }
    }
    outC[0] = colour.x; outC[1] = colour.y; outC[2] = colour.z; outC[3] = alpha;
}

static void cameraRay(const BRCamera *c, const BRParams *p, float x, float y, uint32_t *rs, v3 *o, v3 *d) {
    float aspect = (float)c->width / (float)c->height;
    v3 right = vl(c->right), up = vl(c->up), fwd = vl(c->fwd);
    if (c->orthoHalf > 0) {
        *o = add(vl(c->pos), scl(add(scl(right, x * aspect), scl(up, y)), c->orthoHalf));
        *d = fwd;
    } else {
        *d = norm(add(fwd, scl(add(scl(right, x * aspect), scl(up, y)), c->tanHalfFov)));
        *o = vl(c->pos);
        if (rs && p->aperture > 0) {
            v3 focal = add(*o, scl(*d, p->focus / dot(*d, fwd)));
            float r = sqrtf(rnd(rs)) * p->aperture, a = 2.0f * PI * rnd(rs);
            *o = add(*o, scl(add(scl(right, cosf(a)), scl(up, sinf(a))), r));
            *d = norm(sub(focal, *o));
        }
    }
}

void br_trace_rows(const BRScene *s, const BREnv *e, const BRParams *p, const BRCamera *c,
                   int y0, int y1, uint32_t frame, int count, float *accum, float *gbuf, float *albedo) {
    int W = c->width;
    for (int gy = y0; gy < y1; gy++) for (int gx = 0; gx < W; gx++) {
        uint32_t rs = ((uint32_t)gx * 1973u + (uint32_t)gy * 9277u + frame * 26699u + p->seed * 7919u) | 1u;
        pcg(&rs);
        float sum[4] = { 0, 0, 0, 0 };
        for (int i = 0; i < count; i++) {
            float jx, jy;
            if (frame == 0 && i == 0) { jx = jy = 0.5f; } else { jx = rnd(&rs); jy = rnd(&rs); }
            float x = 2.0f * ((float)gx + jx) / (float)W - 1.0f;
            float y = 1.0f - 2.0f * ((float)gy + jy) / (float)c->height;
            v3 o, d;
            cameraRay(c, p, x, y, &rs, &o, &d);
            float first[4] = { 0, 1, 0, 1e9f }, col[4];
            v3 fc = splat(1);
            radiance(s, e, p, o, d, &rs, col, first, &fc);
            if (frame == 0 && i == 0) {
                memcpy(gbuf + (gy * W + gx) * 4, first, 16);
                float *a = albedo + (gy * W + gx) * 4; a[0] = fc.x; a[1] = fc.y; a[2] = fc.z; a[3] = 1;
            }
            for (int k = 0; k < 3; k++) sum[k] += fminf(isfinite(col[k]) ? col[k] : 0, 20.0f);
            sum[3] += col[3];
        }
        float *a = accum + (gy * W + gx) * 4;
        if (frame == 0) { a[0] = a[1] = a[2] = a[3] = 0; }
        for (int k = 0; k < 4; k++) a[k] += sum[k];
    }
}

void br_resolve_rows(const float *accum, float *out, int w, int y0, int y1, uint32_t frames) {
    float k = 1.0f / (float)(frames ? frames : 1);
    for (int i = y0 * w * 4; i < y1 * w * 4; i++) out[i] = accum[i] * k;
}

void br_atrous_rows(const float *src, float *dst, const float *gbuf, const float *albedo,
                    int w, int h, int step, int y0, int y1) {
    static const float k[5] = { 1.0f / 16, 1.0f / 4, 3.0f / 8, 1.0f / 4, 1.0f / 16 };
    for (int gy = y0; gy < y1; gy++) for (int gx = 0; gx < w; gx++) {
        int i0 = gy * w + gx;
        const float *c0 = src + i0 * 4, *g0 = gbuf + i0 * 4;
        v3 a0 = vl(albedo + i0 * 4);
        float l0 = lum(vl(c0));
        float sigmaL = 0.6f * (l0 + 0.03f) / sqrtf((float)step);
        float sum[4] = { 0, 0, 0, 0 }, wsum = 0;
        for (int j = -2; j <= 2; j++) for (int i = -2; i <= 2; i++) {
            int qx = gx + i * step, qy = gy + j * step;
            if (qx < 0 || qy < 0 || qx >= w || qy >= h) continue;
            int q = qy * w + qx;
            const float *c = src + q * 4, *g = gbuf + q * 4;
            float wn = powf(fmaxf(g0[0] * g[0] + g0[1] * g[1] + g0[2] * g[2], 0.0f), 32.0f);
            float wz = expf(-fabsf(g0[3] - g[3]) / (0.02f * fminf(g0[3], 1e6f) + 1e-4f));
            if (g0[3] > 1e8f && g[3] > 1e8f) { wn = 1; wz = 1; }
            float wl = expf(-fabsf(lum(vl(c)) - l0) / sigmaL);
            float wa = expf(-len(sub(vl(albedo + q * 4), a0)) * 12.0f);
            float wt = k[i + 2] * k[j + 2] * wn * wz * wl * wa;
            for (int m = 0; m < 4; m++) sum[m] += c[m] * wt;
            wsum += wt;
        }
        float *o = dst + i0 * 4;
        for (int m = 0; m < 4; m++) o[m] = wsum > 0 ? sum[m] / wsum : c0[m];
    }
}

static float aces1(float x) { return clampf((x * (2.51f * x + 0.03f)) / (x * (2.43f * x + 0.59f) + 0.14f), 0.0f, 1.0f); }
static inline uint8_t byte(float x) { return (uint8_t)(clampf(x, 0, 1) * 255.0f + 0.5f); }

void br_finish_rows(const float *accum, const float *denoised, uint8_t *out, int w, int y0, int y1,
                    uint32_t frames, float blend, int transparent) {
    float k = 1.0f / (float)(frames ? frames : 1);
    for (int i = y0 * w; i < y1 * w; i++) {
        float c[4];
        for (int m = 0; m < 4; m++) {
            float raw = accum[i * 4 + m] * k;
            c[m] = blend > 0 ? mixf(raw, denoised[i * 4 + m], blend) : raw;
        }
        float a = clampf(c[3], 0, 1);
        uint8_t *o = out + i * 4;
        if (!transparent) {
            for (int m = 0; m < 3; m++) o[m] = byte(lin2srgb(aces1(c[m])));
            o[3] = 255;
        } else {
            for (int m = 0; m < 3; m++) o[m] = byte(a > 1e-4f ? lin2srgb(aces1(c[m] / a)) : 0);   // straight alpha
            o[3] = byte(a);
        }
    }
}

// MARK: SceneKit looks

static v3 irradiance(const BREnv *e, const BRParams *p, v3 n) {
    float u, v;
    if (p->tune[T_IBL_FLIP] > 0.5f) n.x = -n.x;
    envUV(n, p->envRotation + p->tune[T_IBL_ROT], p->tune[T_IBL_LIFT], &u, &v);
    return bilinear(e->irr, IRR_W, IRR_H, u, v);
}
static v3 prefiltered(const BREnv *e, const BRParams *p, v3 r, float rough) {
    float u, v;
    if (p->tune[T_IBL_FLIP] > 0.5f) r.x = -r.x;
    envUV(r, p->envRotation + p->tune[T_IBL_ROT], p->tune[T_IBL_LIFT], &u, &v);
    float lvl = rough / 0.2f - 1.0f;
    if (lvl <= -1) return bilinear(e->rgb, e->w, e->h, u, v);
    if (lvl < 0) return vmix(bilinear(e->rgb, e->w, e->h, u, v), bilinear(e->spec[0], SPEC_W, SPEC_H, u, v), lvl + 1);
    int l0 = (int)lvl; if (l0 >= SPEC_LEVELS - 1) return bilinear(e->spec[SPEC_LEVELS - 1], SPEC_W, SPEC_H, u, v);
    float f = lvl - l0;
    return vmix(bilinear(e->spec[l0], SPEC_W, SPEC_H, u, v), bilinear(e->spec[l0 + 1], SPEC_W, SPEC_H, u, v), f);
}
// Split-sum environment BRDF, Karis' analytic fit.
static void envBRDF(float rough, float NdV, float *A, float *B) {
    float r0 = rough * -1 + 1, r1 = rough * -0.0275f + 0.0425f, r2 = rough * -0.572f + 1.04f, r3 = rough * 0.022f - 0.04f;
    float a004 = fminf(r0 * r0, exp2f(-9.28f * NdV)) * r0 + r1;
    *A = a004 * -1.04f + r2; *B = a004 * 1.04f + r3;
}

/// Fraction of hemisphere rays from pt that hit the model within dist.
static float occlusion(const BRScene *s, const BRParams *p, v3 pt, v3 n, float dist, int rays, uint32_t *rs) {
    if (rays <= 0) return 0;
    int hit = 0;
    for (int i = 0; i < rays; i++) {
        v3 d = cosineDir(n, rs);
        float t, u, v; int prim;
        if (intersect(s, pt, d, p->radius * 1e-4f, dist, p->section, 1, &t, &prim, &u, &v)) hit++;
    }
    return (float)hit / rays;
}

/// How much the key light is blocked at pt: 0 lit, 1 fully shadowed (soft).
static float keyShadow(const BRScene *s, const BRParams *p, v3 pt, int rays, uint32_t *rs) {
    if (!p->keyShadow || p->lightCount < 1 || rays <= 0) return 0;
    v3 L = norm(vneg(vl(p->lights[0])));
    float cone = p->tune[T_SHADOW_SOFT] * p->shadowRadius;
    int hit = 0;
    for (int i = 0; i < rays; i++) {
        v3 d = L;
        if (cone > 0) {
            float r = sqrtf(rnd(rs)) * cone, a = 2 * PI * rnd(rs);
            d = basisDir(L, r * cosf(a), r * sinf(a), 1.0f);
        }
        float t, u, v; int prim;
        if (intersect(s, pt, d, p->radius * 1e-4f, INFINITY, p->section, 1, &t, &prim, &u, &v)) hit++;
    }
    return (float)hit / rays;
}

/// A SceneKit-lit surface point: albedo, normal n, view direction toward the eye V.
static v3 litSurface(const BRScene *s, const BREnv *e, const BRParams *p, v3 pt, v3 n, v3 Vw, v3 alb,
                     float rough, float metal, float ao, float shadow, uint32_t *rs) {
    const float *T = p->tune;
    if (p->look == BR_FAST) {
        v3 c = scl(alb, p->ambient * T[T_FAST_AMBIENT]);
        float exponent = fmaxf(p->shininess * T[T_FAST_EXP], 1.0f);
        for (int i = 0; i < p->lightCount; i++) {
            v3 L = norm(vneg(vl(p->lights[i])));
            float nl = dot(n, L);
            if (nl <= 0) continue;
            float I = p->lights[i][3];
            c = add(c, scl(alb, I * nl * T[T_FAST_DIFFUSE]));
            v3 H = norm(add(L, Vw));
            float sp = powf(fmaxf(dot(n, H), 0), exponent);
            c = add(c, splat(p->specular * sp * I * T[T_FAST_SPEC]));
        }
        return c;
    }
    float NdV = fmaxf(dot(n, Vw), 1e-4f);
    v3 F0 = vmix(splat(0.04f), alb, metal);
    v3 diffuseColour = scl(alb, 1.0f - metal);
    float a = fmaxf(rough * rough, 0.002f), a2 = a * a;
    float k = (rough + 1) * (rough + 1) / 8;
    v3 c = splat(0);
    for (int i = 0; i < p->lightCount; i++) {
        v3 L = norm(vneg(vl(p->lights[i])));
        float NdL = dot(n, L);
        if (NdL <= 0) continue;
        float I = p->lights[i][3] * T[T_DIRECT];
        if (i == 0) I *= 1.0f - clampf(shadow * T[T_SHADOW_MODEL], 0, 1);
        if (I <= 0) continue;
        v3 H = norm(add(L, Vw));
        float NdH = fmaxf(dot(n, H), 0), VdH = fmaxf(dot(Vw, H), 0);
        float dd = NdH * NdH * (a2 - 1) + 1;
        float D = a2 / (PI * dd * dd);
        float G = (NdV / (NdV * (1 - k) + k)) * (NdL / (NdL * (1 - k) + k));
        float fw = powf(1 - VdH, 5);
        v3 F = add(F0, scl(sub(splat(1), F0), fw));
        v3 spec = scl(F, D * G / (4 * NdV * NdL + 1e-4f) * T[T_SPEC_DIRECT]);
        v3 kd = mul(sub(splat(1), F), splat(1));
        c = add(c, scl(add(mul(kd, diffuseColour), scl(spec, PI)), I * NdL));
    }
    float ibl = p->iblIntensity * T[T_IBL];
    float A, B; envBRDF(rough, NdV, &A, &B);
    v3 R = reflect3(vneg(Vw), n);
    v3 specIBL = mul(prefiltered(e, p, R, rough), add(scl(F0, A), splat(B)));
    v3 diffIBL = mul(diffuseColour, irradiance(e, p, n));
    float occ = clampf(1.0f - ao * T[T_AO], 0, 1);
    float specOcc = 1.0f - (1.0f - occ) * T[T_AO_SPEC];
    float specGain = T[T_SPEC] * (1.0f + (T[T_METAL_SPEC] - 1.0f) * metal);
    c = add(c, scl(add(scl(diffIBL, T[T_IBL_DIFFUSE] * occ), scl(specIBL, specGain * specOcc)), ibl));
    return c;
}

/// One camera ray in a SceneKit look: premultiplied linear colour, and the model's depth.
static void shadeRay(const BRScene *s, const BREnv *e, const BRParams *p, const BRCamera *cam, v3 o, v3 d,
                     uint32_t *rs, float *out, float *depth, int aoRays, int shadowRays) {
    const float *T = p->tune;
    v3 bg = vl(p->background);
    float floorY = p->floorY - p->radius * 0.002f;
    int pbr = p->look != BR_FAST;
    float layerAlpha = 1;                      // what still shows through the layers so far
    v3 acc = splat(0);
    float accA = 0;
    *depth = 1e30f;
    v3 fwd = vl(cam->fwd);
    for (int layer = 0; layer < 6; layer++) {
        Hit h = hitModel(s, p, o, d, INFINITY);
        int floorHit = 0; float tf = INFINITY;
        if (pbr && !p->transparent && d.y < 0) { tf = (floorY - o.y) / d.y; if (tf > p->radius * 1e-4f && tf < h.t) floorHit = 1; }
        if (!floorHit && h.kind == 0) {
            if (!p->transparent) { acc = add(acc, scl(bg, layerAlpha)); accA += layerAlpha; }
            break;
        }
        if (floorHit) {
            v3 hp = add(o, scl(d, tf));
            v3 pt = add(hp, V(0, p->radius * 2e-4f, 0));
            float shadow = keyShadow(s, p, pt, shadowRays, rs);
            float ao = occlusion(s, p, pt, V(0, 1, 0), p->radius * T[T_AO_FLOOR_RADIUS], aoRays, rs);
            float dark = clampf(shadow * p->shadowAlpha * T[T_SHADOW_FLOOR] + ao * T[T_FLOOR_AO] * 0.5f, 0, 1);
            if (p->transparent) {
                acc = add(acc, splat(0));
                accA += layerAlpha * dark;
                break;
            }
            if (!p->lightBackdrop && !p->glossyFloor) {   // shadow only, on the background
                acc = add(acc, scl(bg, layerAlpha * (1 - dark)));
                accA += layerAlpha;
                break;
            }
            // A floor that melts into the backdrop.
            v3 fa = splat(srgb2lin(p->lightBackdrop ? T[T_FLOOR_ALBEDO_LIGHT] : T[T_FLOOR_ALBEDO_DARK]));
            v3 c = litSurface(s, e, p, pt, V(0, 1, 0), vneg(d), fa, 1.0f, 0.0f, ao * 0.5f, shadow, rs);
            c = scl(c, T[T_FLOOR_LIGHT]);
            if (p->glossyFloor) {
                // The model reflected, fading with its height above the floor.
                v3 rd = reflect3(d, V(0, 1, 0));
                Hit rh = hitModel(s, p, pt, rd, INFINITY);
                if (rh.kind) {
                    v3 rp = add(pt, scl(rd, rh.t));
                    float fall = 1 - clampf((rp.y - floorY) / (p->radius * 0.6f), 0, 1);
                    v3 rn = rh.kind == 1 ? shadingNormal(s, &rh) : rh.n;
                    v3 ralb = surfaceColour(s, p, &rh, vl(p->albedo));
                    v3 rc = litSurface(s, e, p, rp, rn, vneg(rd), ralb, p->roughness, p->metalness, 0, 0, rs);
                    c = vmix(c, rc, T[T_GLOSS_REFLECT] * fall);
                }
            }
            float dist = tf * (cam->orthoHalf > 0 ? 1 : dot(d, fwd));
            float fs = p->homeDistance + p->radius * T[T_FOG_START], fe = p->homeDistance + p->radius * T[T_FOG_END];
            float fog = clampf((dist - fs) / (fe - fs), 0, 1);
            c = vmix(c, bg, fog);
            acc = add(acc, scl(c, layerAlpha)); accA += layerAlpha;
            break;
        }
        v3 hp = add(o, scl(d, h.t));
        if (layer == 0) *depth = cam->orthoHalf > 0 ? dot(sub(hp, vl(cam->pos)), fwd) : h.t * dot(d, fwd);
        v3 n = h.kind == 1 ? shadingNormal(s, &h) : h.n;
        v3 pt = add(hp, scl(h.n, p->radius * 2e-4f));
        v3 alb = surfaceColour(s, p, &h, vl(p->albedo));
        float ao = pbr ? occlusion(s, p, pt, n, p->radius * T[T_AO_RADIUS], aoRays, rs) : 0;
        float shadow = pbr ? keyShadow(s, p, pt, shadowRays, rs) : 0;
        v3 c = litSurface(s, e, p, pt, n, vneg(d), alb, p->roughness, p->metalness, ao, shadow, rs);
        float opacity = surfaceAlpha(s, p, &h);
        if (pbr && p->kind != BR_OPAQUE) {
            float t0 = p->kind == BR_GLASS ? T[T_GLASS_OPACITY] : T[T_RESIN_OPACITY];
            float cosv = clampf(dot(n, vneg(d)), 0, 1);
            opacity = t0 + (1 - t0) * powf(1 - cosv, T[T_FRESNEL_EXP]);
        }
        acc = add(acc, scl(c, layerAlpha * opacity));
        accA += layerAlpha * opacity;
        layerAlpha *= 1 - opacity;
        if (layerAlpha < 0.01f) break;
        o = sub(hp, scl(h.n, p->radius * 2e-4f));     // carry on through (no bending, as SceneKit)
    }
    out[0] = acc.x * T[T_EXPOSURE]; out[1] = acc.y * T[T_EXPOSURE]; out[2] = acc.z * T[T_EXPOSURE]; out[3] = accA;
}

void br_shade_rows(const BRScene *s, const BREnv *e, const BRParams *p, const BRCamera *c,
                   int y0, int y1, float *rgba, float *depth) {
    int W = c->width, spp = p->samples > 0 ? p->samples : 1;
    int side = (int)ceilf(sqrtf((float)spp));
    int aoTotal = (int)p->tune[T_AO_RAYS], shTotal = (int)p->tune[T_SHADOW_RAYS];
    int aoRays = (aoTotal + spp - 1) / spp, shRays = (shTotal + spp - 1) / spp;
    for (int gy = y0; gy < y1; gy++) for (int gx = 0; gx < W; gx++) {
        uint32_t rs = ((uint32_t)gx * 1973u + (uint32_t)gy * 9277u + p->seed * 26699u) | 1u;
        pcg(&rs);
        float sum[4] = { 0, 0, 0, 0 }, dmin = 1e30f;
        for (int i = 0; i < spp; i++) {
            // Stratified positions in the pixel; the first sample at the centre (depth).
            float jx = 0.5f, jy = 0.5f;
            if (spp > 1) { jx = ((i % side) + rnd(&rs)) / side; jy = ((i / side % side) + rnd(&rs)) / side; }
            float x = 2.0f * ((float)gx + jx) / (float)W - 1.0f;
            float y = 1.0f - 2.0f * ((float)gy + jy) / (float)c->height;
            v3 o, d;
            cameraRay(c, p, x, y, NULL, &o, &d);
            float col[4], dep;
            shadeRay(s, e, p, c, o, d, &rs, col, &dep, aoRays, shRays);
            for (int k = 0; k < 4; k++) sum[k] += col[k];
            if (dep < dmin) dmin = dep;
        }
        float *o = rgba + (gy * W + gx) * 4;
        for (int k = 0; k < 4; k++) o[k] = sum[k] / spp;
        if (depth) depth[gy * W + gx] = dmin;
    }
}

// MARK: Edge lines

static int project(const BRCamera *c, v3 p, float *x, float *y, float *z) {
    v3 rel = sub(p, vl(c->pos));
    float aspect = (float)c->width / (float)c->height;
    float zz = dot(rel, vl(c->fwd));
    float px, py;
    if (c->orthoHalf > 0) {
        px = dot(rel, vl(c->right)) / (c->orthoHalf * aspect);
        py = dot(rel, vl(c->up)) / c->orthoHalf;
    } else {
        if (zz <= 1e-6f) return 0;
        px = dot(rel, vl(c->right)) / zz / (c->tanHalfFov * aspect);
        py = dot(rel, vl(c->up)) / zz / c->tanHalfFov;
    }
    *x = (px + 1) * 0.5f * c->width; *y = (1 - py) * 0.5f * c->height; *z = zz;
    return 1;
}

void br_draw_lines(float *rgba, const float *depth, const BRCamera *c, const float *seg, int count,
                   const float colour[4], const float section[4], float tolerance, float width) {
    int W = c->width, H = c->height;
    float hw = fmaxf(width, 0.5f) * 0.5f;
    float *cov = calloc((size_t)W * H, sizeof(float));
    for (int i = 0; i < count; i++) {
        v3 a = vl(seg + i * 6), b = vl(seg + i * 6 + 3);
        if (section && section[3] > 0.5f) {       // clip away the cut half
            v3 n = vl(section);
            float da = dot(a, n), db = dot(b, n);
            if (da > 0 && db > 0) continue;
            if (da > 0) a = add(a, scl(sub(b, a), da / (da - db)));
            else if (db > 0) b = add(b, scl(sub(a, b), db / (db - da)));
        }
        float ax, ay, az, bx, by, bz;
        if (!project(c, a, &ax, &ay, &az) || !project(c, b, &bx, &by, &bz)) continue;
        float dx = bx - ax, dy = by - ay, L2 = dx * dx + dy * dy;
        int steps = (int)ceilf(sqrtf(L2)) + 1;
        int r = (int)ceilf(hw) + 1;
        for (int k = 0; k <= steps; k++) {
            float t0 = (float)k / steps;
            int cx = (int)floorf(ax + dx * t0), cy = (int)floorf(ay + dy * t0);
            for (int yy = cy - r; yy <= cy + r; yy++) for (int xx = cx - r; xx <= cx + r; xx++) {
                if (xx < 0 || yy < 0 || xx >= W || yy >= H) continue;
                float qx = xx + 0.5f - ax, qy = yy + 0.5f - ay;
                float t = L2 > 0 ? clampf((qx * dx + qy * dy) / L2, 0, 1) : 0;
                float ex = qx - dx * t, ey = qy - dy * t;
                float cv = clampf(hw + 0.5f - sqrtf(ex * ex + ey * ey), 0, 1);
                if (cv <= cov[yy * W + xx]) continue;
                float pz = az + (bz - az) * t;
                if (pz > depth[yy * W + xx] + tolerance) continue;
                cov[yy * W + xx] = cv;
            }
        }
    }
    for (int i = 0; i < W * H; i++) {
        if (cov[i] <= 0) continue;
        float *o = rgba + i * 4;
        float aa = colour[3] * cov[i];
        for (int m = 0; m < 3; m++) o[m] = o[m] * (1 - aa) + colour[m] * aa;
        o[3] = o[3] * (1 - aa) + aa;
    }
    free(cov);
}

void br_to_srgb8(const float *rgba, uint8_t *out, int count) {
    for (int i = 0; i < count; i++) {
        const float *c = rgba + i * 4;
        float a = clampf(c[3], 0, 1);
        uint8_t *o = out + i * 4;
        for (int m = 0; m < 3; m++) o[m] = byte(a > 1e-4f ? lin2srgb(clampf(c[m] / a, 0, 1)) : 0);
        o[3] = byte(a);
    }
}


// MARK: Resizing pictures

typedef struct { int first, count; float *w; } Taps;

/// For each output position, which input samples it takes and how much of each.
static Taps *resizeTaps(int src, int dst) {
    Taps *t = calloc(dst, sizeof(Taps));
    double scale = (double)dst / src, support = 3.0 * (scale < 1 ? 1 / scale : 1);
    double k = scale < 1 ? scale : 1;
    for (int i = 0; i < dst; i++) {
        double centre = (i + 0.5) / scale - 0.5;
        int a = (int)floor(centre - support) + 1, b = (int)floor(centre + support);
        if (a < 0) a = 0; if (b > src - 1) b = src - 1;
        int n = b - a + 1; if (n < 1) { n = 1; a = a > src - 1 ? src - 1 : a; }
        t[i].first = a; t[i].count = n; t[i].w = malloc(sizeof(float) * n);
        double sum = 0;
        for (int j = 0; j < n; j++) {
            double x = (a + j - centre) * k, w;
            if (fabs(x) < 1e-6) w = 1;
            else if (fabs(x) >= 3) w = 0;
            else w = 3 * sin(M_PI * x) * sin(M_PI * x / 3) / (M_PI * M_PI * x * x);
            t[i].w[j] = (float)w; sum += w;
        }
        for (int j = 0; j < n; j++) t[i].w[j] = (float)(t[i].w[j] / (sum != 0 ? sum : 1));
    }
    return t;
}

static void freeTaps(Taps *t, int n) { for (int i = 0; i < n; i++) free(t[i].w); free(t); }

void br_resize_rgba8(const uint8_t *src, int sw, int sh, uint8_t *dst, int dw, int dh) {
    if (sw < 1 || sh < 1 || dw < 1 || dh < 1) return;
    // Premultiplied, in sRGB values: CoreGraphics scales that way, so the Mac's pictures do too.
    float *in = malloc(sizeof(float) * 4 * sw * sh);
    for (int i = 0; i < sw * sh; i++) {
        float a = src[i * 4 + 3] / 255.0f;
        for (int c = 0; c < 3; c++) in[i * 4 + c] = src[i * 4 + c] / 255.0f * a;
        in[i * 4 + 3] = a;
    }
    // Across, then down.
    Taps *tx = resizeTaps(sw, dw), *ty = resizeTaps(sh, dh);
    float *mid = malloc(sizeof(float) * 4 * dw * sh);
    for (int y = 0; y < sh; y++) for (int x = 0; x < dw; x++) {
        float acc[4] = {0, 0, 0, 0};
        const Taps *t = &tx[x];
        for (int j = 0; j < t->count; j++) {
            const float *p = in + (y * sw + t->first + j) * 4;
            for (int c = 0; c < 4; c++) acc[c] += p[c] * t->w[j];
        }
        memcpy(mid + (y * dw + x) * 4, acc, sizeof acc);
    }
    for (int y = 0; y < dh; y++) for (int x = 0; x < dw; x++) {
        float acc[4] = {0, 0, 0, 0};
        const Taps *t = &ty[y];
        for (int j = 0; j < t->count; j++) {
            const float *p = mid + ((t->first + j) * dw + x) * 4;
            for (int c = 0; c < 4; c++) acc[c] += p[c] * t->w[j];
        }
        float a = clampf(acc[3], 0, 1);
        uint8_t *o = dst + (y * dw + x) * 4;
        for (int c = 0; c < 3; c++) {
            float v = a > 1e-5f ? clampf(acc[c] / a, 0, 1) : 0;
            o[c] = (uint8_t)(v * 255.0f + 0.5f);
        }
        o[3] = (uint8_t)(a * 255.0f + 0.5f);
    }
    free(in); free(mid); freeTaps(tx, dw); freeTaps(ty, dh);
}
