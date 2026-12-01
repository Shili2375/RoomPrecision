#include "RoomReconstructionNative.h"
#include <array>
#include <cassert>
#include <cmath>
#include <cstring>

int main() {
    const std::array<float, 12> points{-0.4f,-0.4f,-1, 0.4f,-0.4f,-1, 0.4f,0.4f,-1, -0.4f,0.4f,-1};
    const std::array<uint32_t, 6> faces{0,1,2,0,2,3};
    const RPRMesh mesh{points.data(), faces.data(), nullptr, 4, 2};
    const double intrinsics[]{46,46,32,32};
    for (int cycle=0; cycle<3; ++cycle) {
        RPRContext *context = rpr_create();
        assert(context);
        for (int i=0; i<3; ++i) {
            double pose[]{1,0,0,0, 0,1,0,0, 0,0,1,0, i*0.04,0,0,1};
            std::array<float,4096> depth;
            std::array<uint8_t,4096> confidence;
            std::array<uint8_t,4096*4> rgba;
            depth.fill(1);
            confidence.fill(2);
            rgba.fill(192);
            assert(rpr_add_frame(context,pose,intrinsics,64,64,depth.data(),confidence.data(),64,64,rgba.data(),64,64));
        }
        assert(rpr_run(context,mesh,128));
        assert(rpr_stats(context).photoFrames==3);
        assert(!rpr_run(context,mesh,32));
        assert(rpr_texture_tsdf(context,mesh,128));
        const auto saved=rpr_surface(context);
        assert(saved.faceCount==2 && saved.vertexCount==4);
        assert(std::memcmp(saved.positions,points.data(),sizeof(points))==0);
        const auto atlas=rpr_texture(context);
        assert(atlas.width && atlas.height && atlas.rgba && atlas.hasPhoto && atlas.uv);
        assert(atlas.hasPhoto[0] && atlas.hasPhoto[1]);
        for(int i=0; i<12; ++i) assert(std::isfinite(atlas.uv[i]));
        assert(rpr_run(context,mesh,0));
        assert(!rpr_texture(context).width);
        rpr_destroy(context);
    }
}
