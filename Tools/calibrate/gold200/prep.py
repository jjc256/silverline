import sys
import rawpy,numpy as np,cv2
from pathlib import Path
p=Path(sys.argv[1]).resolve()
root=next(p.glob('gold200-*'))
for frame in [13,17,18]:
  channels=[]
  for name in ['red','green','blue']:
    file=next((root/f'film-scans/frame{frame}').glob(f'*-{name}-*'))
    with rawpy.imread(str(file)) as r:
      k='RGB'.index(name[0].upper())
      y,x=np.argwhere(r.raw_pattern==k)[0]
      a=r.raw_image_visible[y::2,x::2].astype(np.float32)-r.black_level_per_channel[k]
      channels.append(cv2.resize(a,(1100,734),interpolation=cv2.INTER_AREA))
  channels=np.stack(channels,-1)
  np.save(p/f'film{frame}.npy',channels)
  a=channels/np.percentile(channels,99.7,axis=(0,1))
  cv2.imwrite(str(p/f'film{frame}.jpg'),(np.clip(a,0,1)*255).astype('uint8')[:,:,::-1])
