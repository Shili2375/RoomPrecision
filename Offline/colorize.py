#!/usr/bin/env python3
"""Visibility-filtered RGB vertex color transfer, not UV texture baking.
RoomPrecision binary PLY + RGB-D JSON + alignment JSON. No remote service.
"""
import argparse, base64, json, struct
from pathlib import Path
import numpy as np
import cv2

FACE=np.dtype([('n','u1'),('ids','<u4',(3,)),('class','u1')])
def read_mesh(path):
    with open(path,'rb') as f:
        header=[]
        for _ in range(40):
            line=f.readline()
            if not line or len(line)>512:raise ValueError('invalid PLY header')
            header.append(line.decode('ascii').strip())
            if line.strip()==b'end_header':break
        if header[:2]!=['ply','format binary_little_endian 1.0'] or header[-1]!='end_header':raise ValueError('requires RoomPrecision binary PLY')
        n=int(next(s.split()[-1] for s in header if s.startswith('element vertex ')))
        m=int(next((s.split()[-1] for s in header if s.startswith('element face ')),'0'))
        properties=[s for s in header if s.startswith('property ')]
        expected=['property float x','property float y','property float z']+(['property list uchar uint vertex_indices','property uchar classification'] if m else [])
        if properties!=expected or not 0<n<=1_000_000 or not 0<=m<=2_000_000:raise ValueError('unsupported PLY layout')
        a=np.frombuffer(f.read(n*12),dtype='<f4').reshape(n,3).copy()
        faces=np.frombuffer(f.read(m*FACE.itemsize),dtype=FACE).copy()
        if len(faces)!=m or f.read(1) or not np.isfinite(a).all() or (m and ((faces['n']!=3).any() or faces['ids'].max()>=n)):raise ValueError('invalid mesh')
    return a,faces

def unalign(vertices,yaw):
    t=np.deg2rad(yaw);c,s=np.cos(t),np.sin(t)
    a=vertices.astype(np.float64).copy()
    a[:,0]=c*vertices[:,0]-s*vertices[:,2];a[:,2]=s*vertices[:,0]+c*vertices[:,2]
    return a

def project_color(world,frame):
    w,h,dw,dh=(int(frame[k]) for k in ('width','height','depthWidth','depthHeight'))
    if not (0<w<=4096 and 0<h<=4096 and 0<dw<=1024 and 0<dh<=1024):raise ValueError('bad image size')
    rgb=cv2.imdecode(np.frombuffer(base64.b64decode(frame['jpeg']),np.uint8),cv2.IMREAD_COLOR)
    if rgb is None or rgb.shape[:2]!=(h,w):raise ValueError('bad image')
    d=np.frombuffer(base64.b64decode(frame['depthLE']),'<f4').reshape(dh,dw)
    conf=np.frombuffer(base64.b64decode(frame['confidence']),np.uint8).reshape(dh,dw)
    pose=np.asarray(frame['cameraToWorld'],float).reshape(4,4,order='F')
    fx,fy,cx,cy=map(float,frame['intrinsics'])
    if not np.isfinite(pose).all() or not np.isfinite([fx,fy,cx,cy]).all() or min(fx,fy)<=0 or abs(np.linalg.det(pose[:3,:3])-1)>.05:raise ValueError('bad calibration')
    # ARKit optical direction -Z, image coordinates down; raw mesh uses raw depth.
    cam=(world-pose[:3,3])@pose[:3,:3]
    z=-cam[:,2];ids=np.flatnonzero((z>.25)&(z<4))
    if not len(ids):return ids,np.empty((0,3)),np.empty(0)
    u=fx*cam[ids,0]/z[ids]+cx;v=-fy*cam[ids,1]/z[ids]+cy
    ok=(u>=2)&(v>=2)&(u<w-3)&(v<h-3);ids=ids[ok];u=u[ok];v=v[ok]
    dx=np.clip(np.rint(u*dw/w).astype(int),0,dw-1);dy=np.clip(np.rint(v*dh/h).astype(int),0,dh-1)
    dd=d[dy,dx];err=np.abs(dd-z[ids]);tol=.035+.015*z[ids]
    ok=(conf[dy,dx]==2)&np.isfinite(dd)&(err<tol)
    # Reject depth discontinuities at occlusion edges.
    dx0=np.maximum(dx-1,0);dx1=np.minimum(dx+1,dw-1)
    dy0=np.maximum(dy-1,0);dy1=np.minimum(dy+1,dh-1)
    ok &= (np.abs(d[dy,dx0]-dd)<.08)&(np.abs(d[dy,dx1]-dd)<.08)&(np.abs(d[dy0,dx]-dd)<.08)&(np.abs(d[dy1,dx]-dd)<.08)
    ids=ids[ok];u=u[ok];v=v[ok]
    weight=np.maximum(.05,1-err[ok]/tol[ok])/np.maximum(.3,z[ids])**2
    weight*=np.maximum(.1,1-((u-w/2)/(w*.8))**2-((v-h/2)/(h*.8))**2)
    # Bilinear sampling without OpenCV remap dimension restrictions.
    x=u.astype(int);y=v.astype(int);a=(u-x)[:,None];b=(v-y)[:,None]
    color=((1-a)*(1-b)*rgb[y,x]+a*(1-b)*rgb[y,x+1]+(1-a)*b*rgb[y+1,x]+a*b*rgb[y+1,x+1])[:,::-1]/255
    # Average in linear color space.
    color=np.where(color<=.04045,color/12.92,((color+.055)/1.055)**2.4)
    return ids,color,weight

def fuse(vertices,frames,yaw):
    world=unalign(vertices,yaw)
    total=np.zeros((len(vertices),3),np.float64);weights=np.zeros(len(vertices));counts=np.zeros(len(vertices),np.uint16)
    for frame in frames:
        ids,colors,w=project_color(world,frame)
        total[ids]+=colors*w[:,None];weights[ids]+=w;counts[ids]+=1
    mask=weights>0
    linear=np.full_like(total,.28)
    linear[mask]=total[mask]/weights[mask,None]
    srgb=np.where(linear<=.0031308,linear*12.92,1.055*np.maximum(0,linear)**(1/2.4)-.055)
    return np.clip(np.rint(srgb*255),0,255).astype(np.uint8),linear.astype('<f4'),counts

def write_ply(path,vertices,faces,rgb,counts):
    dtype=np.dtype([('xyz','<f4',(3,)),('rgb','u1',(3,)),('observations','<u2')])
    a=np.empty(len(vertices),dtype=dtype);a['xyz']=vertices;a['rgb']=rgb;a['observations']=counts
    header=f'ply\nformat binary_little_endian 1.0\ncomment metre Y-up; zero observations means neutral placeholder\nelement vertex {len(a)}\nproperty float x\nproperty float y\nproperty float z\nproperty uchar red\nproperty uchar green\nproperty uchar blue\nproperty ushort observations\n'
    if len(faces):header+=f'element face {len(faces)}\nproperty list uchar uint vertex_indices\nproperty uchar classification\n'
    with open(path,'wb') as f:f.write((header+'end_header\n').encode());f.write(a.tobytes());f.write(faces.tobytes())

def write_glb(path,vertices,faces,linear):
    vertices=np.asarray(vertices,dtype='<f4');colors=np.asarray(linear,dtype='<f4')
    chunks=[vertices.tobytes(),colors.tobytes()];views=[dict(buffer=0,byteOffset=0,byteLength=len(chunks[0]),target=34962),dict(buffer=0,byteOffset=len(chunks[0]),byteLength=len(chunks[1]),target=34962)]
    acc=[dict(bufferView=0,componentType=5126,count=len(vertices),type='VEC3',min=vertices.min(0).tolist(),max=vertices.max(0).tolist()),dict(bufferView=1,componentType=5126,count=len(vertices),type='VEC3')]
    primitive=dict(attributes=dict(POSITION=0,COLOR_0=1),mode=4 if len(faces) else 0,material=0)
    if len(faces):
        idx=np.asarray(faces['ids'],dtype='<u4').tobytes();views.append(dict(buffer=0,byteOffset=sum(map(len,chunks)),byteLength=len(idx),target=34963));chunks.append(idx);acc.append(dict(bufferView=2,componentType=5125,count=len(faces)*3,type='SCALAR'));primitive['indices']=2
    binary=b''.join(chunks)
    root=dict(asset=dict(version='2.0',generator='RoomPrecision color transfer'),extensionsUsed=['KHR_materials_unlit'],scene=0,scenes=[dict(nodes=[0])],nodes=[dict(mesh=0)],meshes=[dict(primitives=[primitive])],materials=[dict(doubleSided=True,extensions={'KHR_materials_unlit':{}})],accessors=acc,bufferViews=views,buffers=[dict(byteLength=len(binary))])
    j=json.dumps(root,separators=(',',':'),allow_nan=False).encode();j+=b' '*(-len(j)%4)
    with open(path,'wb') as f:f.write(struct.pack('<III',0x46546c67,2,28+len(j)+len(binary)));f.write(struct.pack('<II',len(j),0x4e4f534a));f.write(j);f.write(struct.pack('<II',len(binary),0x004e4942));f.write(binary)

def main():
    p=argparse.ArgumentParser();p.add_argument('project',type=Path,help='exported folder');p.add_argument('output',type=Path);args=p.parse_args()
    raw,faces=read_mesh(args.project/'raw-aligned.ply')
    archive=json.loads((args.project/'rgbd-keyframes.json').read_text())
    yaw=float(json.loads((args.project/'alignment.json').read_text())['yawDegrees'])
    if archive.get('version')!=1 or not 1<=len(archive['frames'])<=90 or not np.isfinite(yaw):raise ValueError('invalid archive')
    rgb,linear,counts=fuse(raw,archive['frames'],yaw)
    args.output.mkdir(parents=True,exist_ok=True)
    write_ply(args.output/'colored-raw.ply',raw,faces,rgb,counts);write_glb(args.output/'colored-raw.glb',raw,faces,linear)
    corrected=args.project/'corrected-surface.ply'
    if corrected.exists():
        a,f=read_mesh(corrected)
        if a.shape!=raw.shape or not np.array_equal(f,faces):raise ValueError('corrected mesh topology differs; cannot transfer colors')
        write_ply(args.output/'colored-corrected.ply',a,f,rgb,counts);write_glb(args.output/'colored-corrected.glb',a,f,linear)
    report=dict(vertices=len(raw),frames=len(archive['frames']),observed=int((counts>0).sum()),coverage=float((counts>0).mean()),multiViewCoverage=float((counts>=2).mean()),note='Photo-derived vertex color; neutral gray for unobserved points. Not UV textures or proof of geometric accuracy.')
    (args.output/'color-report.json').write_text(json.dumps(report,indent=2));print(json.dumps(report,indent=2))
if __name__=='__main__':main()
