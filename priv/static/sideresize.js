/* sidebar-resize: the drag handle on the sidebar's right edge (desktop only; the phone drawer ignores it).
   The width is --side-w on <html> (set pre-paint from localStorage plk.sideW in the root layout head).
   Listeners are delegated to document so a LiveView page switch that re-renders the shell keeps working. */
(function(){
  var KEY='plk.sideW',DEF=280,MIN=200,MAX=480,STEP=8,BIG=32,RESERVE=520;
  var root=document.documentElement,drag=null;
  function phone(){return window.matchMedia('(max-width:860px)').matches}
  function maxFor(){return Math.max(MIN,Math.min(MAX,window.innerWidth-RESERVE))}
  function clamp(w){return Math.round(Math.min(maxFor(),Math.max(MIN,w)))}
  function handle(){return document.querySelector('.side-resize')}
  function cur(){var v=parseFloat(getComputedStyle(root).getPropertyValue('--side-w'));return isNaN(v)?DEF:v}
  function sync(w){var h=handle();if(h){h.setAttribute('aria-valuenow',String(w));h.setAttribute('aria-valuemin',String(MIN));h.setAttribute('aria-valuemax',String(maxFor()))}}
  function set(w,save){
    root.style.setProperty('--side-w',w+'px');sync(w);
    if(save){try{localStorage.setItem(KEY,String(w))}catch(e){}}
  }
  function reset(){
    try{localStorage.removeItem(KEY)}catch(e){}
    root.style.removeProperty('--side-w');sync(DEF);
  }
  document.addEventListener('pointerdown',function(e){
    var h=e.target.closest&&e.target.closest('.side-resize');
    if(!h||phone()||e.button!==0)return;
    var side=document.getElementById('side');
    e.preventDefault();
    var w0=cur();drag={id:e.pointerId,left:side?side.getBoundingClientRect().left:0,w:w0,start:w0,moved:false,raf:0};
    h.setPointerCapture(e.pointerId);h.classList.add('on');
    document.body.classList.add('side-dragging');
  });
  document.addEventListener('pointermove',function(e){
    if(!drag||e.pointerId!==drag.id)return;
    drag.w=clamp(e.clientX-drag.left);
    if(drag.w!==drag.start)drag.moved=true;
    if(!drag.raf)drag.raf=requestAnimationFrame(function(){if(drag){drag.raf=0;set(drag.w,false)}});
  });
  function end(e){
    if(!drag||e.pointerId!==drag.id)return;
    if(drag.raf)cancelAnimationFrame(drag.raf);
    set(drag.w,drag.moved);
    var h=handle();if(h)h.classList.remove('on');
    document.body.classList.remove('side-dragging');
    drag=null;
  }
  document.addEventListener('pointerup',end);
  document.addEventListener('pointercancel',end);
  document.addEventListener('dblclick',function(e){
    if(!(e.target.closest&&e.target.closest('.side-resize'))||phone())return;
    reset();
  });
  document.addEventListener('keydown',function(e){
    if(!(e.target.closest&&e.target.closest('.side-resize'))||phone())return;
    var w=cur(),n;
    if(e.key==='ArrowLeft')n=w-(e.shiftKey?BIG:STEP);
    else if(e.key==='ArrowRight')n=w+(e.shiftKey?BIG:STEP);
    else if(e.key==='Home'){e.preventDefault();reset();return}
    else return;
    e.preventDefault();set(clamp(n),true);
  });
  sync(cur());
})();
