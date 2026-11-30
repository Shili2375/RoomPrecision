#include "Reconstruction.hpp"
#include <stdexcept>
#include <utility>

using namespace rp;

struct RPRContext {
    std::vector<Frame> frames;
    PackedMesh surface, structure;
    Texture texture;
    RPRStats stats{};
    std::vector<float> gaps;
    std::vector<RPRInstance> instances;
    std::string error;
    size_t frameBytes = 0;
};

bool Frame::project(Vec point, Projection &p) const {
    const Vec local = point-origin;
    const float z = dot(forward,local);
    if (z < .24f || z > 4.15f) return false;
    const float u = cx+fx*dot(right,local)/z, v = cy+fy*dot(down,local)/z;
    if (u < 0 || v < 0 || u >= width-1 || v >= height-1) return false;
    p = {u,v,z};
    return true;
}

bool Frame::observedDepth(const Projection &p, float &z) const {
    const float x = (p.u+.5f)*dw/width-.5f, y = (p.v+.5f)*dh/height-.5f;
    if (x < 0 || x >= dw-1 || y < 0 || y >= dh-1) return false;
    const int ix = int(x), iy = int(y), index = iy*dw+ix;
    const float a = x-ix, b = y-iy;
    const float depths[] = {depth[index], depth[index+1], depth[index+dw], depth[index+dw+1]};
    const float weights[] = {(1-a)*(1-b),a*(1-b),(1-a)*b,a*b};
    int valid = 0;
    float low = 10, high = 0, sum = 0, weight = 0;
    for (int i=0; i<4; ++i) {
        if (depths[i] <= 0) continue;
        ++valid;
        low = std::min(low,depths[i]);
        high = std::max(high,depths[i]);
        sum += weights[i]*depths[i];
        weight += weights[i];
    }
    if (valid < 3 || weight < .6f || high-low > .022f+.016f*low) return false;
    z = sum/weight;
    return true;
}

float Frame::visible(Vec point, Vec normal, Projection &p) const {
    if (color.empty() || !project(point,p)) return 0;
    const float incidence = std::abs(dot(normal,unit(origin-point)));
    if (incidence < .25f) return 0;
    float z;
    if (!observedDepth(p,z)) return 0;
    // Closer depth shadows the mesh; farther depth can expose a false surface.
    const float error = std::abs(z-p.depth);
    const float limit = .021f+.012f*p.depth;
    if (error > limit) return 0;
    const float margin = std::min({p.u, p.v, width-p.u-1, height-p.v-1});
    const float border = std::clamp(margin/(.07f*std::min(width,height)),0.f,1.f);
    return incidence*incidence*border*(1.f-.72f*error/limit)/(.5f+p.depth*p.depth);
}

Vec Frame::rgb(const Projection &p) const {
    static const auto linear = [] {
        std::array<float,256> values{};
        for (size_t i=0;i<values.size();++i) {
            const float x = float(i)/255;
            values[i] = x <= .04045f ? x/12.92f : std::pow((x+.055f)/1.055f,2.4f);
        }
        return values;
    }();
    const float u = std::clamp((p.u+.5f)*cw/width-.5f,0.f,float(cw-1));
    const float v = std::clamp((p.v+.5f)*ch/height-.5f,0.f,float(ch-1));
    const int i = int(u), j = int(v), i1 = std::min(i+1,cw-1), j1 = std::min(j+1,ch-1);
    const float a = u-i, b = v-j;
    const auto pixel = [&](int x,int y) -> Vec {
        const auto at = (y*cw+x)*4;
        return {linear[color[at]],linear[color[at+1]],linear[color[at+2]]};
    };
    return pixel(i,j)*((1-a)*(1-b))+pixel(i1,j)*(a*(1-b))+pixel(i,j1)*((1-a)*b)+pixel(i1,j1)*(a*b);
}

void PackedMesh::assign(const Mesh &mesh) {
    positions.clear();
    indices.clear();
    classes.clear();
    positions.reserve(mesh.points.size()*3);
    indices.reserve(mesh.faces.size()*3);
    classes.reserve(mesh.faces.size());
    for (Vec p : mesh.points) positions.insert(positions.end(), {p.x,p.y,p.z});
    for (const Face &f : mesh.faces) {
        indices.insert(indices.end(), f.v.begin(), f.v.end());
        classes.push_back(f.kind);
    }
}

RPRMesh PackedMesh::view() const {
    return {positions.data(), indices.data(), classes.data(), positions.size()/3, classes.size()};
}

RPRContext *rpr_create(void) {
    try { return new RPRContext; }
    catch (...) { return nullptr; }
}
void rpr_destroy(RPRContext *c) { delete c; }
const char *rpr_error(const RPRContext *c) { return c ? c->error.c_str() : "Allocation failed"; }

int rpr_add_frame(RPRContext *c, const double *pose, const double *k, uint32_t iw, uint32_t ih,
                  const float *depth, const uint8_t *confidence, uint32_t dw, uint32_t dh,
                  const uint8_t *rgba, uint32_t cw, uint32_t ch) {
    if (!c) return 0;
    try {
        constexpr size_t budget = 120*1024*1024;
        if (!pose || !k || !depth || !confidence || iw < 2 || ih < 2 || iw > 8192 || ih > 8192 ||
            dw < 2 || dh < 2 || dw > 512 || dh > 512 || cw > 1280 || ch > 1280 ||
            (rgba ? (cw < 2 || ch < 2) : (cw || ch)) || c->frames.size() >= 96) {
            throw std::runtime_error("Invalid RGB-D frame dimensions or capture budget");
        }
        const size_t pixels = size_t(dw)*dh, colorBytes = size_t(cw)*ch*4;
        if (c->frameBytes+pixels*sizeof(float)+colorBytes > budget) throw std::runtime_error("RGB-D memory budget reached");
        for (size_t i=0;i<16;++i) if (!std::isfinite(pose[i])) throw std::runtime_error("Invalid camera pose");
        for (size_t i=0;i<4;++i) if (!std::isfinite(k[i])) throw std::runtime_error("Invalid camera intrinsics");
        const auto axis = [&](int i, float scale) -> Vec {
            return {float(pose[i])*scale,float(pose[i+1])*scale,float(pose[i+2])*scale};
        };
        Frame f{};
        f.right = axis(0,1); f.down = axis(4,-1); f.forward = axis(8,-1); f.origin = axis(12,1);
        if (std::abs(dot(cross(f.right,f.down),f.forward)-1) > .001f ||
            std::abs(norm(f.right)-1) > .001f || std::abs(norm(f.down)-1) > .001f ||
            std::abs(norm(f.forward)-1) > .001f || norm(f.origin) > 250 ||
            std::abs(pose[15]-1) > .0001 || std::abs(pose[3])+std::abs(pose[7])+std::abs(pose[11]) > .0001 ||
            k[0] <= 0 || k[1] <= 0 || k[0] > 32768 || k[1] > 32768) {
            throw std::runtime_error("Non-rigid pose or invalid camera intrinsics");
        }
        f.fx = float(k[0]); f.fy = float(k[1]); f.cx = float(k[2]); f.cy = float(k[3]);
        f.width = iw; f.height = ih; f.dw = dw; f.dh = dh; f.cw = cw; f.ch = ch;
        f.depth.resize(pixels);
        for (size_t i=0;i<pixels;++i) {
            f.depth[i] = confidence[i] == 2 && depth[i] >= .24f && depth[i] <= 4.15f ? depth[i] : 0;
        }
        if (rgba) f.color.assign(rgba,rgba+colorBytes);
        c->frames.push_back(std::move(f));
        c->frameBytes += pixels*sizeof(float)+colorBytes;
        return 1;
    } catch (const std::exception &e) {
        c->error = e.what();
        return 0;
    }
}

static int process(RPRContext *c, RPRMesh raw, uint32_t resolution, bool tsdf) {
    if (!c) return 0;
    try {
        if (!raw.positions || !raw.indices || !raw.vertexCount || raw.vertexCount > 1000000 ||
            !raw.faceCount || raw.faceCount > 2000000 || (resolution && (resolution < 128 || resolution > 2048))) {
            throw std::runtime_error("Invalid mesh or atlas budget");
        }
        c->stats = {};
        c->stats.inputFaces = uint32_t(raw.faceCount);
        c->stats.depthFrames = uint32_t(c->frames.size());
        c->stats.photoFrames = uint32_t(std::count_if(c->frames.begin(), c->frames.end(),
                                                     [](const Frame &f) { return !f.color.empty(); }));
        c->stats.exposureMin = c->stats.exposureMax = 1;
        c->gaps.clear();
        c->instances.clear();
        c->texture = {};
        std::vector<Vec> gaps;
        const Mesh mesh = tsdf ? validatedTSDF(raw,c->stats,gaps) : optimize(raw,c->frames,c->stats,gaps);
        if (mesh.faces.empty()) throw std::runtime_error("No supported triangle surface remained");
        c->surface.assign(mesh);
        const Mesh structure = extractStructure(mesh,c->instances);
        c->structure.assign(structure);
        c->stats.structuralFaces = uint32_t(structure.faces.size());
        c->stats.instances = uint32_t(c->instances.size());
        for (Vec p : gaps) c->gaps.insert(c->gaps.end(),{p.x,p.y,p.z});
        if (resolution && c->stats.photoFrames) c->texture = bake(mesh,c->frames,resolution,c->stats);
        else if (resolution) c->texture.status = "no_photo_frames";
        return 1;
    } catch (const std::exception &e) {
        c->error = e.what();
        return 0;
    }
}

int rpr_run(RPRContext *c, RPRMesh raw, uint32_t resolution) { return process(c,raw,resolution,false); }
int rpr_texture_tsdf(RPRContext *c, RPRMesh raw, uint32_t resolution) { return process(c,raw,resolution,true); }

RPRMesh rpr_surface(const RPRContext *c) { return c ? c->surface.view() : RPRMesh{}; }
RPRMesh rpr_structure(const RPRContext *c) { return c ? c->structure.view() : RPRMesh{}; }
RPRTexture rpr_texture(const RPRContext *c) {
    return c ? RPRTexture{c->texture.uv.data(),c->texture.valid.data(),c->texture.pixels.data(),
                          c->texture.width,c->texture.height} : RPRTexture{};
}
RPRStats rpr_stats(const RPRContext *c) { return c ? c->stats : RPRStats{}; }
const char *rpr_texture_status(const RPRContext *c) { return c ? c->texture.status : "not_requested"; }
const float *rpr_gaps(const RPRContext *c, size_t *n) {
    if (n) *n = c ? c->gaps.size()/3 : 0;
    return c ? c->gaps.data() : nullptr;
}
const RPRInstance *rpr_instances(const RPRContext *c, size_t *n) {
    if (n) *n = c ? c->instances.size() : 0;
    return c ? c->instances.data() : nullptr;
}
