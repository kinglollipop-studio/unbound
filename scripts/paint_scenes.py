"""Paint the app's watercolor scenes from noise. The artwork is Unbound's own.

    python3 scripts/paint_scenes.py OUT    (needs numpy and opencv-python-headless)

Writes a day and a night PNG for each scene. For PaintedScenes.xcassets, convert each one with
`sips -s format heic -s formatOptions 55 IN.png --out OUT.heic`.
"""
import os, sys
import cv2, numpy as np
W,H=960,512
def rnd(seed): return np.random.default_rng(seed)
def fbm(seed,fx,fy,o=5,w=W,h=H):
    r=rnd(seed); out=np.zeros((h,w),'float32'); a=1;t=0
    for i in range(o):
        g=r.random((max(2,int(fy*2**i))+3,max(2,int(fx*2**i))+3)).astype('float32')
        out+=a*cv2.resize(g,(w,h),interpolation=cv2.INTER_CUBIC); t+=a; a*=.5
    return out/t
def hx(s): return np.array([int(s[i:i+2],16) for i in(0,2,4)],'float32')/255
def paint(paper,layers,seed,dark=False,fade=.30,w=W,h=H):
    img=np.ones((h,w,3),'float32')*hx(paper)
    yy,xx=np.mgrid[0:h,0:w].astype('float32'); yy/=h; xx/=w
    grain=fbm(seed+99,w/7,h/7,2,w,h)-.5
    for i,L in enumerate(layers):
        s=seed*31+i*7
        wob=(fbm(s,6,6,6,w,h)-.5)
        if L['k']=='hill':
            r=fbm(s+1,L.get('f',2.2),1,4,w,h)[0]; r=(r-r.min())/(np.ptp(r)+1e-6)
            d=(yy+wob*.035)-(L['y']-L['a']*r[None,:])
        elif L['k']=='sky': d=np.full((h,w),.5,'float32')
        elif L['k']=='disc':
            d=L['r']-np.hypot((xx-L['x'])*w/h,yy-L['y'])+wob*.022
        elif L['k']=='blob':
            d=L['r']-np.hypot((xx-L['x'])*w/h*L.get('sx',1),(yy-L['y'])*L.get('sy',1))+wob*L.get('wob',.35)
        elif L['k']=='water':
            d=(yy-L['y'])+wob*.01
        m=np.clip(d*h/2.2+.5,0,1)
        edge=np.exp(-np.clip(d,0,1)/.011)*m
        body=L['d']*(.62+.95*(fbm(s+3,3.2,3,5,w,h)-.25))
        if L['k']=='hill': body*=np.clip(1.12-(d/ L.get('len',.38)),.18,1.1)
        if L['k']=='sky': body*=np.clip(1-abs(yy-L['y'])/L['h'],0,1)**1.3
        if L['k']=='water':
            st=fbm(s+4,3,38,3,w,h); body*=.35+1.3*np.clip(st-.35,0,1)
        dens=np.clip(m*body+edge*L['d']*L.get('e',.28)+grain*.13*m*L['d'],0,1)[...,None]
        c=hx(L['c'])
        img=img*(1-dens)+c*dens if dark else img*(1-dens*(1-c)*1.12)
    img+=((fbm(seed+5,w/3,h/3,1,w,h)-.5)*(.018))[...,None]
    if fade:
        f=np.clip((yy-(1-fade))/fade,0,1); f=(f*f*(3-2*f))[...,None]
        img=img*(1-f)+hx(paper)*f
    return (np.clip(img,0,1)*255).astype('uint8')[...,::-1]
S=lambda **k:k
quiet=[S(k='sky',c='C9D3CC',d=.6,y=.2,h=.5),S(k='hill',c='A9B4A4',d=.55,y=.47,a=.17,f=3),S(k='hill',c='7E8F78',d=.7,y=.53,a=.10,f=2),
 S(k='water',c='6E8B93',d=.75,y=.55),S(k='disc',c='D98A5C',d=.55,x=.30,y=.24,r=.06)]
start=[S(k='sky',c='EAD3B4',d=.7,y=.3,h=.6),S(k='hill',c='C9925F',d=.5,y=.58,a=.10,f=1.6),S(k='hill',c='A8794E',d=.55,y=.70,a=.16,f=1.4),S(k='hill',c='6F6A45',d=.7,y=.86,a=.12,f=2.2,len=.3)]
off=[S(k='sky',c='B7BEC4',d=.75,y=.3,h=.6),S(k='blob',c='87919A',d=.5,wob=.2,x=.42,y=.33,r=.17,sx=.5,sy=1.5),S(k='blob',c='727E8A',d=.45,wob=.2,x=.66,y=.42,r=.14,sx=.5,sy=1.6),S(k='hill',c='77806F',d=.7,y=.80,a=.12,f=2)]
def night(ls,cs):
    return [dict(l,c=c,d=min(1,l['d']*.8)) for l,c in zip(ls,cs)]
# Paintings on a clear background, so they sit on any theme.
OUT=sys.argv[1]; os.makedirs(OUT,exist_ok=True)
def ramp(t): t=np.clip(t,0,1); return t*t*(3-2*t)
def lift(im,bg):
    """Take the flat background back out, leaving color and alpha."""
    p=im[...,::-1].astype('float32')/255; b=hx(bg)
    a=np.maximum((p-b)/(1-b+1e-6),(b-p)/(b+1e-6)).max(-1)
    a=np.clip(a*1.02,0,1); f=np.clip((p-b)/np.maximum(a,1e-3)[...,None]+b,0,1)
    return f,a
def scene(n,ls,cs,sd,w,h,soft):
    for night_,bg in((0,'F8F7F4'),(1,'141414')):
        im=paint(bg,night(ls,cs) if night_ else ls,sd,bool(night_),fade=.34,w=w,h=h)
        f,a=lift(im,bg)
        yy,xx=np.mgrid[0:h,0:w].astype('float32'); yy/=h; xx/=w
        if soft: a=a*ramp(xx/.2)*ramp((1-xx)/.2)*ramp(yy/.22)
        a[a<.012]=0
        out=np.dstack([f[...,::-1],a]); cv2.imwrite(f'{OUT}/{n}{"-night" if night_ else ""}.png',(out*255).round().astype('uint8'))
wide=[S(k='sky',c='F2B98F',d=.75,y=.42,h=.55),S(k='disc',c='E0855A',d=.72,x=.70,y=.42,r=.12),
 S(k='hill',c='B9A7A0',d=.55,y=.64,a=.24,f=2.6),S(k='hill',c='8E9C82',d=.7,y=.74,a=.2,f=3.2),S(k='hill',c='5F7458',d=.85,y=.88,a=.18,f=2.4,len=.3)]
scene('scene-morning',wide,['5B2F22','E07A4E','5A4A50','43564A','2F4636'],4,1560,560,False)
scene('scene-quiet',quiet,['2C3836','3A4C48','33433D','4A7480','C98458'],11,960,512,True)
scene('scene-start',start,['4A3826','7D5636','664A2E','45432C'],8,960,512,True)
scene('scene-offline',off,['323A42','56626C','485561','3A4234'],15,960,512,True)
