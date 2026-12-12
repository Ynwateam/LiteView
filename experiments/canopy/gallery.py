"""Generate a local RGB triptych from raw Metal readbacks. Run from benchmark output directory."""
import numpy as np,base64,json,sys
from pathlib import Path
slides=[]
tag=sys.argv[1] if len(sys.argv)>1 else 'canopy'
for c,k,n in [('dusk',2,83),('dusk',2,41),('dusk',3,46),('dusk',3,1),('grove',2,49),('grove',3,82),('grove',3,83),('canyon',2,45),('canyon',3,86),('canyon',3,49)]:
    assert n%k
    def clip(t,step):
        return np.memmap('build/'+t+'-'+c+'-'+str(step)+'.rgb','u1','r').reshape(-1,512,800,3)[n]
    frames=[clip('previous',k),clip(tag,k),clip('previous',1)]
    label={'grove':'Forest / Лес','dusk':'Dusk / Сумерки','canyon':'Canyon / Каньон'}[c]
    slides.append([label+f'  ·  {60//k} → 60  ·  #{n}',[base64.b64encode(q.tobytes()).decode() for q in frames]])
Path('Comparison.html').write_text('''<!doctype html><html lang="ru"><meta charset=utf-8><title>LiteView · Силуэт и фон</title><meta name="viewport" content="width=device-width,initial-scale=1">
<style>body{background:#101618;color:#f5f7f8;font:16px/1.45 system-ui;margin:4vw}header{color:#65dfbd;font-weight:650}h1{font-size:clamp(24px,3vw,48px);letter-spacing:-.04em;margin:.4em 0}main{display:grid;grid-template-columns:repeat(3,1fr);gap:1.4vw}article{min-width:0}article:nth-child(2){color:#65dfbd}canvas{width:100%;margin-top:12px;border-radius:6px;display:block}button,select{background:#253239;color:inherit;border:1px solid #495862;border-radius:7px;padding:.55rem .8rem;font:inherit;max-width:100%;cursor:pointer}nav{display:flex;gap:.45rem;margin:1.3rem 0 2rem}p{color:#bfcdd1;max-width:78ch}main.zoom{grid-template-columns:1fr}main.zoom canvas{max-width:800px} @media(max-width:850px){main{grid-template-columns:1fr}nav{flex-wrap:wrap}}</style>
<header>LITEVIEW　/　FRAMEGEN 3.0　<button id="lang">English</button></header>
<h1 id="title"></h1><p id="about"></p>
<nav><button id="prev" aria-label="Previous">←</button><select id="scene" aria-label="Scene"></select><button id="next" aria-label="Next">→</button><button id="zoom">1∶1</button></nav>
<main id="grid"><article>01　Canopy 3.0<canvas id="p0"></canvas></article><article>02　Motion<canvas id="p1"></canvas></article><article><span id="ref"></span><canvas id="p2"></canvas></article></main>
<p id="footer"></p>
<script>
const data=DATA,el=q=>document.querySelector(q),scene=el('#scene');
data.forEach((v,i)=>scene.add(new Option(v[0],i)));
let ru=navigator.language.startsWith('ru'),zoom=false;
function localize(){
 document.documentElement.lang=ru?'ru':'en';
 el('#lang').textContent=ru?'English':'Русский';
 document.title=el('#title').textContent=ru?'Движение и границы объектов':'Motion and object boundaries';
 el('#about').textContent=ru?'Оба варианта получили одинаковые кадры. Третий столбец показывает пропущенный при интерполяции кадр из исходных 60 к/с. Сравните поверхность объекта, просвет в центре и тонкие полосы по бокам.':'Both builds saw the same input. The third panel shows the frame withheld from the 60 fps source. Compare the surface, the gap in the middle and the thin strips at the edges.';
 el('#ref').textContent=ru?'03　Эталон':'03　Reference';
 el('#footer').textContent=ru?'Фрагменты 800 × 512 из вывода Metal 1920 × 1080. Стрелки переключают примеры. Для оценки мерцания нужен тест всей последовательности.':'800 × 512 crops from the 1920 × 1080 Metal output. Use the arrow keys to browse successes and failures. Flicker is measured separately over complete sequences.';
 el('#zoom').textContent=zoom?(ru?'Рядом':'Side by side'):'1∶1';
}
el('#lang').onclick=()=>{ru=!ru;localize()};localize();
function show(n){
 scene.selectedIndex=(n+data.length)%data.length;
 data[scene.selectedIndex][1].forEach((b,j)=>{const a=el('#p'+j);a.width=800;a.height=512;const ctx=a.getContext('2d'),im=ctx.createImageData(800,512),s=atob(b);
 if(s.length!==800*512*3)throw Error('missing pixels');
 for(let k=0;k<800*512;k++){for(let c=0;c<3;c++)im.data[4*k+c]=s.charCodeAt(k*3+c);im.data[4*k+3]=255}ctx.putImageData(im,0,0)});
}
el('#next').onclick=()=>show(scene.selectedIndex+1);el('#prev').onclick=()=>show(scene.selectedIndex-1);scene.onchange=()=>show(scene.selectedIndex);el('#zoom').onclick=()=>{zoom=el('#grid').classList.toggle('zoom');localize()};
document.onkeydown=e=>{if(e.target===scene)return;if(e.key==='ArrowRight')el('#next').onclick();if(e.key==='ArrowLeft')el('#prev').onclick()};show(0)
</script></html>'''.replace('DATA',json.dumps(slides,ensure_ascii=False)))
