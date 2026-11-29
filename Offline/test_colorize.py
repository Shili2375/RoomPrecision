import unittest, base64, tempfile, json, struct
from pathlib import Path
import numpy as np
import cv2
from colorize import FACE, fuse, unalign, write_glb, write_ply
class ColorTests(unittest.TestCase):
    def test_visibility(self):
        rgb=np.zeros((100,100,3),np.uint8);rgb[:]=(10,30,220)
        depth=np.ones((50,50),dtype='<f4')*2;conf=np.full(depth.shape,2,np.uint8)
        enc=lambda x:base64.b64encode(x).decode()
        f=dict(width=100,height=100,depthWidth=50,depthHeight=50,intrinsics=[80,80,50,50],cameraToWorld=np.eye(4).flatten(order='F').tolist(),jpeg=enc(cv2.imencode('.jpg',rgb)[1]),depthLE=enc(depth.tobytes()),confidence=enc(conf.tobytes()))
        a=np.array([[0,0,-2],[0,0,-3],[10,0,-2],[0,0,2]],dtype='<f4')
        colors,linear,counts=fuse(a,[f],0)
        self.assertEqual(counts.tolist(),[1,0,0,0]);self.assertGreater(colors[0,0],200);self.assertLess(colors[0,2],30)
        self.assertTrue(np.isfinite(linear).all())
    def test_rotation(self):
        np.testing.assert_allclose(unalign(np.array([[0,0,-1.]]),90),[[1,0,0]],atol=1e-8)
    def test_glb(self):
        a=np.array([[0,0,0],[1,0,0],[0,1,0]],dtype='<f4');f=np.zeros(1,dtype=FACE);f['n']=3;f['ids']=[[0,1,2]]
        with tempfile.TemporaryDirectory() as d:
            path=Path(d)/'a.glb';write_glb(path,a,f,np.ones_like(a));b=path.read_bytes();magic,version,size,jlen,tag=struct.unpack('<IIIII',b[:20])
            self.assertEqual((magic,version,size),(0x46546c67,2,len(b)));doc=json.loads(b[20:20+jlen]);self.assertEqual(doc['meshes'][0]['primitives'][0]['attributes']['COLOR_0'],1)
            write_ply(Path(d)/'a.ply',a,f,np.zeros((3,3),np.uint8),np.ones(3,np.uint16))
            self.assertIn(b'property ushort observations',(Path(d)/'a.ply').read_bytes())
if __name__=='__main__':unittest.main()
