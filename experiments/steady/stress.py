from pathlib import Path
import numpy as np
from PIL import Image,ImageDraw,ImageFont
import sys
from math import sin,cos
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'canopy'))
from sequence import stream,pack
rng=np.random.default_rng(108)
def draw_scene(name,ratio):
 bg=Image.new('RGB',(3100,1500),'#37586b');p=ImageDraw.Draw(bg)
 for y in range(1500):
  p.line((0,y,3100,y),(40+y//27,87+y//16,145+y//15))
 for x in range(0,3100,29):
  y=int(700+120*sin(x*.02)+100*sin(x*.004))
  p.rectangle((x,y,x+29,1500),'#223d51')
  for v in range(y+12,1499,17):
   if rng.random()<.77:p.rectangle((x+4,v,x+13,v+5),rng.choice(['#2c5868','#c6bd83','#94c4d4']))
 for x in range(0,3100,334):
  p.line((x,250,x,1500),'#293542',6)
  for n in range(3):
   p.line([(x+t,int(278+17*n+65*sin(t*3.14159/334))) for t in range(335)],'#152a40',2+n)
 for i in range(23000):
  x=int(rng.uniform(0,3100));y=int(1050+100*sin(x*.04)+rng.normal(0,85))
  p.line((x,y,x+7,y-14),tuple(map(int,rng.uniform([18,37,29],[120,170,99]))),int(rng.integers(1,6)))
 font=ImageFont.truetype('/System/Library/Fonts/Supplemental/Arial Bold.ttf',33)
 proc=stream(name,ratio)
 for i in range(90):
  x=5.24*min(i,38)-6.76*max(i-47,0)+.65*sin(i*.27)
  y=16*sin(i*.12)+.5*i
  img=bg.transform((1920,1080),Image.Transform.AFFINE,(1,0,586+x,0,1,135+y),Image.Resampling.BICUBIC)
  p=ImageDraw.Draw(img)
  u=835+int(74*sin(i*.065));v=603+int(2*sin(i*.3))
  p.rounded_rectangle((u-80,v-62,u+81,936),24,fill='#54302f')
  p.ellipse((u-54,v-162,u+54,v-41),fill='#663c2d')
  for j in [-1,1]:
   p.line((960+4*j,540,960+17*j,540),'#f9ffff',3)
   p.line((960,540+4*j,960,540+17*j),'#f9ffff',3)
  p.text((960,880),'Hold the line. Watch the skyline.',font=font,anchor='mm',fill='white',stroke_width=2,stroke_fill='#0a1016')
  proc.stdin.write(img.tobytes())
 proc.stdin.close();assert proc.wait()==0;pack(name)
Path('build').mkdir(exist_ok=True)
draw_scene('skyline','1280:720')
draw_scene('tower','1920:1080')
