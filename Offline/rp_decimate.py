"""Bounded edge contractions for a TSDF display mesh whose quadric draft failed."""
import numpy as np
from scipy.sparse import csr_matrix


def bounded_preview(vertices, faces, target, limit):
    # Each radius bounds the distance of every original vertex in its cluster
    # from its current representative. No merge can move them farther than limit.
    points = np.array(vertices, dtype=np.float64, copy=True)
    faces = np.asarray(faces, dtype=np.int32)
    radii = np.zeros(len(points))
    for _ in range(32):
        if len(faces) <= target:
            break
        pairs = np.concatenate([faces[:, [0, 1]], faces[:, [1, 2]], faces[:, [2, 0]]])
        pairs.sort(axis=1)
        edges, counts = np.unique(pairs, axis=0, return_counts=True)
        boundary = np.zeros(len(points), dtype=bool)
        boundary[edges[counts != 2]] = True
        a, b = edges.T
        adj = csr_matrix((np.ones(2*len(a), dtype=np.int32), (np.r_[a,b], np.r_[b,a])),
                         shape=(len(points), len(points)))
        lengths = np.linalg.norm(points[a] - points[b], axis=1)
        # Place the representative nearer the endpoint with the larger history
        # radius. For a boundary-adjacent collapse its boundary endpoint is fixed.
        shift = np.clip((lengths + radii[b] - radii[a])/2, 0, lengths)
        shift[boundary[a]] = 0
        shift[boundary[b]] = lengths[boundary[b]]
        cost = np.maximum(radii[a]+shift, radii[b]+lengths-shift)
        degree = np.diff(adj.indptr)
        candidates = np.flatnonzero(~(boundary[a] & boundary[b]) & (counts == 2) & (cost <= limit)
                                    & (degree[a] >= 4) & (degree[b] >= 4))
        if not len(candidates):
            break
        # An interior manifold edge can collapse only when its endpoints
        # share exactly the two opposite vertices of its incident triangles.
        blocked = np.zeros(len(points), dtype=bool)
        chosen = []
        needed = (len(faces) - target + 1)//2
        for edge in candidates[np.argsort(cost[candidates], kind="stable")]:
            u, v = edges[edge]
            if blocked[u] or blocked[v]:
                continue
            left = adj.indices[adj.indptr[u]:adj.indptr[u+1]]
            right = adj.indices[adj.indptr[v]:adj.indptr[v+1]]
            if len(np.intersect1d(left, right, assume_unique=True)) != 2:
                continue
            chosen.append(edge)
            # Disjoint neighborhoods keep simultaneous contractions independent.
            for node in (u, v):
                blocked[adj.indices[adj.indptr[node]:adj.indptr[node+1]]] = True
        if not chosen:
            break
        chosen = np.asarray(chosen)
        u, v = edges[chosen].T
        moved = points.copy()
        fraction = shift[chosen]/np.maximum(lengths[chosen], np.finfo(float).tiny)
        moved[u] = moved[v] = points[u] + (points[v] - points[u])*fraction[:, None]
        link = np.arange(len(points), dtype=np.int32)
        link[v] = u
        remapped = link[faces]
        kept = np.all(remapped != np.roll(remapped, 1, axis=1), axis=1)
        touched = np.any(points != moved, axis=1)
        ring = faces[kept & np.any(touched[faces], axis=1)]
        def normals(x):
            return np.cross(x[ring[:, 1]] - x[ring[:, 0]], x[ring[:, 2]] - x[ring[:, 0]])
        before, after = normals(points), normals(moved)
        # Reject flattening or flipping a surviving triangle.
        good = np.einsum("ij,ij->i", before, after) > 0.25*np.linalg.norm(before,axis=1)*np.linalg.norm(after,axis=1)
        invalid = np.zeros(len(points), dtype=bool)
        invalid[ring[~good]] = True
        chosen = chosen[~invalid[u] & ~invalid[v]][:needed]
        if not len(chosen):
            break
        u, v = edges[chosen].T
        points[u] = moved[u]
        radii[u] = cost[chosen]
        link = np.arange(len(points), dtype=np.int32)
        link[v] = u
        faces = link[faces]
        faces = faces[np.all(faces != np.roll(faces, 1, axis=1), axis=1)]
    if len(faces) > target:
        return None
    used, indices = np.unique(faces.ravel(), return_inverse=True)
    return points[used], indices.reshape(-1, 3).astype(np.int32)
