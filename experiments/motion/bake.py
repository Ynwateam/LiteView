from world import *
import world
def draw(t,kind):
 for i,(speed,im) in enumerate(world.layers):
  # Camera traverses the same space at a different image speed per depth.
  x0=round((W-1920)/2+speed*(t-180))
  section=im.crop((x0,0,x0+1920,1080))
  if not i:fr=section.convert('RGB')
  else:fr.paste(section,(0,0),section)
 d=ImageDraw.Draw(fr,'RGBA')
 for i in range(63):
  x=(i*947.12+29*sin(i*1.72+t*.012)-t*(4.2+i%4))%1920
  y=(i*729.9+(t*.86 if kind=='fuji' else -.23*t)+18*sin(i+t*.023))%1080
  rad=(i%5)*.51+.7
  a=int(151+87*cos(t*.041+i*1.43))
  if kind=='fuji':d.ellipse((x-2*rad,y-rad,x+2*rad,y+rad),(255,230,212,a))
  elif kind=='canyon' and y>535:d.ellipse((x-rad,y-rad,x+rad,y+rad),(255,184,78,a))
  elif kind=='city' and i%2:d.line((x,y,x+2,y-14),(186,222,255,a//2),1)
 return fr
def process(name,preview):
 world.layers=[];r.seed(45);getattr(world,name)()
 if preview:
  out=Image.new('RGB',(1440,480))
  for j,t in enumerate([20,180,320]):
   x=draw(t,name).crop((420,0,1500,1080)).resize((480,480),Image.Resampling.LANCZOS)
   out.paste(x,(j*480,0))
  out.save(name+'.png');return
 s=2
 cmd=['ffmpeg','-v','error','-y','-f','rawvideo','-pix_fmt','rgb24','-s','1920x1080','-r','30','-i','-','-vf','scale=out_color_matrix=bt709,format=yuv420p','-preset','veryfast','-threads','4','-c:v','libx264','-colorspace','bt709','-crf','12','-tune','zerolatency','-x264-params','aud=1:keyint=60:bframes=0','-f','h264',name+'.264']
 with subprocess.Popen(cmd,stdin=subprocess.PIPE) as p:
  for t in range(0,361,s):p.stdin.write(draw(t,name).tobytes())
 assert not p.returncode
 frames=[]
 for nal in re.split(b'\x00\x00(?:\x00)?\x01',Path(name+'.264').read_bytes()):
  if not nal:continue
  if nal[0]&31==9:frames.append([])
  frames[-1].append(nal)
 assert len(frames)==181
 with open(name+'.lv','wb') as out:
  for i,frame in enumerate(frames):
   for kind,types,size in [(1,(7,8),2),(2,(1,5,6),4)]:
    data=b''.join(len(n).to_bytes(size,'big')+n for n in frame if n[0]&31 in types)
    if data:out.write(struct.pack('<4sB3xIQ',b'LV01',kind,len(data),i*1000000//30)+data)

if __name__ == '__main__':
 for arg in sys.argv[1:]:
  if arg!='preview':process(arg,'preview' in sys.argv)
