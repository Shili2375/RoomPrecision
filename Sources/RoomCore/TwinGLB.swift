import Foundation

public enum TwinGLB {
    /// glTF 2.0 binary. Separate nodes for the mesh and each editable parameterized box.
    public static func encode(surface:SurfaceModel?,boxes:[TwinBox])throws->Data{
        guard surface != nil || !boxes.isEmpty,boxes.count<=250 else{throw RoomError.invalid("没有可导出的几何")}
        var bin=Data(),views:[[String:Any]]=[],accessors:[[String:Any]]=[],meshes:[[String:Any]]=[],nodes:[[String:Any]]=[]
        func pad(){while bin.count%4 != 0{bin.append(0)}}
        func u32(_ v:UInt32){var x=v.littleEndian;withUnsafeBytes(of:&x){bin.append(contentsOf:$0)}}
        func view(start:Int,target:Int)->Int{let i=views.count;views.append(["buffer":0,"byteOffset":start,"byteLength":bin.count-start,"target":target]);return i}
        func positions(_ ps:[Point])->Int{
            pad();let start=bin.count;var lo=[Double.infinity,Double.infinity,Double.infinity],hi=[-Double.infinity,-Double.infinity,-Double.infinity]
            for p in ps{for (i,v) in [p.x,p.y,p.z].enumerated(){let f=Float(v);u32(f.bitPattern);lo[i]=min(lo[i],Double(f));hi[i]=max(hi[i],Double(f))}}
            let v=view(start:start,target:34962),i=accessors.count
            accessors.append(["bufferView":v,"componentType":5126,"count":ps.count,"type":"VEC3","min":lo,"max":hi]);return i
        }
        func indices(_ ids:[UInt32])->Int{
            pad();let start=bin.count;for i in ids{u32(i)}
            let v=view(start:start,target:34963),i=accessors.count;accessors.append(["bufferView":v,"componentType":5125,"count":ids.count,"type":"SCALAR"]);return i
        }
        let palette:[[Double]]=[[0.58,0.64,0.68,1],[0.77,0.82,0.86,1],[0.31,0.48,0.52,1],[0.75,0.76,0.78,1],[0.76,0.61,0.42,1],[0.45,0.65,0.72,1],[0.34,0.72,0.91,1],[0.66,0.56,0.44,1]]
        let materials:[[String:Any]]=palette.map{ color in let pbr:[String:Any]=["baseColorFactor":color,"metallicFactor":0,"roughnessFactor":0.85];return ["pbrMetallicRoughness":pbr,"doubleSided":true]}
        if let m=surface{
            let pos=positions(m.vertices.map{m.yUp($0)});var primitives:[[String:Any]]=[]
            if m.isMesh{
                var groups:[UInt8:[UInt32]]=[:]
                for f in m.triangles{groups[f.classification,default:[]].append(contentsOf:[f.a,f.b,f.c])}
                for code in groups.keys.sorted(){let a=indices(groups[code]!);primitives.append(["attributes":["POSITION":pos],"indices":a,"mode":4,"material":Int(code)<8 ? Int(code):0])}
            }else{primitives.append(["attributes":["POSITION":pos],"mode":0,"material":0])}
            meshes.append(["name":"Observed surface","primitives":primitives]);nodes.append(["name":"Observed surface","mesh":0])
        }
        if !boxes.isEmpty{
            let ps=[Point(-0.5,-0.5,-0.5),Point(0.5,-0.5,-0.5),Point(0.5,0.5,-0.5),Point(-0.5,0.5,-0.5),Point(-0.5,-0.5,0.5),Point(0.5,-0.5,0.5),Point(0.5,0.5,0.5),Point(-0.5,0.5,0.5)]
            let pos=positions(ps),idx=indices([0,2,1,0,3,2,4,5,6,4,6,7,0,1,5,0,5,4,3,7,6,3,6,2,0,4,7,0,7,3,1,2,6,1,6,5])
            var lookup:[Int:Int]=[:]
            for b in boxes{try b.validate();let code=min(7,Int(b.classification))
                let mesh:Int
                if let m=lookup[code]{mesh=m}else{mesh=meshes.count;meshes.append(["primitives":[["attributes":["POSITION":pos],"indices":idx,"mode":4,"material":code]]]);lookup[code]=mesh}
                nodes.append(["name":b.name,"mesh":mesh,"translation":[b.center.x,b.center.y,b.center.z],"scale":[b.size.x,b.size.y,b.size.z],"extras":["id":b.id.uuidString,"measured":b.measured,"provenance":b.provenance]])
            }
        }
        pad()
        let root:[String:Any]=["asset":["version":"2.0","generator":"RoomPrecision Twin"],"scene":0,"scenes":[["nodes":Array(nodes.indices)]],"nodes":nodes,"meshes":meshes,"materials":materials,"accessors":accessors,"bufferViews":views,"buffers":[["byteLength":bin.count]]]
        var json=try JSONSerialization.data(withJSONObject:root,options:[.sortedKeys]);while json.count%4 != 0{json.append(32)}
        var out=Data()
        func append(_ v:UInt32){var x=v.littleEndian;withUnsafeBytes(of:&x){out.append(contentsOf:$0)}}
        append(0x46546c67);append(2);append(UInt32(12+8+json.count+8+bin.count));append(UInt32(json.count));append(0x4e4f534a);out.append(json);append(UInt32(bin.count));append(0x004e4942);out.append(bin);return out
    }
}
