#include "Reconstruction.hpp"
#include <numeric>
#include <stdexcept>
#include <unordered_set>

namespace rp {
namespace {

constexpr uint32_t unset = std::numeric_limits<uint32_t>::max();

std::vector<std::array<uint32_t,3>> adjacency(const Mesh &mesh, const Edges &edges) {
    std::vector<std::array<uint32_t,3>> links(mesh.faces.size(), {unset,unset,unset});
    for (size_t i=0; i<mesh.faces.size(); ++i) {
        const Face &f = mesh.faces[i];
        for (int a=0; a<3; ++a) {
            const auto &e = edges.at(edgeKey(f.v[a],f.v[(a+1)%3]));
            if (e.count == 2) links[i][a] = e.first == i ? e.second : e.first;
        }
    }
    return links;
}

void compact(Mesh &mesh) {
    std::vector<uint32_t> map(mesh.points.size(), unset);
    std::vector<Vec> used;
    used.reserve(mesh.points.size());
    for (Face &f : mesh.faces) {
        for (uint32_t &i : f.v) {
            if (map[i] == unset) { map[i] = uint32_t(used.size()); used.push_back(mesh.points[i]); }
            i = map[i];
        }
    }
    mesh.points.swap(used);
}

Mesh removeDegenerate(RPRMesh raw, RPRStats &stats) {
    Mesh mesh;
    mesh.points.reserve(raw.vertexCount);
    mesh.faces.reserve(raw.faceCount);
    std::unordered_map<Cell,std::vector<uint32_t>,CellHash> grid;
    std::vector<uint32_t> remap(raw.vertexCount,unset);
    grid.reserve(raw.vertexCount);
    for (size_t i=0; i<raw.vertexCount; ++i) {
        const Vec p{raw.positions[3*i],raw.positions[3*i+1],raw.positions[3*i+2]};
        if (!finite(p) || std::max({std::abs(p.x),std::abs(p.y),std::abs(p.z)}) > 250) continue;
        // Quantization only indexes candidates. Neighbors across cell boundaries
        // use the same Euclidean tolerance as points inside the cell.
        constexpr float radius = .0028f;
        const Cell home = cellOf(p,1/radius);
        float closest = radius*radius;
        uint32_t match = unset;
        for (int x=-1;x<=1;++x) for (int y=-1;y<=1;++y) for (int z=-1;z<=1;++z) {
            auto it=grid.find({home.x+x,home.y+y,home.z+z});
            if (it==grid.end()) continue;
            for (uint32_t candidate : it->second) {
                const Vec delta = mesh.points[candidate]-p;
                const float distance = dot(delta,delta);
                if (distance < closest || (distance == closest && candidate < match)) {
                    closest=distance; match=candidate;
                }
            }
        }
        if (match==unset) {
            match=uint32_t(mesh.points.size());
            mesh.points.push_back(p);
            grid[home].push_back(match);
        } else ++stats.mergedVertices;
        remap[i]=match;
    }
    grid.clear();
    std::unordered_map<Cell,uint32_t,CellHash> unique;
    unique.reserve(raw.faceCount);
    for (size_t i=0; i<raw.faceCount; ++i) {
        const auto indices = raw.indices+i*3;
        if (indices[0] >= raw.vertexCount || indices[1] >= raw.vertexCount || indices[2] >= raw.vertexCount) {
            ++stats.invalidFaces; continue;
        }
        const std::array<uint32_t,3> a{remap[indices[0]],remap[indices[1]],remap[indices[2]]};
        if (a[0] == unset || a[1] == unset || a[2] == unset || a[0]==a[1] || a[1]==a[2] || a[2]==a[0]) {
            ++stats.invalidFaces; continue;
        }
        const Vec p=mesh.points[a[0]], q=mesh.points[a[1]], r=mesh.points[a[2]];
        const float twiceArea = norm(cross(q-p,r-p));
        const float edge = std::max({norm(q-p), norm(r-p), norm(r-q)});
        if (twiceArea < 1e-8f || edge > 3.f || (edge > .22f && twiceArea/(edge*edge) < .008f)) {
            ++stats.invalidFaces; continue;
        }
        const uint8_t kind = raw.classes && raw.classes[i] <= 7 ? raw.classes[i] : 0;
        auto sorted = a;
        std::sort(sorted.begin(),sorted.end());
        auto hit = unique.emplace(Cell{int(sorted[0]),int(sorted[1]),int(sorted[2])},uint32_t(mesh.faces.size()));
        if (!hit.second) {
            Face &old = mesh.faces[hit.first->second];
            if (!old.kind) old.kind = kind;
            ++stats.duplicateFaces;
        } else mesh.faces.push_back({a,kind});
    }
    return mesh;
}

struct Witnesses {
    int supporting = 0, free = 0;
};

Witnesses observations(const std::vector<Frame> &frames, Vec p, Vec n) {
    Witnesses count;
    Vec positive{}, negative{};
    for (const Frame &f : frames) {
        Projection projected;
        float measured;
        if (!f.project(p,projected) || std::abs(dot(n,unit(p-f.origin))) < .35f ||
            !f.observedDepth(projected,measured)) continue;
        const float delta = measured-projected.depth;
        if (std::abs(delta) <= .018f+.011f*projected.depth) {
            if (!count.supporting || norm(positive-f.origin) >= .025f) {
                positive = f.origin; ++count.supporting;
            }
        } else if (delta > .05f+.02f*projected.depth) {
            if (!count.free || norm(negative-f.origin) >= .035f) {
                negative = f.origin; ++count.free;
            }
        }
    }
    return count;
}

void removeContradictions(Mesh &mesh, const std::vector<Frame> &frames, RPRStats &stats) {
    if (frames.size() < 5) return;
    const auto end = std::remove_if(mesh.faces.begin(),mesh.faces.end(),[&](const Face &face) {
        const auto info = surfaceInfo(mesh,face);
        const auto center = observations(frames,info.center,info.normal);
        if (center.supporting || center.free < 4) return false;
        for (uint32_t v : face.v) {
            const auto side = observations(frames,info.center*.6f+mesh.points[v]*.4f,info.normal);
            if (side.supporting || side.free < 3) return false;
        }
        return true;
    });
    stats.contradictedFaces = uint32_t(mesh.faces.end()-end);
    mesh.faces.erase(end,mesh.faces.end());
}

bool along(const Face &face, uint32_t a, uint32_t b) {
    for (int i=0;i<3;++i) if (face.v[i] == a && face.v[(i+1)%3] == b) return true;
    return false;
}

void orientAndClean(Mesh &mesh, const std::vector<Frame> &frames, RPRStats &stats) {
    const auto edges = meshEdges(mesh);
    const auto links = adjacency(mesh,edges);
    std::vector<int8_t> orient(mesh.faces.size(),-1);
    std::vector<uint8_t> hidden(mesh.faces.size(),0);
    for (uint32_t start=0; start<mesh.faces.size(); ++start) {
        if (orient[start] >= 0) continue;
        std::vector<uint32_t> component{start};
        orient[start] = 0;
        float area = 0, facing = 0;
        bool identified = false;
        Bounds bounds(mesh.points[mesh.faces[start].v[0]]);
        for (size_t at=0; at<component.size(); ++at) {
            const uint32_t current = component[at];
            const Face &f = mesh.faces[current];
            const auto s = surfaceInfo(mesh,f);
            area += s.area;
            identified |= f.kind >= 4;
            for (auto i : f.v) bounds.add(mesh.points[i]);
            if (!frames.empty() && at % 11 == 0) {
                for (const Frame &frame : frames) {
                    Projection p;
                    float depth;
                    if (frame.project(s.center,p) && frame.observedDepth(p,depth) && std::abs(depth-p.depth) < .035f) {
                        facing += s.area*dot(s.normal,unit(frame.origin-s.center))*(orient[current] ? -1 : 1);
                        break;
                    }
                }
            }
            for (int e=0; e<3; ++e) {
                const uint32_t next = links[current][e];
                if (next == unset || orient[next] >= 0) continue;
                orient[next] = orient[current] ^ along(mesh.faces[next],f.v[e],f.v[(e+1)%3]);
                component.push_back(next);
            }
        }
        const auto extent = bounds.high-bounds.low;
        const bool small = area < (identified ? .0008f : .006f) && norm(extent) < .24f;
        bool preserve = !small;
        if (small && identified && area >= .0002f && !frames.empty()) {
            const auto s = surfaceInfo(mesh,mesh.faces[start]);
            preserve = observations(frames,s.center,s.normal).supporting >= 3;
        }
        for (uint32_t i : component) {
            if (!preserve) { hidden[i] = 1; ++stats.fragments; continue; }
            if (orient[i] ^ (facing < 0)) { std::swap(mesh.faces[i].v[1],mesh.faces[i].v[2]); ++stats.reorientedFaces; }
        }
    }
    size_t kept = 0;
    for (size_t i=0;i<mesh.faces.size();++i) if (!hidden[i]) mesh.faces[kept++] = mesh.faces[i];
    mesh.faces.resize(kept);
}

void refineVertices(Mesh &mesh, const std::vector<Frame> &frames, const Edges &edges, RPRStats &stats) {
    if (frames.size() < 3) return;
    std::vector<Vec> normals(mesh.points.size());
    std::vector<float> areas(mesh.points.size(),0);
    std::vector<uint8_t> boundary(mesh.points.size(),0);
    for (const auto &item : edges) {
        const auto &edge = item.second;
        if (edge.count != 2) boundary[edge.a] = boundary[edge.b] = 1;
    }
    for (const Face &face : mesh.faces) {
        const auto s = surfaceInfo(mesh,face);
        for (auto i : face.v) { normals[i] += s.normal*s.area; areas[i] += s.area; }
    }
    const auto original = mesh.points;
    std::vector<float> offsets;
    offsets.reserve(frames.size());
    for (size_t i=0; i<mesh.points.size(); ++i) {
        if (boundary[i] || areas[i] < 1e-7f || norm(normals[i]) < areas[i]*.94f) continue;
        const Vec n = unit(normals[i]), p = original[i];
        offsets.clear();
        Vec witness{};
        for (const Frame &f : frames) {
            if (!offsets.empty() && norm(witness-f.origin) < .023f) continue;
            Projection uv;
            float depth;
            const Vec ray = p-f.origin;
            if (std::abs(dot(n,unit(ray))) < .4f || !f.project(p,uv) || !f.observedDepth(uv,depth)) continue;
            const float distance = depth-uv.depth;
            if (std::abs(distance) > .033f+.006f*uv.depth) continue;
            offsets.push_back(distance*dot(n,ray)/uv.depth);
            witness = f.origin;
        }
        if (offsets.size() < 3) continue;
        std::sort(offsets.begin(),offsets.end());
        const float median = offsets[offsets.size()/2];
        const float spread = offsets[offsets.size()*3/4]-offsets[offsets.size()/4];
        if (spread > .014f || std::abs(median) > .018f || std::abs(median) < .0008f) continue;
        const float step = std::clamp(median*.65f,-.009f,.009f);
        mesh.points[i] = p+n*step;
        ++stats.adjustedVertices;
        stats.maxAdjustmentM = std::max(stats.maxAdjustmentM,std::abs(step));
    }
    // A small shift at a dense edge can still invert it. Revert all its endpoints.
    for (const Face &face : mesh.faces) {
        const auto &v=face.v;
        const Vec before=cross(original[v[1]]-original[v[0]],original[v[2]]-original[v[0]]);
        const Vec after=cross(mesh.points[v[1]]-mesh.points[v[0]],mesh.points[v[2]]-mesh.points[v[0]]);
        if (dot(before,after) < dot(before,before)*.35f)
            for (auto i : v) mesh.points[i]=original[i];
    }
    stats.adjustedVertices = 0;
    stats.maxAdjustmentM = 0;
    for (size_t i=0; i<mesh.points.size(); ++i) {
        const float distance = norm(mesh.points[i]-original[i]);
        if (distance <= .0001f) continue;
        ++stats.adjustedVertices;
        stats.maxAdjustmentM = std::max(stats.maxAdjustmentM,distance);
    }
}

void repairAndLocateGaps(Mesh &mesh, const std::vector<Frame> &frames, RPRStats &stats, std::vector<Vec> &gaps) {
    Edges edges = meshEdges(mesh);
    if (frames.size() >= 3) {
        std::vector<uint32_t> outgoing(mesh.points.size(),unset);
        std::vector<uint32_t> degree(mesh.points.size(),0);
        for (const auto &row : edges) {
            const auto &e = row.second;
            if (e.count != 1) continue;
            outgoing[e.a] = e.b;
            ++degree[e.a]; ++degree[e.b];
        }
        std::vector<uint8_t> visited(mesh.points.size(),0);
        for (uint32_t i=0;i<outgoing.size() && stats.repairFaces<5000;++i) {
            if (degree[i]!=2 || visited[i]) continue;
            std::vector<uint32_t> ring;
            uint32_t j = i;
            while (j!=unset && !visited[j] && degree[j]==2 && ring.size()<20) {
                ring.push_back(j); visited[j]=1; j=outgoing[j];
            }
            if (j!=i || ring.size()<3) continue;
            Vec center{}, n{};
            for (uint32_t v : ring) center += mesh.points[v];
            center = center*(1.f/float(ring.size()));
            for (size_t k=0;k<ring.size();++k) {
                n += cross(mesh.points[ring[(k+1)%ring.size()]]-center,mesh.points[ring[k]]-center);
            }
            n = unit(n);
            if (norm(n)<.9f || observations(frames,center,n).supporting<3) continue;
            bool valid = true;
            uint8_t kind = 255;
            for (size_t k=0;k<ring.size();++k) {
                const auto a=ring[k], b=ring[(k+1)%ring.size()], next=ring[(k+2)%ring.size()];
                const Vec p=mesh.points[a], q=mesh.points[b], r=mesh.points[next];
                const Vec edgeNormal=cross(q-center,p-center);
                if (norm(p-center)>.08f || std::abs(dot(p-center,n))>.008f ||
                    dot(cross(r-q,q-p),n)<-1e-7f || dot(edgeNormal,n)<1e-7f) { valid=false; break; }
                const auto location = observations(frames,(p+q+center)*(1.f/3),n);
                if (location.supporting<3 || location.free>=2) { valid=false; break; }
                const auto cls=mesh.faces[edges.at(edgeKey(a,b)).first].kind;
                kind=kind==255 ? cls : kind==cls ? cls : 0;
            }
            if (!valid) continue;
            const uint32_t mid = uint32_t(mesh.points.size());
            mesh.points.push_back(center);
            for (size_t k=0;k<ring.size();++k) mesh.faces.push_back({{ring[(k+1)%ring.size()],ring[k],mid},kind});
            stats.repairFaces += uint32_t(ring.size());
        }
        if (stats.repairFaces) edges = meshEdges(mesh);
    }
    std::unordered_set<Cell,CellHash> cells;
    for (const auto &row : edges) {
        const auto &e = row.second;
        if (e.count != 1) continue;
        ++stats.openEdges;
        const Vec mid = (mesh.points[e.a]+mesh.points[e.b])*.5f;
        if (gaps.size()<1200 && cells.insert(cellOf(mid,5)).second) gaps.push_back(mid);
    }
}

} // namespace

Edges meshEdges(const Mesh &mesh) {
    Edges edges;
    edges.reserve(mesh.faces.size()*2);
    for (uint32_t i=0;i<mesh.faces.size();++i) {
        const Face &f = mesh.faces[i];
        for (int k=0;k<3;++k) {
            const auto a=f.v[k], b=f.v[(k+1)%3];
            auto result = edges.emplace(edgeKey(a,b),Incident{i,unset,a,b,1});
            if (!result.second) {
                auto &edge=result.first->second;
                ++edge.count;
                if (edge.count==2) edge.second=i;
            }
        }
    }
    return edges;
}

Mesh optimize(RPRMesh raw, const std::vector<Frame> &frames, RPRStats &stats, std::vector<Vec> &gaps) {
    Mesh mesh = removeDegenerate(raw,stats);
    removeContradictions(mesh,frames,stats);
    orientAndClean(mesh,frames,stats);
    compact(mesh);
    refineVertices(mesh,frames,meshEdges(mesh),stats);
    repairAndLocateGaps(mesh,frames,stats,gaps);
    return mesh;
}

Mesh validatedTSDF(RPRMesh raw, RPRStats &stats, std::vector<Vec> &gaps) {
    Mesh mesh;
    mesh.points.reserve(raw.vertexCount);
    mesh.faces.reserve(raw.faceCount);
    for (size_t i=0; i<raw.vertexCount; ++i) {
        const auto p = raw.positions + 3*i;
        Vec point{p[0],p[1],p[2]};
        if (!finite(point) || std::max({std::abs(p[0]),std::abs(p[1]),std::abs(p[2])}) > 250)
            throw std::runtime_error("TSDF coordinate outside the project bounds");
        mesh.points.push_back(point);
    }
    for (size_t i=0; i<raw.faceCount; ++i) {
        const auto t = raw.indices + 3*i;
        if (std::max({t[0],t[1],t[2]}) >= raw.vertexCount || t[0]==t[1] || t[1]==t[2] || t[0]==t[2])
            throw std::runtime_error("Invalid TSDF triangle indices");
        const uint8_t kind = raw.classes ? raw.classes[i] : 0;
        mesh.faces.push_back({{t[0],t[1],t[2]},kind});
    }
    // With no repair observations this step only records existing boundaries.
    repairAndLocateGaps(mesh,{},stats,gaps);
    return mesh;
}

Mesh extractStructure(const Mesh &mesh, std::vector<RPRInstance> &instances) {
    if (mesh.faces.empty()) return {};
    const auto links = adjacency(mesh,meshEdges(mesh));
    std::vector<SurfaceInfo> info;
    info.reserve(mesh.faces.size());
    for (const auto &f : mesh.faces) info.push_back(surfaceInfo(mesh,f));
    const auto low = std::min_element(mesh.points.begin(),mesh.points.end(),[](Vec a,Vec b){ return a.y<b.y; })->y;
    const auto high = std::max_element(mesh.points.begin(),mesh.points.end(),[](Vec a,Vec b){ return a.y<b.y; })->y;
    const auto classify = [&](size_t i) -> uint8_t {
        const auto &s=info[i];
        const auto label=mesh.faces[i].kind;
        if (label==1 && std::abs(s.normal.y)<.20f) return 1;
        if ((label==2 || label==3) && std::abs(s.normal.y)>.91f) return label;
        if (label) return 0;
        if (std::abs(s.normal.y)<.14f) return 1;
        if (std::abs(s.normal.y)>.95f && s.center.y<low+.25f) return 2;
        if (std::abs(s.normal.y)>.95f && s.center.y>high-.20f && high-low>1.9f) return 3;
        return 0;
    };
    Mesh structured;
    std::vector<uint8_t> assigned(mesh.faces.size(),0), included(mesh.faces.size(),0);
    for (uint32_t i=0;i<mesh.faces.size();++i) {
        const auto kind=classify(i);
        if (!kind || assigned[i]) continue;
        const auto seed=info[i];
        std::vector<uint32_t> patch{i};
        assigned[i]=1;
        Vec direction{}, center{};
        float area=0;
        Bounds bounds(seed.center);
        bool classified=false;
        for(size_t q=0;q<patch.size();++q) {
            const auto face=patch[q];
            const auto s=info[face];
            area+=s.area;
            direction+=s.normal*(s.area*(dot(s.normal,seed.normal)>0 ? 1 : -1));
            center+=s.center*s.area;
            classified |= mesh.faces[face].kind==kind;
            for (const auto v : mesh.faces[face].v) bounds.add(mesh.points[v]);
            for (auto j : links[face]) {
                if (j==unset || assigned[j] || classify(j)!=kind ||
                    std::abs(dot(info[j].normal,seed.normal))<.965f ||
                    std::abs(dot(info[j].center-seed.center,seed.normal))>.027f) continue;
                assigned[j]=1; patch.push_back(j);
            }
        }
        const auto extent=bounds.high-bounds.low;
        if (area < (classified ? .045f : .25f) || (!classified && kind==1 && extent.y<.65f)) continue;
        const Vec n=kind==1 ? unit({direction.x,0,direction.z}) : Vec{0,direction.y>=0 ? 1.f : -1.f,0};
        const Vec point=center*(1/area);
        std::unordered_map<uint32_t,uint32_t> copies;
        for (const auto j : patch) {
            const auto &face=mesh.faces[j];
            if (std::any_of(face.v.begin(),face.v.end(),[&](uint32_t v){ return std::abs(dot(mesh.points[v]-point,n))>.022f; }))
                continue;
            Face plane{{},kind};
            for (int k=0;k<3;++k) {
                const auto v=face.v[k];
                const auto r=copies.emplace(v,uint32_t(structured.points.size()));
                if (r.second) {
                    const Vec position=mesh.points[v];
                    structured.points.push_back(position-n*dot(position-point,n));
                }
                plane.v[k]=r.first->second;
            }
            if (surfaceInfo(structured,plane).area>1e-8f) {
                structured.faces.push_back(plane); included[j]=1;
            }
        }
    }
    std::vector<uint8_t> visited(mesh.faces.size(),0);
    for (uint32_t i=0;i<mesh.faces.size();++i) {
        const auto kind=mesh.faces[i].kind;
        if (included[i] || visited[i] || structural(kind)) continue;
        std::vector<uint32_t> component{i};
        visited[i]=1;
        float area=0;
        Bounds bounds(info[i].center);
        for(size_t q=0;q<component.size();++q) {
            const auto f=component[q];
            area+=info[f].area;
            for (const auto v : mesh.faces[f].v) bounds.add(mesh.points[v]);
            for(const auto j : links[f]) {
                if (j==unset || visited[j] || included[j] || mesh.faces[j].kind!=kind) continue;
                visited[j]=1; component.push_back(j);
            }
        }
        const Vec d=bounds.high-bounds.low;
        if (kind ? area<.025f : (area<.12f || d.y<.12f || d.x<.12f || d.z<.12f || norm(d)>2.5f)) continue;
        if (instances.size()>=150) break;
        instances.push_back({{bounds.low.x,bounds.low.y,bounds.low.z},{bounds.high.x,bounds.high.y,bounds.high.z},kind});
    }
    return structured;
}

} // namespace rp
