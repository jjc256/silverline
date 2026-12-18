import sys
import cv2,numpy as np
from pathlib import Path
p=Path(sys.argv[1]).resolve()
cv2.setRNGSeed(981)
w=np.array([.2126,.7152,.0722])
def linear(rgb):
 return np.where(rgb<=.04045,rgb/12.92,((rgb+.055)/1.055)**2.4)
def load(n,tag='run'):
 run=Path((p/f'{tag}{n}.txt').read_text().strip())
 rgb=cv2.imread(str(run/'scan.tiff'))[:,:,::-1]/255.
 return cv2.resize(rgb,(1080,720),interpolation=cv2.INTER_AREA)
def gray(a):
 lo,hi=np.percentile(a,[1,99]); u=np.uint8(np.clip((a-lo)/(hi-lo),0,1)*255)
 return cv2.createCLAHE(2,(8,8)).apply(u)
def align(n, registration_dir=None):
 base=load(n)
 film=np.load(p/f'film{n}.npy')
 # Left and right clear borders are visible in all three scans.
 border=np.median(np.concatenate([film[35:690,6:16],film[35:690,-12:-4]],1),axis=1)
 d=-np.log10(np.clip(film/np.maximum(np.median(border,axis=0),1),.0001,1))
 d=d[20:700,42:1058]
 sift=cv2.SIFT_create(nfeatures=5000,contrastThreshold=.015)
 k1,a=sift.detectAndCompute(gray(base@w),None)
 candidates=[]
 for orientation in range(8):
  oriented=np.flip(d,axis=tuple(i for i in range(2) if orientation&(1<<i))) if orientation else d
  if orientation & 4: oriented=np.swapaxes(oriented,0,1)
  k2,b=sift.detectAndCompute(gray(oriented@w),None)
  good=[m for m,k in cv2.BFMatcher().knnMatch(b,a,k=2) if m.distance<.76*k.distance]
  if len(good)<12: continue
  src=np.float32([k2[m.queryIdx].pt for m in good]);dst=np.float32([k1[m.trainIdx].pt for m in good])
  H,inliers=cv2.findHomography(src,dst,cv2.RANSAC,5)
  if H is not None: candidates.append((int(inliers.sum()),H,oriented,orientation,src[inliers[:,0]>0],dst[inliers[:,0]>0]))
 count,H,d,orientation,src,dst=max(candidates,key=lambda x:x[0])
 assert count>=15,(n,count)
 target=cv2.warpPerspective(d,H,(1080,720))
 mask=cv2.warpPerspective(np.ones(d.shape[:2],np.float32),H,(1080,720))
 # Compare robust region averages. Restrict to neighborhoods near verified matches.
 points=[]
 for y in range(25,695,20):
  for x in range(25,1055,20):
   if np.min(np.linalg.norm(dst-[x,y],axis=1))>115: continue
   region=np.s_[y-8:y+9,x-8:x+9]
   if np.min(mask[region])<.99: continue
   b=np.median(base[region],axis=(0,1)); t=np.median(target[region],axis=(0,1))
   if .17<b@w<.88 and max(b)<.99 and min(t)>.035:
    points.append((x,y,*b,*t))
 print(n,count,len(points),flush=True)
 np.save(p/f'aligned{n}.npy',points)
 if registration_dir is not None:
  np.save(registration_dir / 'barn-homography.npy', H)
  np.save(registration_dir / 'barn-orientation.npy', orientation)
if __name__ == "__main__":
    align(13, Path(sys.argv[2]) if len(sys.argv) > 2 else None)
