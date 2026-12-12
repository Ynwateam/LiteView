from PIL import Image,ImageDraw,ImageFont,ImageFilter,ImageColor
import numpy as np
from math import *
import random,sys,struct,subprocess,re
from pathlib import Path
from functools import lru_cache
r=random.Random(44)
R=r.uniform
C=r.choice
W,H=4600,1080
M=W//2
S=2
def col(c):return ImageColor.getrgb(c) if isinstance(c,str) else c
def grad(a,b,u):return tuple(round(x+(y-x)*max(0,min(u,1))) for x,y in zip(col(a),col(b)))
def blank(speed,canvas=None):
 global im,d,velocity
 im=Image.new('RGBA',(S*W,S*H)) if canvas is None else canvas
 d=ImageDraw.Draw(im);velocity=speed
def pts(p):return [(round(x*S),round(y*S)) for x,y in p]
def poly(p,c):d.polygon(pts(p),fill=c)
def line(p,c,w=1):d.line(pts(p),fill=c,width=max(1,round(w*S)),joint='curve')
def box(x,y,w,h,c):d.rectangle(pts([(x,y),(x+w,y+h)]),fill=c)
def cir(x,y,r,c):d.ellipse(pts([(x-r,y-r),(x+r,y+r)]),fill=c)
def ell(x,y,rx,ry,c):d.ellipse(pts([(x-rx,y-ry),(x+rx,y+ry)]),fill=c)
def save(glow=0):
 global im
 a=im.resize((W,H),Image.Resampling.LANCZOS)
 if glow:a=a.filter(ImageFilter.GaussianBlur(glow))
 if velocity==6 and globals().get("neon"):
  z=a.copy();z.putalpha(a.getchannel("A").point(lambda x:x*.36));a=Image.alpha_composite(z.filter(ImageFilter.GaussianBlur(14)),a);z=a.copy();z.putalpha(a.getchannel("A").point(lambda x:x*.16));a=Image.alpha_composite(a,z.filter(ImageFilter.GaussianBlur(5)))
 layers.append((velocity,a));im=None
def sky(stops,sun,colors,stars=0):
 x,y,radius=sun
 g=np.stack([np.interp(np.arange(H),[v[0] for v in stops],[col(v[1])[i] for v in stops]) for i in range(3)],axis=1)
 z=np.repeat(g[:,None,:],W,1).astype('f')
 a,b=np.ogrid[:H,:W]
 ds=np.sqrt((a-y)**2+(b-x)**2)/radius
 for c,q,weight in colors:
  k=(np.exp(-ds**2/q)*weight).astype('f')[:,:,None];z=z*(1-k)+np.array(col(c),dtype='f')*k
 z+=np.random.default_rng(42).normal(0,.63,(H,W,1)).astype('f')
 blank(1,Image.fromarray(z.clip(0,255).astype('uint8')).convert('RGBA').resize((W*S,H*S)))
 for _ in range(stars):
  u=R(0,W);v=R(0,520)
  cir(u,v,R(.25,1.9),grad('#546493','#fffdee',R(.04,.93)))
 for j in range(2*radius,0,-1):
  rad=j/2
  if j==2*radius:cir(x,y,rad,colors[-1][0])
def clouds(c1,c2,y0,y1,n=42):
 for j in range(n):
  x=R(0,W);y=R(y0,y1);w=R(22,202);h=R(4,26)
  c=grad(c1,c2,(y-y0)/(y1-y0))
  poly([(x-w,y+3),(x-.58*w,y-1),(x-.27*w,y-h*.42),(x,y-h),(x+w*.21,y-h*.91),(x+w*.35,y-4),(x+w*.63,y-5),(x+w,y)],c)
  line([(x-w-.22*w,y+6),(x-.16*w,y+6)],c,1.6)
def birds(x,y,size,c,count):
 for j in range(count):
  u=x+R(-125,115);v=y+R(-49,58);s=R(.42,1.14)*size
  poly([(u-s*1.35,v-s*.5),(u-s*.6,v-s*.43),(u,v),(u+s*.49,v-s*.44),(u+s*1.24,v-s*.7),(u+s*.37,v-s*.15),(u,v+s*.29),(u-.41*s,v-.13*s)],c)
def pine(x,y,h,c):
 w=h*R(.109,.201);b=y-h
 box(x-h*.014,b+.16*h,h*.028,.86*h,c)
 for j in range(11):
  t=j/11;l=w*(.12+t*.98)*R(.55,1.13)
  for sg in (-1,1):
   a=b+t*h*.77;u=l*sg*R(.7,1.2)
   poly([(x,a),(x+.54*u,a+.108*h),(x+u,a+.184*h),(x+.28*u,a+.16*h),(x+.62*u,a+.19*h),(x,a+.183*h)],c)
def ridge(base,amp,c,step,seed,trees=0,land=1120):
 vals=[]
 for x in range(-10,W+step,step):
  y=base+amp*(sin(seed+.004*x)+.24*sin(seed*3+.014*x)+.12*sin(.024*x+seed*.8))+R(-.04,.04)*amp
  vals.append((x,y))
  if trees:pine(x,y+3,R(trees*.32,trees),c)
 poly(vals+[(W+10,land),(-10,land)],c)
def sunlake(y,x,light,begin,end):
 for dy in range(0,H-y+2):
  u=dy/(H-y);c=grad(begin,end,sqrt(u));box(0,y+dy,W,1,c)
 for _ in range(1800):
  a=R(0,W);b=R(y,1080);k=(b-y)/(1080-y);color=grad(begin,end,k)
  line([(a,b),(a+R(3,119),b)],grad(color,light,R(.04,.36)),R(.5,2.4))
 for _ in range(245):
  v=R(0,H-y);u=x+r.gauss(0,41+v*.17)
  line([(u,y+v),(u+R(3,56),y+v)],grad(light,begin,R(0,.62)),R(.8,3.8))
def tower(x,y,h,ink,lit):
 w=h*.245
 for s in [-1,1]:
  line([(x+s*w*.79,y),(x+s*w*.49,y-h)],ink,10)
  for j in range(4):
   line([(x+s*(.76-.064*j)*w,y-j*.24*h),(x-s*(.70-.064*j)*w,y-(j+1)*.24*h)],ink,4)
  line([(x+s*w*.98,y-h),(x+s*w*.98,y-h-25)],ink,4)
 box(x-1.11*w,y-h-7,w*2.22,12,ink);box(x-1.03*w,y-h-23,w*2.06,4,ink)
 box(x-.77*w,y-h-86,w*1.54,78,ink);box(x-.72*w,y-h-76,w*1.42,37,lit)
 for i in range(5):box(x+w*(-.68+i*.35),y-h-78,4,42,ink)
 poly([(x-w*1.06,y-h-82),(x-w*.23,y-h-111),(x+w*.19,y-h-111),(x+w*1.04,y-h-82)],ink)
 box(x+w*.38,y-h-170,3,82,ink)
 line([(x-w*.28,y-h-122),(x+w*.98,y-h-140)],ink,2)
 cir(x+w*.38,y-h-170,4,lit)
def canyon():
 sky([(0,'#18275c'),(245,'#b14b65'),(458,'#ff815d'),(650,'#ffbd73'),(890,'#ff9954')],(M+124,416,158),[('#ffb842',3.3,.74),('#ffefad',.94,.97),('#ffffce',.38,1)],160)
 clouds('#e86e64','#ffd07c',265,557)
 birds(M-205,302,18,'#372349',6)
 save()
 blank(2)
 ridge(560,113,'#ca5254',12,4)
 ridge(639,85,'#a43d51',8,2.8)
 ridge(687,72,'#782e51',8,4.87,26)
 sunlake(753,M+159,'#fff6b8','#ffad64','#762f59')
 save()
 blank(3)
 ridge(778,68,'#54254b',9,2,47,868)
 for x in range(90,W,420):
  poly([(x,747),(x+173,822),(x+206,852),(x+29,886),(x-25,843)],'#54254b')
 save()
 blank(4)
 c='#311e40'
 for u in [-1400,-120,1110]:
  x=M+u
  poly([(x-330,1080),(x-317,906),(x-118,752),(x+119,742),(x+146,764),(x+235,802),(x+313,942),(x+487,1080)],c)
  for j in range(33):
   sign=C([-1,1]);a=R(118,380);pine(x+sign*a,740+(a-110)*.85,R(70,204),c)
  if u==-120:tower(x,754,231,c,'#ffb43f')
  else:
   for ox in [-70,-25,0,42]:pine(x+ox,771,R(210,361),c)
  if u!=-120:continue
  # Both masts, anchor pins and spans move with this cliff.
  for u,top,foot in [(x+52,447,524),(x+270,626,905)]:
   box(u-4,top-12,8,foot-top+13,c)
   for v in [top,top+15]:
    box(u-10,v-2,20,5,c);cir(u,v,5,c)
   cir(u,top-12,3,'#ffb43f')
  for l in [0,15]:
   line([(x+52+218*t,447+l+179*t+4*32*t*(1-t)) for t in (j/100 for j in range(101))],c,3)
 save()
 blank(6)
 ridge(1046,58,'#191937',31,2,172)
 for j in range(15):pine(110+j*316+R(-110,110),1120,R(170,456),'#181633')
 save()
 blank(8)
 for x,h in [(490,930),(1240,635),(1730,900),(2860,774),(3480,1060),(4210,950)]:pine(x,1130,h,'#10142c')
 save(.7)
def city():
 global neon
 neon=True
 sky([(0,'#101348'),(270,'#59289f'),(521,'#eb4696'),(780,'#ffb48c')],(M-42,354,152),[('#ed449f',4,.62),('#ff8191',1.22,.84),('#ffdeae',.58,1)],700)
 for j in range(10):
  y=357+j*15
  a=sqrt(152**2-(y-354)**2)
  box(M-42-a,y,2*a,j*.66+1,grad('#fb9f91','#ef4595',j*.085))
 for i in range(45):
  x=R(0,W);y=R(100,480)
  line([(x,y),(x+31,y-16)],'#f495d0',1.2)
 save()
 blank(2)
 for layer in [0,1]:
  c=['#853892','#522481'][layer]
  for x in range(-10,W,39+layer*11):
   y=547+layer*123+R(-165,118)
   w=R(44,100)
   box(x,y,w,690,c);box(x+w*.16,y-16,.45*w,16,c)
   if r.random()<.54:line([(x+w*.43,y),(x+w*.43,y-66)],c,3)
   for j in range(9):box(x+8,y+12+j*14,.4*w,4,grad(c,'#f352aa',R(.04,.57)))
 save()
 blank(3)
 for u in (-1290,-370,630,1660):
  x=M+u
  for sign in (-1,1):
   line([(x+sign*116,868),(x+sign*27,554),(x+sign*9,309),(x,93)],'#321455',10)
   line([(x+sign*109,864),(x+sign*23,554),(x+sign*6,315),(x,118)],'#ff4779',5)
  box(x-3,130,6,320,'#ff5097')
  for j in range(20):
   h=195+25*j;lw=(h-120)**1.48*.005
   line([(x-lw,h),(x+lw,h)],'#ff879b',5)
   line([(x-lw,h),(x+lw+2,h+25)],'#631866',4)
  for y,w in [(293,25),(474,60),(529,51)]:
   box(x-w,y,w*2,24,'#1a143d');box(x-w,y+3,w*2,5,'#ff8bdf');box(x-w+8,y+15,w*2-16,3,'#9ccfff')
  cir(x,93,5,'#fffdb7')
 save()
 def block(x,y,w,c,v):
  box(x,y,w,1080-y,c);box(x+w*.14,y-21,w*.48,22,c)
  line([(x+w*.19,y),(x+w*.19,y-61)],c,3)
  cir(x+w*.19,y-61,2,'#fe6d8d')
  box(x,y,w*.18,1080-y,grad(c,v,.15))
  box(x+3,y,w*.68,4,v)
  for yy in range(int(y+19),1071,23):
   for xx in range(int(x+10),int(x+w-14),22):
    if r.random()<.4:continue
    box(xx,yy,14,9,grad(c,v,C([.08,.14,.95,.25,.48])))
 for dep in [4,5]:
  blank(dep)
  for j,x in enumerate(range(0,W,136 if dep==4 else 200)):
   y=R(450,777) if dep==4 else R(622,895)
   block(x,y,R(120,211),'#27194f' if dep==4 else '#151438',C(['#ef55e4','#852edf','#2ad9ff','#fd538d']))
  save()
 blank(6)
 def sign(x,y,title,c,w):
  length=w*len(title)+36
  box(x-8,y-7,w+16,length+14,'#110e2a')
  box(x,y,w,length,c);box(x+5,y+5,w-10,length-10,'#191130')
  font=ImageFont.truetype('/System/Library/Fonts/Hiragino Sans GB.ttc',int((w-17)*2))
  for j,l in enumerate(title):
   d.text((S*(x+w*.5),S*(y+18+w*(j+.5))),l,font=font,anchor='mm',fill=c,stroke_width=2,stroke_fill=c)
 anchors=[]
 for i,u in enumerate([-1800,-996,-438,340,1045,1630]):
  x=M+u;y=[435,273,392,248,405,551][i]
  c=['#f763aa','#54f6fd','#ff429b','#5ce4ff','#ff609c','#aa7dff'][i]
  block(x,y,186,'#0c1031',c)
  for j in range(4):box(x+17,y+27+j*15,155,5,'#140c2e')
  box(x+18,y+28,110,7,c)
  sign(x-45,y+59,['光','星空','夜行','東京','月光','空'][i],c,86)
  anchors.append((x,y))
 for (x,y),(xx,yy) in zip(anchors,anchors[1:]):
  a,b=x+182,xx+4
  for u,v in [(a,y),(b,yy)]:
   box(u-5,v-46,10,53,'#110e2a')
   for k in [17,32]:box(u-10,v-k-3,20,7,'#110e2a')
   cir(u,v-45,3,'#ff5b99')
  for k in [17,32]:
   line([(a+(b-a)*t,y-k+(yy-y)*t+4*(b-a)*.155*t*(1-t)) for t in (j/160 for j in range(161))],'#130e2b',3)
 save()
 blank(7)
 for y in [905,946]:
  box(0,y,W,12,'#100d29');box(0,y,W,3,'#806cd6')
 for x in range(0,W,57):box(x,905,5,158,'#0b1128')
 box(0,1003,W,80,'#0d0a22');box(0,1017,W,6,'#ed5da5')
 for x in range(62,W,790):
  box(x,548,14,455,'#12122c')
  poly([(x+3,589),(x-34,556),(x-137,556),(x-137,545),(x-31,545),(x+12,583)],'#12122c')
  box(x-130,556,90,7,'#fff7e2')
 save(.4)
 neon=False
def fuji():
 sky([(0,'#4e8caf'),(300,'#b5dfdf'),(590,'#fff5cd'),(800,'#f8ab9d')],(M-130,342,148),[('#fff4cd',3,1),('#ff886c',.5,.9),('#fe4b51',.43,1)])
 clouds('#fff5d8','#ffedcf',212,534,48);birds(M+252,265,14,'#335474',7)
 save()
 blank(2)
 x=M+105;y=285
 p=[(x+u,y+.38*abs(u)+.00011*u*u+R(-6,6))for u in range(-1000,1001,16) if abs(u)>65]
 p[59:59]=[(x-51,y+5),(x-28,y+9),(x+18,y),(x+45,y+10)]
 poly(p+[(x+1010,914),(x-1010,914)],'#467496')
 poly([(x+7,y+6),(x+53,y+24),(x+700,699),(x+195,655),(x-68,536)],'#31567b')
 for i in range(90):
  v=R(-627,680);j=x+v;z=y+.38*abs(v)+.00011*v*v+6
  poly([(j,z),(j+24,z+23),(j+.33*v,z+R(137,255)),(j-.11*v,z+28)],C(['#6895ab','#5d93ad','#3b6386']))
 poly([v for v in p if abs(v[0]-x)<291]+[(x+260,423),(x+109,367),(x+214,470),(x+112,398),(x+116,438),(x+29,355),(x+32,404),(x-7,377),(x-99,476),(x-41,378),(x-218,497),(x-132,384),(x-284,423)],'#fff0d6')
 poly([(x+10,y+6),(x+46,y+8),(x+141,346),(x+243,386),(x+105,358),(x+180,430),(x+28,344),(x+33,380)],'#d7dce3')
 ridge(672,67,'#41849c',12,4,0,889)
 ridge(718,58,'#2f647d',6,2,18,877)
 sunlake(782,M-131,'#fff4d8','#a7dcdc','#407e9b')
 save()
 blank(3)
 ridge(819,39,'#214860',13,1,29,854)
 for anchor in [-1150,310]:
  x=M+anchor;y=752
  c='#1d3046'
  for i in range(5):
   w=156-i*14
   box(x-w*.58,y-63,w*1.16,68,'#942e44')
   for j in range(6):box(x+w*(-.48+j*.187),y-44,.112*w,33,'#fccc89')
   box(x-w*.76,y-3,w*1.52,10,c)
   poly([(x-w,y-86),(x-w*.75,y-75),(x-w*.52,y-76),(x,y-121),(x+w*.53,y-75),(x+w*.78,y-75),(x+w,y-86),(x+w*.82,y-54),(x-w*.82,y-54)],c)
   line([(x-w*.78,y-53),(x+w*.78,y-53)],'#f56851',5)
   y-=82
  box(x-3,y-136,6,123,c)
  for j in range(12):box(x-13+j*.55,y-52-j*6,26-j,2,c)
  cir(x,y-130,5,c)
  for j in range(31):pine(x+R(-160,160),814,R(33,103),c)
 save()
 blank(4)
 for u in [-1660,-218,1080]:
  x=M+u;y=906;ink='#281b35'
  for m in [-1,1]:
   j=x+m*143
   poly([(j-15,y-409),(j+15,y-409),(j+20+m*20,y),(j-20+m*20,y)],'#e23d39')
   line([(j+m*10,y-403),(j+m*23,y)],'#8b2033',8)
   box(j+20*m-22,y-58,44,63,ink)
   box(j-25,y-394,50,21,'#7d2530')
   box(j-33,y-409,66,19,'#ff553a')
  box(x-210,y-336,420,22,'#bb1e34')
  box(x-19,y-418,38,86,'#da3731')
  box(x-28,y-406,56,70,'#e1ae67');box(x-23,y-401,46,60,ink)
  poly([(x+a,y-400-.00042*a*a) for a in range(-250,251,10)]+[(x+215,y-417),(x,y-398),(x-214,y-416)],'#fe5439')
  poly([(x+a,y-443-.00063*a*a) for a in range(-264,265,8)]+[(x+235,y-431)]+[(x+a,y-416-.00037*a*a) for a in range(230,-231,-10)]+[(x-235,y-431)],ink)
  line([(x+a,y-411-.00040*a*a)for a in range(-240,241,10)],'#ef4439',14)
  ell(x,y,238,6,'#26435b')
  for j in range(32):
   a=R(-186,186);b=R(5,138)
   box(x+a,y+b,R(9,65),R(1,4),C(['#fa9e90','#ad586a','#e7796a']))
 save()
 blank(6)
 def twig(x,y,ang,ln,wide,n):
  a=x+ln*cos(ang);b=y+ln*sin(ang)
  line([(x,y),((x+a)*.5+9,(y+b)*.5-9),(a,b)],'#2b1833',wide)
  if n:
   for direction in [-1,1]:
    twig(a,b,ang+R(.22,.62)*direction,ln*R(.55,.82),wide*.66,n-1)
  else:
   for i in range(32):
    u=R(-39,39);v=R(-21,32);q=R(2,12)
    cir(a+u,b+v,q,C(['#ff8b9b','#fa7088','#f55070','#ffb7bb','#ffe3d7']))
   for i in range(4):cir(a+R(-40,40),b+R(32,59),R(2,6),'#ff7180')
 for x in range(145,4800,930):
  twig(x,-152,.67,161,26,5);twig(x+145,-131,2.1,132,21,5)
 ridge(1060,36,'#16263d',21,1)
 for j in range(490):
  a=R(0,W);b=R(1018,1098)
  for i in range(8):
   cir(a+R(-18,18),b+R(-16,17),R(3,14),C(['#811839','#c02f50','#f75575','#ff9d9c','#4f1c39']))
 save()
