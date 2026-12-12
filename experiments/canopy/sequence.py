"""Multi-plane LV01 regression fixture. Analytic occlusion mask and clean plate
are retained ONLY for external scoring, never sent to the player."""
import sys,math
from pathlib import Path
from PIL import Image,ImageDraw
import numpy as np
import subprocess as sp, re,struct
def stream(name,ratio):
    p=sp.Popen(['ffmpeg','-v','error','-y','-f','rawvideo','-pix_fmt','rgb24','-s','1920x1080','-r','60','-i','-','-vf',f'scale={ratio}:flags=lanczos:out_color_matrix=bt709,format=yuv420p','-preset','veryfast','-threads','3','-c:v','libx264','-colorspace','bt709','-crf','17','-tune','zerolatency','-x264-params','aud=1:keyint=60:bframes=0','-f','h264',f'build/{name}.264'],stdin=sp.PIPE)
    return p
def pack(name):
    frames=[]
    for nal in re.split(b'\x00\x00(?:\x00)?\x01',Path('build/'+name+'.264').read_bytes()):
        if not nal: continue
        if nal[0]&31 == 9: frames.append([])
        frames[-1].append(nal)
    assert len(frames)==90
    with open('build/'+name+'.lv','wb') as out:
        for i, frame in enumerate(frames):
            for kind,types,size in [(1,(7,8),2),(2,(1,5,6),4)]:
                data=b''.join(len(n).to_bytes(size,'big')+n for n in frame if n[0]&31 in types)
                if data: out.write(struct.pack('<4sB3xIQ', b'LV01', kind,len(data),i*1000000//60)+data)

def render(name,seed,b):
    rng=np.random.default_rng(seed)
    W,H=4608,1800
    Y,X=np.ogrid[:H,:W]
    base=np.array(Image.fromarray(rng.normal(0,15,(H//30,W//30)).astype('f')).resize((W,H),3))
    base+=np.array(Image.fromarray(rng.normal(0,12,(H//6,W//6)).astype('f')).resize((W,H),3))
    sky=Y<900+75*np.sin(.004*X)+64*np.cos(.009*X)
    rgb=np.stack([np.where(sky,k+base*.45,j+base) for k,j in zip((166,189,202),(88,110,66))],2)
    if b:rgb=rgb*.68+np.array((19,10,8))
    plate=Image.fromarray(np.uint8(rgb.clip(0,255)));del rgb
    brush=ImageDraw.Draw(plate)
    def color(c,z):return tuple(max(3,min(250,int((i+z)*(.77 if b else 1)))) for i in c)
    for j in range(120):
        x=rng.uniform(0,W);y=rng.uniform(640,920);h=rng.uniform(90,430)
        brush.line((x,y+h*.54,x+5,y-h*.6),fill=(59,56,40),width=int(h/25))
        for t in range(15):
            u,v=rng.normal(x,h*.14),rng.normal(y-h*.38,h*.12)
            tone=rng.normal(0,24)
            for k in range(75):
                i,l=rng.normal(u,16),rng.normal(v,11)
                brush.ellipse((i,l,i+rng.uniform(2,10),l+rng.uniform(2,6)),fill=color((79,103,54),tone+rng.normal(0,17)))
    for j in range(42000):
        x=rng.uniform(0,W);y=rng.uniform(805,1630);t=rng.uniform(3,29)
        brush.line((x,y,x+t*.42,y-t),fill=color((109,133,67),rng.normal(0,38)),width=int(rng.integers(1,4)))
    for j in range(3):brush.line((0,790+j*24,W,349+j*24),fill=(31,35,34),width=j+2)
    p=stream(name,'1280:720' if b else '1600:900')
    with open('build/'+name+'.mask','wb') as out:
        for i in range(90):
            a=.24*np.sin(i*.112+.23)+.09*np.cos(.063*i) if not b else .205*np.sin(.153*i-.7)-.11*np.sin(.045*i)
            if 49<=i<57 and not b:a=.24*np.sin(49*.112+.23)+.09*np.cos(.063*49)
            if name=='canyon':
                a=.19*np.sin(.146*i+.32)+.03*np.cos(.205*i)
            F=1450 if not b else 1660
            k=math.tan(a)/F;d=1+960*k;cx=2140+1.93*i;cy=891+40*math.sin(.117*i)
            mat=((1-cx*k)/d,0,cx+(F*math.tan(a)-960)/d,(-cy*k+.035*math.cos(.1*i))/d,1/(d*math.cos(a)),cy-(540/math.cos(a)+960*.035*math.cos(.1*i))/d,-k/d,0)
            fr=plate.transform((1920,1080),Image.Transform.PERSPECTIVE,mat,Image.Resampling.BILINEAR)
            draw=ImageDraw.Draw(fr)
            for j in range(-4,6):
                u=920+414*j-1880*a-3*i
                draw.line((u,215,u-76,995),fill=(47,54,42),width=10 if b else 6)
                draw.line((u,274,u+408,329),fill=(32,33,26),width=3)
            region=(560,352,1360,864)
            back=np.array(fr.crop(region))
            yy,xx=np.ogrid[0:850,0:620]
            x=xx.astype('f')-310;y=yy.astype('f')-380
            dx=round(650+62*np.sin(.078*i)+17*np.sin(.21*i))
            dy=round(237+12*np.cos(.173*i))
            if name=='canyon':
                dx=round(650+82*np.cos(.095*i)-20*np.sin(.18*i))
                dy=round(222+40*np.sin(.134*i))
            r=x+.15*y+(.048 if b else .024)*y*np.sin(.103*i)
            v=y+9*np.sin(.18*i+x*.01)
            body=((r/106)**2+((v+26)/213)**2<1)|(((x-12)/78)**2+((y+191)/94)**2<1)|((np.abs(r)<92+.14*y)&(v>15)&(y<324))
            body &= ~((abs(r+24)<16)&(abs(v+24)<77))
            elbow=145+28*np.sin(.15*i)
            thin=((abs(r-elbow-.13*y)<10)&(abs(y+46)<238)) | ((abs(r+161+.37*y)<4)&(abs(y+40)<214))
            thin |= ((abs(v+98-14*np.cos(.02*r+i*.1))<5)&(abs(r)<174))
            for j in range(6):
                thin|=(abs(r-91-j*6-7*np.sin(y*.06+i*.25))<1.6)&(y<-128)&(y>-268)
            tex=8*np.sin(r*.044)+9*np.cos(v*.069)+12*((r+.53*v)%62<4)+17*np.sin(.008*r+.012*v)
            fabric=np.array((62,78,56) if not b else (71,69,67))
            if name=='canyon':fabric=np.array((94,110,115))
            clr=fabric+tex[...,None]
            clr[thin]=np.array([104,106,95])+np.sin(.12*v[thin,None])*27
            fg=Image.fromarray(np.uint8(clr.clip(0,255)))
            fr.paste(fg,(dx,dy),Image.fromarray((body|thin).astype('u1')*255))
            reg=np.zeros((1120,1920),'u1')
            reg[dy:dy+850,dx:dx+620]=np.where(body,1,np.where(thin,2,0))
            out.write(np.dstack((back,reg[352:864,560:1360])).tobytes())
            p.stdin.write(fr.tobytes())
    p.stdin.close();assert p.wait()==0;pack(name)
for name,seed,b in [('grove',173,False),('dusk',8961,True),('canyon',92135,True)]:
    if name in sys.argv:render(name,seed,b)
