#!/usr/bin/env python3
"""Offline RGB-D visual pose correction; ARKit pose priors + robust PnP constraints.
Not a standalone structure-from-motion system. Input: RoomPrecision RGBDArchive v1.
"""
import argparse, base64, json
from pathlib import Path
import cv2
import numpy as np
from scipy.optimize import least_squares
from scipy.spatial.transform import Rotation
from scipy.spatial import cKDTree

AXIS = np.diag([1., -1., -1., 1.])  # OpenCV camera -> ARKit camera

def matrix(k):
    fx, fy, cx, cy = k
    return np.array([[fx,0,cx],[0,fy,cy],[0,0,1]],float)

def load_archive(path, *, subpixel=False):
    archive=json.loads(Path(path).read_text())
    if archive.get('version') != 1 or not 2 <= len(archive['frames']) <= 90: raise ValueError('need 2–90 v1 RGB-D frames')
    cal=archive.get('calibration') or {'scale':1,'offsetM':0}
    if not .9 <= cal['scale'] <= 1.1 or abs(cal['offsetM']) > .1: raise ValueError('invalid calibration')
    result=[]; orb=cv2.ORB_create(nfeatures=2500)
    for f in archive['frames']:
        w,h,dw,dh=(f[x] for x in ('width','height','depthWidth','depthHeight'))
        if not (0<w<=2048 and 0<h<=2048 and 0<dw<=1024 and 0<dh<=1024): raise ValueError('invalid image sizes')
        gray=cv2.imdecode(np.frombuffer(base64.b64decode(f['jpeg']),np.uint8),cv2.IMREAD_GRAYSCALE)
        if gray is None or gray.shape!=(h,w): raise ValueError('invalid RGB frame')
        d=np.frombuffer(base64.b64decode(f['depthLE']),'<f4').reshape(dh,dw).astype(float)
        c=np.frombuffer(base64.b64decode(f['confidence']),np.uint8).reshape(dh,dw)
        d=d*cal['scale']+cal['offsetM'];d[(c!=2)|~np.isfinite(d)|(d<.25)|(d>4)]=np.nan
        pose=np.asarray(f['cameraToWorld'],float).reshape(4,4,order='F')@AXIS
        k=matrix(f['intrinsics']);
        if not np.isfinite(pose).all() or not np.isfinite(k).all() or min(k[0,0],k[1,1])<=0 or np.linalg.det(pose[:3,:3])<.9: raise ValueError('invalid pose/intrinsics')
        kp,desc=orb.detectAndCompute(gray,None)
        result.append(dict(depth=d, K=k, pose=pose, keypoints=kp, desc=desc, width=w, height=h,
                           visionGray=vision_thumbnail(gray) if subpixel else None))
    return result

def backproject(pixels, depths, k):
    xy=np.asarray(pixels,float); z=np.asarray(depths,float)
    return np.column_stack(((xy[:,0]-k[0,2])*z/k[0,0],(xy[:,1]-k[1,2])*z/k[1,1],z))

def depth_at(frame,pixels):
    d=frame['depth']; h,w=d.shape; xy=np.asarray(pixels)
    x=np.clip(np.rint(xy[:,0]*w/frame['width']).astype(int),0,w-1)
    y=np.clip(np.rint(xy[:,1]*h/frame['height']).astype(int),0,h-1)
    return d[y,x]


def continuous_depth_at(frame, pixels):
    """Interpolate only inside depth cells supported by all four neighbors."""
    d = frame["depth"]
    h, w = d.shape
    xy = np.asarray(pixels, dtype=float)*np.asarray([w/frame["width"], h/frame["height"]])
    result = np.full(len(xy), np.nan)
    inside = np.isfinite(xy).all(axis=1) & (xy >= 0).all(axis=1) & (xy < [w-1, h-1]).all(axis=1)
    indices = np.flatnonzero(inside)
    x, y = np.floor(xy[inside]).astype(int).T
    patch = np.column_stack((d[y, x], d[y, x+1], d[y+1, x], d[y+1, x+1]))
    near = np.min(patch, axis=1)
    keep = np.isfinite(patch).all(axis=1) & (np.ptp(patch, axis=1) <= .012 + .012*near)
    a, b = (xy[inside] - np.column_stack((x, y)))[keep].T
    weights = np.column_stack(((1-a)*(1-b), a*(1-b), (1-a)*b, a*b))
    result[indices[keep]] = np.sum(patch[keep]*weights, axis=1)
    return result


def vision_thumbnail(gray):
    scale = min(1., 960/max(gray.shape))
    if scale == 1:
        return gray
    return cv2.resize(gray, (max(1, round(gray.shape[1]*scale)), max(1, round(gray.shape[0]*scale))),
                      interpolation=cv2.INTER_AREA)


def refine_tracks(a, b, source, target):
    """Initialize photometric refinement with ORB and require a round trip."""
    first, second = a.get("visionGray"), b.get("visionGray")
    empty = np.empty((0, 2), dtype=float)
    if first is None or second is None or first.shape != second.shape or min(first.shape) < 24:
        return empty, empty
    sizes = np.asarray(first.shape[::-1], dtype=float)
    scale_a = sizes/[a["width"], a["height"]]
    scale_b = sizes/[b["width"], b["height"]]
    src = np.ascontiguousarray(((source+.5)*scale_a-.5).reshape(-1, 1, 2), dtype=np.float32)
    guess = np.ascontiguousarray(((target+.5)*scale_b-.5).reshape(-1, 1, 2), dtype=np.float32)
    config = dict(winSize=(15, 15), maxLevel=2, criteria=(cv2.TERM_CRITERIA_EPS | cv2.TERM_CRITERIA_COUNT, 20, .01),
                  flags=cv2.OPTFLOW_USE_INITIAL_FLOW, minEigThreshold=1e-4)
    measured, status, _ = cv2.calcOpticalFlowPyrLK(first, second, src, guess.copy(), **config)
    shift = np.linalg.norm((measured-guess).reshape(-1, 2), axis=1)
    keep = (status.ravel() != 0) & (shift <= 2.)
    if np.count_nonzero(keep) < 24:
        return empty, empty
    back, status_reverse, _ = cv2.calcOpticalFlowPyrLK(second, first, measured[keep], src[keep].copy(), **config)
    consistent = (status_reverse.ravel() != 0) & (np.linalg.norm((back-src[keep]).reshape(-1, 2), axis=1) <= .5)
    return source[keep][consistent], (measured[keep][consistent, 0]+.5)/scale_b-.5


def pnp(points, pixels, k):
    if len(points)<24:return None
    ok,rv,tv,idx=cv2.solvePnPRansac(np.asarray(points,np.float32),np.asarray(pixels,np.float32),k,None,iterationsCount=150,reprojectionError=2.5,confidence=.999,flags=cv2.SOLVEPNP_EPNP)
    if not ok or idx is None or len(idx)<20 or len(idx)/len(points)<.45:return None
    idx=idx.ravel();rv,tv=cv2.solvePnPRefineLM(np.asarray(points,np.float32)[idx],np.asarray(pixels,np.float32)[idx],k,None,rv,tv)
    transform=np.eye(4);transform[:3,:3]=cv2.Rodrigues(rv)[0];transform[:3,3]=tv.ravel()
    projected=cv2.projectPoints(np.asarray(points,np.float32)[idx],rv,tv,k,None)[0].reshape(-1,2)
    rms=float(np.sqrt(np.mean(np.sum((projected-np.asarray(pixels)[idx])**2,axis=1))))
    return transform,len(idx),rms

def visual_edge(a, b, *, subpixel=False):
    if a['desc'] is None or b['desc'] is None:return None
    matcher=cv2.BFMatcher(cv2.NORM_HAMMING)
    matches=matcher.knnMatch(a['desc'],b['desc'],k=2)
    reverse=matcher.match(b['desc'],a['desc']); rev={m.queryIdx:m.trainIdx for m in reverse}
    good=[m[0] for m in matches if len(m)==2 and m[0].distance<.72*m[1].distance and rev.get(m[0].trainIdx)==m[0].queryIdx]
    if len(good)<24:return None
    pa = np.array([a["keypoints"][m.queryIdx].pt for m in good])
    pb = np.array([b["keypoints"][m.trainIdx].pt for m in good])
    if subpixel:
        pa, pb = refine_tracks(a, b, pa, pb)
        d = continuous_depth_at(a, pa)
    else:
        d = depth_at(a, pa)
    valid = np.isfinite(d)
    found=pnp(backproject(pa[valid],d[valid],a['K']),pb[valid],b['K'])
    if found is None:return None
    t,n,rms=found # camera i -> camera j
    prior=np.linalg.inv(b['pose'])@a['pose'];delta=np.linalg.inv(prior)@t
    if np.linalg.norm(delta[:3,3])>.35 or Rotation.from_matrix(delta[:3,:3]).magnitude()>np.deg2rad(15):return None
    return t,n,rms

def vec(t):return np.r_[t[:3,3],Rotation.from_matrix(t[:3,:3]).as_rotvec()]
def tf(v):
    t=np.eye(4);t[:3,:3]=Rotation.from_rotvec(v[3:]).as_matrix();t[:3,3]=v[:3];return t


def surface_samples(frame):
    """Sample normals only where a depth neighborhood supports a surface."""
    d = frame["depth"]
    h, w = d.shape
    y, x = np.mgrid[1:h-1:3, 1:w-1:3]
    y, x = y.ravel(), x.ravel()
    neighbors = np.stack([d[y, x], d[y, x-1], d[y, x+1], d[y-1, x], d[y+1, x]], axis=1)
    valid = np.isfinite(neighbors).all(axis=1)
    valid &= np.ptp(np.where(np.isfinite(neighbors), neighbors, 0), axis=1) < 0.065
    x, y, depths = x[valid], y[valid], neighbors[valid]

    def at(idx, dx, dy):
        px = np.column_stack(((x+dx)*frame["width"]/w, (y+dy)*frame["height"]/h))
        return backproject(px, depths[:, idx], frame["K"])

    xyz = at(0, 0, 0)
    normals = np.cross(at(2, 1, 0)-at(1, -1, 0), at(4, 0, 1)-at(3, 0, -1))
    magnitude = np.linalg.norm(normals, axis=1)
    good = magnitude > 1e-9
    return xyz[good], normals[good]/magnitude[good, None]


def geometry_edge(source, target, normals, prior, tree=None):
    """Robust point-to-plane edge with overlap, rank and prior-drift gates."""
    if min(len(source), len(target)) < 100:
        return None
    tree = tree if tree is not None else cKDTree(target)
    estimate = prior.copy()
    for _ in range(10):
        xyz = source @ estimate[:3, :3].T + estimate[:3, 3]
        distance, index = tree.query(xyz)
        keep = distance < .075
        n = np.count_nonzero(keep)
        if n < 100 or n < len(source)*.45:
            return None
        xyz, q, normal = xyz[keep], target[index[keep]], normals[index[keep]]
        residual = np.einsum("ij,ij->i", xyz-q, normal)
        weight = (1 + (residual/.012)**2)**-.5
        jacobian = np.column_stack((normal, np.cross(xyz, normal)))
        step, _, rank, singular = np.linalg.lstsq(jacobian*weight[:, None], -residual*weight, rcond=1e-4)
        if rank < 6 or singular[-1]/singular[0] < .015:
            return None
        estimate = tf(step) @ estimate
        if np.linalg.norm(step) < .0001:
            break
    xyz = source @ estimate[:3, :3].T + estimate[:3, 3]
    distance, index = tree.query(xyz)
    keep = distance < .075
    n = int(np.count_nonzero(keep))
    if n < 100 or n < len(source)*.45:
        return None
    residual = np.einsum("ij,ij->i", xyz[keep]-target[index[keep]], normals[index[keep]])
    rms = float(np.sqrt(np.mean(residual*residual)))
    change = np.linalg.inv(prior) @ estimate
    if rms > .024 or np.linalg.norm(change[:3, 3]) > .18 or Rotation.from_matrix(change[:3, :3]).magnitude() > .16:
        return None
    return estimate, min(n, 150), max(1., rms/.008)


def observations(frames, mode, *, subpixel=False):
    priors = [f["pose"] for f in frames]
    edges = []
    counts = {"visual": 0, "geometric": 0, "joint": 0, "loop": 0, "pairs": 0}
    if mode == "prior":
        return priors, edges, counts
    surface = [surface_samples(f) for f in frames] if mode in ("geometry", "joint") else []
    trees = [cKDTree(points) if len(points) else None for points, _ in surface]
    for j, b in enumerate(frames):
        candidates = set(range(max(0, j-3), j))
        distant = [i for i in range(j-4) if np.linalg.norm(priors[i][:3, 3]-priors[j][:3, 3]) < 1.5]
        candidates.update(sorted(distant, key=lambda i: np.linalg.norm(priors[i][:3, 3]-priors[j][:3, 3]))[:4])
        for i in sorted(candidates):
            counts["pairs"] += 1
            visual = visual_edge(frames[i], b, subpixel=subpixel) if mode in ("visual", "joint") else None
            geometric = geometry_edge(surface[i][0], *surface[j], np.linalg.inv(priors[j]) @ priors[i], trees[j]) if surface else None
            if visual:
                counts["visual"] += 1
            if geometric:
                counts["geometric"] += 1
            if visual and geometric:
                relative = np.linalg.inv(visual[0]) @ geometric[0]
                if np.linalg.norm(relative[:3, 3]) <= .05 and Rotation.from_matrix(relative[:3, :3]).magnitude() <= .06:
                    counts["joint"] += 1
                    edges.append((i, j, *geometric))
                # Conflicting depth-only edges do not amplify a separate estimate.
            edge = visual or geometric
            if edge:
                counts["loop"] += int(j-i > 3)
                edges.append((i, j, *edge))
    return priors, edges, counts

def optimize(priors,edges):
    if not edges:return priors,{'visualEdges':0,'optimized':False}
    def poses(x):return [priors[0]]+[tf(x[i*6:i*6+6])@p for i,p in enumerate(priors[1:])]
    def residual(x):
        ps=poses(x); out=[]
        # ARKit priors keep scale, gravity and poorly textured regions stable.
        for i in range(len(ps)-1):out.extend(x[i*6:i*6+6]*np.array([12,12,12,20,20,20]))
        for i,j,t,n,rms in edges:
            predicted=np.linalg.inv(ps[j])@ps[i];delta=np.linalg.inv(t)@predicted
            weight=min(3.,np.sqrt(n/30))/max(1.,rms)
            out.extend(vec(delta)*np.array([35,35,35,45,45,45])*weight)
        return np.asarray(out)
    # Sparse numerical Jacobian: edges affect only the two endpoint poses.
    from scipy.sparse import lil_matrix
    n=len(priors)-1; jac=lil_matrix((6*(n+len(edges)),6*n),dtype=int)
    for i in range(n):jac[i*6:(i+1)*6,i*6:(i+1)*6]=1
    for row,(i,j,*_) in enumerate(edges,start=n):
        for a in (i,j):
            if a>0:jac[row*6:(row+1)*6,(a-1)*6:a*6]=1
    initial=np.zeros(6*n);opt=least_squares(residual,initial,jac_sparsity=jac.tocsr(),loss='soft_l1',max_nfev=60)
    if not opt.success or not np.isfinite(opt.x).all():return priors,{'visualEdges':len(edges),'optimized':False,'warning':'optimizer did not converge'}
    return poses(opt.x),{'visualEdges':len(edges),'optimized':True,'initialResidualRMS':float(np.sqrt(np.mean(residual(initial)**2))),'finalResidualRMS':float(np.sqrt(np.mean(residual(opt.x)**2)))}

def cloud(frames,poses):
    blocks=[]
    for f,p in zip(frames,poses):
        d=f['depth']; h,w=d.shape; y,x=np.mgrid[0:h:2,0:w:2];z=d[y,x]; good=np.isfinite(z)
        pixels=np.column_stack((x[good]*f['width']/w,y[good]*f['height']/h));points=backproject(pixels,z[good],f['K']);blocks.append(points@p[:3,:3].T+p[:3,3])
    a=np.concatenate(blocks)
    if len(a)<500:raise ValueError('not enough valid depth points')
    keys=np.floor(a/.012).astype(np.int64);_,idx=np.unique(keys,axis=0,return_inverse=True);idx=idx.ravel();count=np.bincount(idx);return np.column_stack([np.bincount(idx,weights=a[:,i])/count for i in range(3)])

def write_ply(path,a):
    header=f'ply\nformat binary_little_endian 1.0\nelement vertex {len(a)}\nproperty float x\nproperty float y\nproperty float z\nend_header\n'
    with open(path,'wb') as f:f.write(header.encode());f.write(a.astype('<f4').tobytes())

def main():
    from rp_rgbd import load_submap
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--submap")
    parser.add_argument("--max-frames", type=int, default=90)
    parser.add_argument("--mode", choices=["prior", "visual", "geometry", "joint"], default="visual")
    parser.add_argument("--subpixel", action="store_true", help="refine ORB matches photometrically and reject discontinuous depth")
    args = parser.parse_args()
    if args.subpixel and args.mode not in ("visual", "joint"):
        parser.error("--subpixel requires --mode visual or --mode joint")
    if args.archive.suffix.lower() == ".rpscan":
        frames, source = load_submap(args.archive, args.submap, args.max_frames, subpixel=args.subpixel)
    else:
        frames, source = load_archive(args.archive, subpixel=args.subpixel), {"input": "legacy_rgbd_json"}
    prior, edges, counts = observations(frames, args.mode, subpixel=args.subpixel)
    poses, report = optimize(prior, edges)
    args.output.mkdir(parents=True, exist_ok=True)
    write_ply(args.output / "prior.ply", cloud(frames, prior))
    write_ply(args.output / "refined.ply", cloud(frames, poses))
    np.save(args.output / "camera-to-world.npy", np.asarray(poses), allow_pickle=False)
    report.update(source, frames=len(frames), nonAdjacentEdges=counts["loop"], mode=args.mode, edgeCounts=counts,
                  visualEdges=counts["visual"], geometricEdges=counts["geometric"],
                  imageRegistration="orb_then_subpixel" if args.subpixel else "orb" if args.mode in ("visual", "joint") else "disabled",
                  warning="Pose residuals are not absolute survey accuracy; compare independently measured dimensions.")
    text = json.dumps(report, indent=2)
    (args.output / "visual-report.json").write_text(text, encoding="utf-8")
    print(text)
if __name__=='__main__':main()
