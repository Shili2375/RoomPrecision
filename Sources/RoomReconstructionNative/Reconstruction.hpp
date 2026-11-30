#pragma once

#include "RoomReconstructionNative.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <string>
#include <unordered_map>
#include <vector>

namespace rp {

struct Vec {
    float x = 0, y = 0, z = 0;
    Vec operator+(Vec b) const { return {x+b.x, y+b.y, z+b.z}; }
    Vec operator-(Vec b) const { return {x-b.x, y-b.y, z-b.z}; }
    Vec operator*(float s) const { return {x*s, y*s, z*s}; }
    Vec &operator+=(Vec b) { x += b.x; y += b.y; z += b.z; return *this; }
};
inline float dot(Vec a, Vec b) { return a.x*b.x+a.y*b.y+a.z*b.z; }
inline Vec cross(Vec a, Vec b) { return {a.y*b.z-a.z*b.y, a.z*b.x-a.x*b.z, a.x*b.y-a.y*b.x}; }
inline float norm(Vec a) { return std::sqrt(dot(a, a)); }
inline Vec unit(Vec a) { float n = norm(a); return n > 1e-9f ? a*(1/n) : Vec{}; }
inline bool finite(Vec p) { return std::isfinite(p.x) && std::isfinite(p.y) && std::isfinite(p.z); }
inline Vec minimum(Vec a, Vec b) { return {std::min(a.x,b.x), std::min(a.y,b.y), std::min(a.z,b.z)}; }
inline Vec maximum(Vec a, Vec b) { return {std::max(a.x,b.x), std::max(a.y,b.y), std::max(a.z,b.z)}; }

struct Face {
    std::array<uint32_t, 3> v;
    uint8_t kind;
};
struct Mesh {
    std::vector<Vec> points;
    std::vector<Face> faces;
};
struct Bounds {
    Vec low, high;
    explicit Bounds(Vec p) : low(p), high(p) {}
    void add(Vec p) { low = minimum(low,p); high = maximum(high,p); }
};
struct SurfaceInfo {
    Vec center, normal;
    float area;
};
inline SurfaceInfo surfaceInfo(const Mesh &mesh, const Face &f) {
    const Vec a = mesh.points[f.v[0]], b = mesh.points[f.v[1]], c = mesh.points[f.v[2]];
    const Vec n = cross(b-a,c-a);
    const float length = norm(n);
    return {(a+b+c)*(1.f/3), length > 1e-9f ? n*(1/length) : Vec{}, length*.5f};
}
inline bool structural(uint8_t kind) { return kind >= 1 && kind <= 3; }

struct Cell {
    int x, y, z;
    bool operator==(const Cell &b) const { return x == b.x && y == b.y && z == b.z; }
};
struct CellHash {
    size_t operator()(const Cell &k) const {
        return (uint64_t(uint32_t(k.x))*73856093u) ^
               (uint64_t(uint32_t(k.y))*19349663u) ^ (uint64_t(uint32_t(k.z))*83492791u);
    }
};
inline Cell cellOf(Vec p, float scale) {
    return {int(std::floor(p.x*scale)), int(std::floor(p.y*scale)), int(std::floor(p.z*scale))};
}
using EdgeKey = uint64_t;
inline EdgeKey edgeKey(uint32_t a, uint32_t b) { return (uint64_t(std::min(a,b))<<32) | std::max(a,b); }
struct Incident {
    uint32_t first, second;
    uint32_t a, b, count;
};
using Edges = std::unordered_map<EdgeKey, Incident>;
Edges meshEdges(const Mesh &mesh);

struct Projection {
    float u, v, depth;
};
struct Frame {
    Vec right, down, forward, origin;
    float fx, fy, cx, cy;
    int width, height, dw, dh, cw, ch;
    std::vector<float> depth;
    std::vector<uint8_t> color;
    float exposure = 1;
    bool project(Vec point, Projection &p) const;
    bool observedDepth(const Projection &p, float &z) const;
    float visible(Vec p, Vec n, Projection &projected) const;
    Vec rgb(const Projection &p) const;
};

struct PackedMesh {
    std::vector<float> positions;
    std::vector<uint32_t> indices;
    std::vector<uint8_t> classes;
    void assign(const Mesh &mesh);
    RPRMesh view() const;
};
struct Texture {
    std::vector<float> uv;
    std::vector<uint8_t> valid, pixels;
    uint32_t width = 0, height = 0;
    const char *status = "not_requested";
};

Mesh optimize(RPRMesh raw, const std::vector<Frame> &frames, RPRStats &stats, std::vector<Vec> &gaps);
Mesh validatedTSDF(RPRMesh raw, RPRStats &stats, std::vector<Vec> &gaps);
Mesh extractStructure(const Mesh &mesh, std::vector<RPRInstance> &instances);
Texture bake(const Mesh &mesh, std::vector<Frame> &frames, uint32_t resolution, RPRStats &stats);

} // namespace rp
