import unittest
import tempfile
import base64, json, subprocess, sys
from pathlib import Path
import numpy as np
import cv2
from refine import (matrix, pnp, optimize, tf, cloud, write_ply, load_archive, visual_edge,
                    continuous_depth_at, refine_tracks, AXIS)

class Tests(unittest.TestCase):
    def test_pnp(self):
        rng=np.random.default_rng(8);p=rng.uniform([-1,-1,2],[1,1,4],(200,3));k=matrix([500,500,320,240]);t=tf([.06,-.02,.03,.01,-.02,.03]);rv=cv2.Rodrigues(t[:3,:3])[0];q=cv2.projectPoints(p,rv,t[:3,3],k,None)[0].reshape(-1,2);q[:30]+=50
        r=pnp(p,q,k);self.assertIsNotNone(r);np.testing.assert_allclose(r[0],t,atol=1e-4)
    def test_graph(self):
        a=np.eye(4);b=tf([.12,0,0,0,0,0]);target=tf([-.1,0,0,0,0,0]);ps,r=optimize([a,b],[(0,1,target,120,.8)])
        self.assertTrue(r['optimized']);self.assertLess(abs(ps[1][0,3]-.1),.01);self.assertLess(r['finalResidualRMS'],r['initialResidualRMS'])
    def test_no_edges(self):
        prior=[np.eye(4)];ps,r=optimize(prior,[]);self.assertFalse(r['optimized']);np.testing.assert_equal(ps,prior)
    def test_archive_visual_edge(self):
        rng=np.random.default_rng(3);w,h=640,480;gray=np.zeros((h,w),np.uint8)
        for x,y in rng.integers([20,20],[w-20,h-20],(500,2)):cv2.circle(gray,(int(x),int(y)),int(rng.integers(2,7)),int(rng.integers(80,255)),-1)
        shifted=cv2.warpAffine(gray,np.float32([[1,0,-10],[0,1,0]]),(w,h));k=[500,500,320,240];d=np.full((120,160),2,dtype='<f4');c=np.full(d.shape,2,np.uint8)
        def encode(a):return base64.b64encode(a).decode()
        def frame(im,x):return dict(width=w,height=h,depthWidth=160,depthHeight=120,intrinsics=k,cameraToWorld=(tf([x,0,0,0,0,0])@AXIS).flatten(order='F').tolist(),jpeg=encode(cv2.imencode('.jpg',im)[1]),depthLE=encode(d.tobytes()),confidence=encode(c.tobytes()),timestamp=x)
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp)/'archive.json';p.write_text(json.dumps(dict(version=1,frames=[frame(gray,0),frame(shifted,.055)])))
            a,b=load_archive(p);edge=visual_edge(a,b);self.assertIsNotNone(edge);self.assertAlmostEqual(edge[0][0,3],-.04,delta=.01)
            out=Path(tmp)/'out';subprocess.run([sys.executable,str(Path(__file__).with_name('refine.py')),str(p),str(out)],check=True,capture_output=True);self.assertTrue((out/'refined.ply').exists());self.assertEqual(json.loads((out/'visual-report.json').read_text())['visualEdges'],1)
            a, b = load_archive(p, subpixel=True)
            edge = visual_edge(a, b, subpixel=True)
            self.assertIsNotNone(edge)
            self.assertAlmostEqual(edge[0][0, 3], -.04, delta=.004)

    def test_subpixel_tracks_recover_fractional_image_motion(self):
        rng = np.random.default_rng(2026)
        first = np.zeros((240, 320), dtype=np.uint8)
        for x, y in rng.integers((20, 20), (299, 219), (120, 2)):
            cv2.rectangle(first, (int(x), int(y)), (int(x+4), int(y+5)), int(rng.integers(90, 255)), -1)
        first = cv2.GaussianBlur(first, (5, 5), .8)
        delta = np.array([.375, -.4375])
        second = cv2.warpAffine(first, np.float32([[1, 0, delta[0]], [0, 1, delta[1]]]), (320, 240))
        points = cv2.goodFeaturesToTrack(first, 150, .02, 6).reshape(-1, 2)
        a, b = (dict(visionGray=image, width=320, height=240) for image in (first, second))
        source, measured = refine_tracks(a, b, points, points.copy())
        self.assertGreater(len(source), 50)
        self.assertLess(np.median(np.linalg.norm(measured-source-delta, axis=1)), .07)

    def test_subpixel_depth_interpolation_rejects_edges_and_missing_neighbors(self):
        frame = dict(depth=np.array([[1., 1.01, 2., 2.], [1.01, 1.02, 2., np.nan]]), width=4, height=2)
        depths = continuous_depth_at(frame, [[.5, .5], [1.5, .5], [2.5, .5], [3., 0.]])
        self.assertAlmostEqual(depths[0], 1.01)
        self.assertTrue(np.isnan(depths[1:]).all())
    def test_cloud(self):
        frame=dict(depth=np.ones((50,50)),width=50,height=50,K=matrix([40,40,25,25]));a=cloud([frame],[np.eye(4)]);self.assertTrue(np.allclose(a[:,2],1));
        with tempfile.TemporaryDirectory() as d:
            p=Path(d)/'a.ply';write_ply(p,a);self.assertIn(b'binary_little_endian',p.read_bytes()[:100])
if __name__=='__main__':unittest.main()
