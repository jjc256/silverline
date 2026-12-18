import sys
import cv2,numpy as np,json
from pathlib import Path
from scipy.optimize import least_squares
p=Path(sys.argv[1]).resolve()
from fit import linear, load
# Coordinates in the portrait comparison previews (433 by 650).
points={
17:[(275,155,292,202),(189,181,223,231),(234,204,270,242),(171,300,189,330),(230,278,235,302),(207,327,222,340),(128,430,133,419),(77,464,94,450),(122,506,141,475),(131,572,143,531),(55,164,116,149),(322,143,355,181),(238,570,236,555),(359,320,379,375),(80,75,155,92),(100,240,136,224),(397,575,393,577)],
18:[(264,262,274,255),(237,279,246,270),(155,318,162,312),(198,362,213,352),(257,387,270,389),(116,462,150,426),(170,469,220,481),(129,554,133,552),(100,592,85,568),(281,521,263,553),(165,479,139,460),(53,70,56,70),(109,160,108,165),(343,95,369,102),(46,251,44,215),(385,302,378,286),(335,538,335,547),(382,422,376,385)]}
def film_target(n):
 f=np.load(p/f'film{n}.npy')
 clear=np.median(np.concatenate([f[35:690,6:16],f[35:690,-12:-4]],1),axis=(0,1))
 return np.clip(1-f/clear,.001,1)
def samples(n,tag):
 if n==13:
  pts=np.load(p/'aligned13.npy'); d=pts[:,5:]; target=1-10**(-d)
  img=load(n,tag)
  src=np.array([np.median(img[int(y)-8:int(y)+9,int(x)-8:int(x)+9],axis=(0,1)) for x,y in pts[:,:2]])
  return src,target
 run=Path((p/f'{tag}{n}.txt').read_text().strip())
 img=cv2.resize(cv2.imread(str(run/'scan.tiff'))[:,:,::-1]/255.,(433,650))
 ref=cv2.resize(cv2.flip(cv2.rotate(film_target(n),cv2.ROTATE_90_COUNTERCLOCKWISE),1),(433,650))
 def avg(a,x,y): return np.median(a[y-5:y+6,x-5:x+6],axis=(0,1))
 return np.array([avg(img,x,y) for x,y,a,b in points[n]]),np.array([avg(ref,a,b) for x,y,a,b in points[n]])
def chroma(rgb):
 a=np.log(np.maximum(rgb,.008)); return a[:,[0,2]]-a[:,[1]]
if __name__ == "__main__":
 train=[]
 for n in (13,17):
  a,b=samples(n,'run');train.append((chroma(linear(a)),chroma(b)))
 def residual(params):
  M=params.reshape(2,2)
  return np.concatenate([((x@M.T-y)/np.sqrt(len(x))).ravel() for x,y in train]+[(.25*(M-np.eye(2))).ravel()])
 M=least_squares(residual,np.eye(2).ravel(),loss='soft_l1',f_scale=.025).x.reshape(2,2)
 print(M)
 (p/'matrix.json').write_text(json.dumps(M.tolist()))
 if len(sys.argv) > 2 and sys.argv[2] == "--verify":
  for n in (13,17,18):
   a,b=samples(n,'run')
   c,_=samples(n,'after')
   target=chroma(b)
   before=np.linalg.norm(chroma(linear(a))-target,axis=1)
   after=np.linalg.norm(chroma(linear(c))-target,axis=1)
   print(n,len(a),before.mean(),after.mean(),np.median(before),np.median(after))
