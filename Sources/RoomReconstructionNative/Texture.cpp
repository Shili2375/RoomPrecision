#include "Reconstruction.hpp"
#include "vendor/xatlas.h"
#include <bitset>
#include <memory>

namespace rp {
namespace {

using Views = std::array<int,4>;
struct UV { float x, y; };
struct ExposureEdge { float offset, weight; int other; };

float luma(Vec c) { return .2126f*c.x+.7152f*c.y+.0722f*c.z; }

void solveExposure(const Mesh &mesh, std::vector<Frame> &frames, RPRStats &stats) {
    const int count=int(frames.size());
    std::vector<std::vector<float>> differences(size_t(count)*count);
    const size_t step=std::max<size_t>(1,mesh.faces.size()/1600);
    std::vector<std::pair<int,float>> visible;
    for(size_t i=0;i<mesh.faces.size();i+=step) {
        const auto s=surfaceInfo(mesh,mesh.faces[i]);
        visible.clear();
        for(int j=0;j<count;++j) {
            const Frame &f=frames[j];
            Projection p;
            if (f.visible(s.center,s.normal,p)<.005f) continue;
            const float gray=luma(f.rgb(p));
            if (gray>.035f && gray<.85f) visible.emplace_back(j,std::log(gray));
        }
        for(size_t j=0;j<visible.size();++j) for(size_t k=j+1;k<visible.size();++k) {
            auto &values=differences[visible[j].first*count+visible[k].first];
            const float difference=visible[j].second-visible[k].second;
            if (values.size()<200 && std::abs(difference)<.65f) values.push_back(difference);
        }
    }
    std::vector<std::vector<ExposureEdge>> graph(count);
    for(int i=0;i<count;++i) for(int j=i+1;j<count;++j) {
        auto &values=differences[i*count+j];
        if (values.size()<12) continue;
        std::sort(values.begin(),values.end());
        const size_t n=values.size();
        if (values[n*3/4]-values[n/4]>.24f) continue;
        const float median=values[n/2], weight=std::min<float>(n,80);
        graph[i].push_back({-median,weight,j});
        graph[j].push_back({median,weight,i});
    }
    std::vector<float> gain(count,0);
    std::vector<uint8_t> seen(count,0);
    for (int i=0;i<count;++i) {
        if (seen[i] || graph[i].empty()) continue;
        std::vector<int> component{i};
        seen[i]=1;
        for(size_t k=0;k<component.size();++k) for(const auto &edge : graph[component[k]]) {
            if (!seen[edge.other]) { seen[edge.other]=1; component.push_back(edge.other); }
        }
        const int anchor=*std::max_element(component.begin(),component.end(),[&](int a,int b){ return graph[a].size()<graph[b].size(); });
        for(int iteration=0;iteration<15;++iteration) for(const int node : component) {
            if (node==anchor) continue;
            float sum=0, weight=0;
            for(const auto &e : graph[node]) {
                const float target=gain[e.other]+e.offset;
                const float w=e.weight/(1.f+4.f*std::abs(target-gain[node]));
                sum+=w*target; weight+=w;
            }
            if (weight>0) gain[node]=std::clamp(sum/weight,-.32f,.32f);
        }
    }
    for(int i=0;i<count;++i) {
        frames[i].exposure=std::exp(gain[i]);
        stats.exposureMin=std::min(stats.exposureMin,frames[i].exposure);
        stats.exposureMax=std::max(stats.exposureMax,frames[i].exposure);
    }
}

Views selectViews(const Mesh &mesh, const Face &face, const SurfaceInfo &s, const std::vector<Frame> &frames) {
    Views ids{-1,-1,-1,-1};
    std::array<float,4> weights{};
    for(int i=0;i<int(frames.size());++i) {
        const auto &f=frames[i];
        if (f.color.empty()) continue;
        Projection uv;
        float w=f.visible(s.center,s.normal,uv);
        for (const auto v : face.v) w+=.5f*f.visible(s.center*.52f+mesh.points[v]*.48f,s.normal,uv);
        if (w<=weights.back()) continue;
        size_t at=ids.size()-1;
        while (at>0 && weights[at-1]<w) {
            weights[at]=weights[at-1];
            ids[at]=ids[at-1];
            --at;
        }
        weights[at]=w; ids[at]=i;
    }
    return ids;
}

bool colorAt(Vec point, Vec n, const Views &primary, const Views *adjacent,
             const std::vector<Frame> &frames, Vec &color) {
    std::array<int,8> sampled{};
    std::array<Vec,8> colors{};
    std::array<float,8> scores{};
    int count=0, best=0;
    const auto collect = [&](const Views &views) {
        for(const int id : views) {
            if (id<0 || std::find(sampled.begin(),sampled.begin()+count,id)!=sampled.begin()+count) continue;
            const auto &f=frames[id]; Projection p;
            const float score=f.visible(point,n,p);
            if (score<=0) continue;
            const Vec rgb=f.rgb(p)*f.exposure;
            if (score>scores[best]) best=count;
            sampled[count]=id; colors[count]=rgb; scores[count]=score; ++count;
        }
    };
    collect(primary);
    if (adjacent) collect(*adjacent);
    if (!count) return false;
    Vec sum{};
    float weight=0;
    for (int i=0;i<count;++i) {
        // Preserve real color edges when the reprojected photos disagree.
        const float distance=norm(colors[i]-colors[best]);
        const float agreement=1/(1+distance*distance*25);
        const float w=scores[i]*scores[i]*agreement;
        sum+=colors[i]*w; weight+=w;
    }
    color=sum*(1/weight);
    return true;
}

uint8_t srgb(float linear) {
    const float v=std::clamp(linear,0.f,1.f);
    const float x=v<=.0031308f ? 12.92f*v : 1.055f*std::pow(v,1.f/2.4f)-.055f;
    return uint8_t(std::lround(x*255));
}

float signedArea(UV a, UV b, UV c) { return (b.x-a.x)*(c.y-a.y)-(b.y-a.y)*(c.x-a.x); }

void fillGutters(Texture &tex, const xatlas::Atlas &atlas, std::vector<uint8_t> &valid) {
    if (!atlas.image) return;
    const int w=tex.width,h=tex.height;
    // Expand only within xatlas-owned padding. Missing observations inside islands stay neutral.
    const uint32_t padding=xatlas::kImageIsPaddingBit|xatlas::kImageIsBilinearBit;
    const uint32_t chart=xatlas::kImageChartIndexMask|xatlas::kImageHasChartIndexBit;
    for(int pass=0;pass<5;++pass) {
        auto next=valid;
        for(int y=1;y<h-1;++y) for(int x=1;x<w-1;++x) {
            const int i=y*w+x;
            if (valid[i] || !(atlas.image[i]&padding)) continue;
            for(const auto j : {i-1,i+1,i-w,i+w}) {
                if (valid[j] && (atlas.image[i]&chart)==(atlas.image[j]&chart)) {
                    for(int k=0;k<3;++k) tex.pixels[4*i+k]=tex.pixels[4*j+k];
                    next[i]=1;
                    break;
                }
            }
        }
        next.swap(valid);
    }
}

} // namespace

Texture bake(const Mesh &mesh, std::vector<Frame> &frames, uint32_t resolution, RPRStats &stats) {
    Texture tex;
    if(mesh.faces.size()>650000) { tex.status="face_budget"; return tex; }
    solveExposure(mesh,frames,stats);
    std::vector<Views> views;
    std::vector<SurfaceInfo> info;
    std::vector<uint32_t> faces, triangles;
    views.reserve(mesh.faces.size()); info.reserve(mesh.faces.size());
    float totalArea=0, selectedArea=0;
    for(uint32_t i=0;i<mesh.faces.size();++i) {
        const auto &f=mesh.faces[i];
        const auto s=surfaceInfo(mesh,f);
        info.push_back(s);
        views.push_back(selectViews(mesh,f,s,frames));
        totalArea+=s.area;
        if (views.back().front()>=0) {
            triangles.insert(triangles.end(),f.v.begin(),f.v.end());
            faces.push_back(i);
            selectedArea+=s.area;
        }
    }
    if(faces.empty() || selectedArea<1e-6f) { tex.status="no_visible_surface"; return tex; }
    const std::unique_ptr<xatlas::Atlas,decltype(&xatlas::Destroy)> atlas(xatlas::Create(),xatlas::Destroy);
    xatlas::MeshDecl declaration;
    declaration.vertexPositionData=mesh.points.data();
    declaration.vertexCount=uint32_t(mesh.points.size());
    declaration.vertexPositionStride=sizeof(Vec);
    declaration.indexData=triangles.data();
    declaration.indexCount=uint32_t(triangles.size());
    declaration.indexFormat=xatlas::IndexFormat::UInt32;
    tex.status="uv_unwrap_failed";
    if (xatlas::AddMesh(atlas.get(),declaration)!=xatlas::AddMeshError::Success) return tex;
    xatlas::ChartOptions charts;
    charts.maxChartArea=6;
    charts.maxBoundaryLength=20;
    xatlas::ComputeCharts(atlas.get(),charts);
    xatlas::PackOptions options;
    options.resolution=resolution;
    options.maxChartSize=resolution/2;
    options.padding=3;
    options.createImage=true;
    options.texelsPerUnit=std::clamp(float(resolution)*std::sqrt(.60f/selectedArea),10.f,250.f);
    for(int tries=0;tries<7;++tries) {
        xatlas::PackCharts(atlas.get(),options);
        if(atlas->atlasCount==1) break;
        options.texelsPerUnit*=.68f;
    }
    tex.status="atlas_budget";
    if(atlas->atlasCount!=1 || !atlas->width || !atlas->height || atlas->width>resolution || atlas->height>resolution) return tex;
    tex.status="uv_layout_mismatch";
    const auto &mapped=atlas->meshes[0];
    if(mapped.indexCount!=triangles.size()) return tex;
    for(size_t i=0;i<triangles.size();++i) {
        if(mapped.vertexArray[mapped.indexArray[i]].xref!=triangles[i]) return tex;
    }

    tex.width=atlas->width; tex.height=atlas->height;
    tex.uv.resize(mesh.faces.size()*6,0);
    tex.valid.resize(mesh.faces.size(),0);
    const int w=tex.width,h=tex.height;
    tex.pixels.resize(size_t(w)*h*4,128);
    for(size_t i=3;i<tex.pixels.size();i+=4) tex.pixels[i]=255;
    std::vector<uint8_t> sampled(size_t(w)*h,0);
    const auto edges=meshEdges(mesh);
    float observedArea=0;
    for(size_t k=0;k<faces.size();++k) {
        const uint32_t index=faces[k];
        const Face &f=mesh.faces[index];
        const SurfaceInfo s=info[index];
        UV a[3];
        bool sameAtlas=true;
        for(int j=0;j<3;++j) {
            const auto &v=mapped.vertexArray[mapped.indexArray[k*3+j]];
            a[j]={v.uv[0],v.uv[1]};
            sameAtlas&=v.atlasIndex==0;
        }
        const float area=signedArea(a[0],a[1],a[2]);
        if(!sameAtlas || std::abs(area)<1e-7f) continue;
        for(int j=0;j<3;++j) {
            tex.uv[index*6+2*j]=a[j].x/w;
            tex.uv[index*6+2*j+1]=a[j].y/h;
        }
        const int left=std::clamp(int(std::floor(std::min({a[0].x,a[1].x,a[2].x}))),0,w-1);
        const int right=std::clamp(int(std::ceil(std::max({a[0].x,a[1].x,a[2].x}))),0,w-1);
        const int top=std::clamp(int(std::floor(std::min({a[0].y,a[1].y,a[2].y}))),0,h-1);
        const int bottom=std::clamp(int(std::ceil(std::max({a[0].y,a[1].y,a[2].y}))),0,h-1);
        uint32_t neighbors[3];
        for(int j=0;j<3;++j) {
            const auto &e=edges.at(edgeKey(f.v[(j+1)%3],f.v[(j+2)%3]));
            const auto other=e.first==index ? e.second : e.first;
            neighbors[j]=e.count==2 && std::abs(dot(info[other].normal,s.normal))>.92f ? other : index;
        }
        uint32_t inside=0, observed=0;
        // A TSDF triangle can cover part of a texel without touching its
        // center. Test four positions against the actual triangle and depth.
        const uint32_t chart=uint32_t(mapped.vertexArray[mapped.indexArray[k*3]].chartIndex);
        constexpr UV offsets[]={{.25f,.25f},{.75f,.25f},{.25f,.75f},{.75f,.75f}};
        for(int y=top;y<=bottom;++y) for(int x=left;x<=right;++x) {
          const size_t pixel=size_t(y)*w+x;
          if (atlas->image && (atlas->image[pixel] & (xatlas::kImageHasChartIndexBit | xatlas::kImageChartIndexMask))
                                != (chart | xatlas::kImageHasChartIndexBit)) continue;
          for(int sample=0;sample<4;++sample) {
            const UV p{float(x)+offsets[sample].x,float(y)+offsets[sample].y};
            float bary[]={signedArea(a[1],a[2],p)/area,signedArea(a[2],a[0],p)/area,0};
            bary[2]=1-bary[0]-bary[1];
            const auto nearest=std::min_element(bary,bary+3);
            if (*nearest<0) continue;
            ++inside;
            auto &mask=sampled[pixel];
            if (!(mask & 0x80)) { ++stats.insideTexels; mask|=0x80; }
            Vec point{};
            for(int j=0;j<3;++j) point+=mesh.points[f.v[j]]*bary[j];
            const auto other=neighbors[nearest-bary];
            const bool onSeam=*nearest<.17f && other!=index;
            const Vec n=onSeam ? unit(s.normal+info[other].normal*(dot(s.normal,info[other].normal)>0 ? 1.f : -1.f)) : s.normal;
            Vec color;
            if(!colorAt(point,n,views[index],onSeam ? &views[other] : nullptr,frames,color)) continue;
            ++observed;
            const uint8_t bit=uint8_t(1u<<sample);
            if (mask & bit) continue;
            const unsigned count=unsigned(std::bitset<4>(mask).count());
            if (!count) ++stats.observedTexels;
            const uint8_t rgb[]={srgb(color.x),srgb(color.y),srgb(color.z)};
            for(int channel=0;channel<3;++channel) {
                auto &value=tex.pixels[pixel*4+channel];
                value=uint8_t((count*value+rgb[channel]+(count+1)/2)/(count+1));
            }
            mask|=bit;
          }
        }
        if(observed) {
            tex.valid[index]=1;
            ++stats.texturedFaces;
            observedArea+=s.area*float(observed)/float(inside);
        }
    }
    stats.texturedAreaFraction=totalArea>0 ? std::clamp(observedArea/totalArea,0.f,1.f) : 0;
    if(!stats.texturedFaces) {
        Texture missing;
        missing.status="no_sampled_texels";
        return missing;
    }
    for(auto &pixel : sampled) pixel=(pixel & 15) != 0;
    fillGutters(tex,*atlas,sampled);
    tex.status="ready";
    return tex;
}

} // namespace rp
