'use strict';

(()=>{
  const root=document.getElementById('kissly-agent-feedback');
  if(matchMedia('(prefers-reduced-motion: reduce)').matches)return;
  if('IntersectionObserver' in window){
    const observer=new IntersectionObserver(entries=>{
      if(entries.some(e=>e.isIntersecting)){observer.disconnect();root.classList.add('af-playing')}
    },{threshold:.35});
    observer.observe(root);
  }else{root.classList.add('af-playing')}
})();


(()=>{
  const root=document.getElementById('kissly-replay-inspectable');
  const blocks=Array.from(root.querySelectorAll('.ri-block'));
  const get=id=>root.querySelector('#ri-'+id);
  const values=[['1','8'],['2','7'],['3','5'],['3','2'],['1','2'],['1','1'],['2','6']];
  let timers=[],started=false,overridden=false;
  function select(i){
    const isFailed=i===3;
    blocks.forEach((e,j)=>e.setAttribute('aria-pressed',String(i===j)));
    root.dataset.selected=isFailed?'failed':'normal';
    get('cursor').style.left=(i/6*100)+'%';
    get('input').textContent=values[i][0];
    get('state').textContent=values[i][1];
    get('result').textContent=isFailed?'Failed':'Passed';
  }
  function reveal(i){
    blocks[i].classList.remove('ri-waiting');blocks[i].disabled=false;select(i);
  }
  function finish(){
    timers.forEach(clearTimeout);timers=[];
    blocks.forEach(e=>{e.classList.remove('ri-waiting');e.disabled=false;});
  }
  function begin(){
    if(started||overridden)return;started=true;
    blocks.forEach(e=>{e.classList.add('ri-waiting');e.disabled=true});
    const steps=[[0,0],[1,360],[2,720],[3,1100],[4,1490],[5,1710],[6,1930]];
    steps.forEach(([i,t])=>timers.push(setTimeout(()=>reveal(i),t)));
    timers.push(setTimeout(()=>select(1),2520));
    timers.push(setTimeout(()=>select(2),3290));
    timers.push(setTimeout(()=>select(3),3870));
  }
  blocks.forEach((e,i)=>e.addEventListener('click',()=>{overridden=true;finish();select(i)}));
  select(3);
  if(matchMedia('(prefers-reduced-motion: reduce)').matches)return;
  if('IntersectionObserver' in window){
    const observer=new IntersectionObserver(entries=>{
      if(entries.some(e=>e.isIntersecting)){observer.disconnect();begin()}
    },{threshold:.35});
    observer.observe(root);
  }else{begin()}
})();


(()=>{
  const root=document.getElementById('kissly-simulation-minimal');
  root.querySelectorAll('.sm-year').forEach(year=>{
    for(let i=0;i<20;i++){
      const cell=document.createElement('i');
      cell.style.setProperty('--cell-delay',(i%5*88+Math.floor(i/5)*22)+'ms');
      year.appendChild(cell);
    }
  });
  if(matchMedia('(prefers-reduced-motion: reduce)').matches)return;
  if('IntersectionObserver' in window){
    const observer=new IntersectionObserver(entries=>{
      if(entries.some(e=>e.isIntersecting)){
        root.classList.add('sm-animate');
        observer.disconnect();
      }
    },{threshold:.35});
    observer.observe(root);
  }else{root.classList.add('sm-animate')}
})();


(()=>{
  const root=document.getElementById('kissly-assertions-minimal');
  if(matchMedia('(prefers-reduced-motion: reduce)').matches)return;
  if('IntersectionObserver' in window){
    const observer=new IntersectionObserver(entries=>{
      if(entries.some(e=>e.isIntersecting)){observer.disconnect();root.classList.add('as-playing')}
    },{threshold:.35});
    observer.observe(root);
  }else{root.classList.add('as-playing')}
})();


(()=>{
  const root=document.getElementById('kissly-patrol-orchestrated');
  if(matchMedia('(prefers-reduced-motion: reduce)').matches)return;
  if('IntersectionObserver' in window){
    const observer=new IntersectionObserver(entries=>{
      if(entries.some(e=>e.isIntersecting)){observer.disconnect();root.classList.add('po-playing')}
    },{threshold:.35});
    observer.observe(root);
  }else{root.classList.add('po-playing')}
})();


(()=>{
  const root=document.getElementById('kissly-any-language-extended');
  if(matchMedia('(prefers-reduced-motion: reduce)').matches)return;
  if('IntersectionObserver' in window){
    const observer=new IntersectionObserver(entries=>{
      if(entries.some(e=>e.isIntersecting)){observer.disconnect();root.classList.add('al-playing')}
    },{threshold:.35});
    observer.observe(root);
  }else{root.classList.add('al-playing')}
})();


(()=>{
  const root=document.getElementById('kissly-fast-comparison');
  if(matchMedia('(prefers-reduced-motion: reduce)').matches)return;
  if('IntersectionObserver' in window){
    const observer=new IntersectionObserver(entries=>{
      if(entries.some(e=>e.isIntersecting)){observer.disconnect();root.classList.add('fc-playing')}
    },{threshold:.35});
    observer.observe(root);
  }else{root.classList.add('fc-playing')}
})();


(()=>{
  const root=document.getElementById('kissly-cli-real');
  if(matchMedia('(prefers-reduced-motion: reduce)').matches)return;
  if('IntersectionObserver' in window){
    const observer=new IntersectionObserver(entries=>{
      if(entries.some(e=>e.isIntersecting)){observer.disconnect();root.classList.add('cr-playing')}
    },{threshold:.35});
    observer.observe(root);
  }else{root.classList.add('cr-playing')}
})();

(()=>{if(matchMedia('(prefers-reduced-motion: reduce)').matches)return;const targets=document.querySelectorAll('.extra-feature');if('IntersectionObserver' in window){const o=new IntersectionObserver(entries=>{entries.forEach(e=>{if(e.isIntersecting){e.target.classList.add('extra-playing');o.unobserve(e.target)}})},{threshold:.35});targets.forEach(t=>o.observe(t));}else{targets.forEach(t=>t.classList.add('extra-playing'));}})();
