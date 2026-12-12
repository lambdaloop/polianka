defmodule PoliankaWeb.Layouts do
  @moduledoc "Root and app layouts: the Python hub's base.html chrome (sidebar + mainwrap), served by LiveView."
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!doctype html>
    <html lang="en" data-theme="dark">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <title>{assigns[:page_title] || "polianka"}</title>
        <script>(function(){try{var t=localStorage.getItem('plk.theme');if(t)document.documentElement.dataset.theme=t;if(localStorage.getItem('plk.co'))document.documentElement.classList.add('co');var w=parseInt(localStorage.getItem('plk.sideW'),10);if(w>=200&&w<=480)document.documentElement.style.setProperty('--side-w',w+'px');}catch(e){}})();</script>
        <link rel="icon" href={PoliankaWeb.Assets.url("favicon.svg")} type="image/svg+xml" />
        <link rel="manifest" href="/manifest.webmanifest" />
        <link rel="apple-touch-icon" href={PoliankaWeb.Assets.url("icon-192.png")} />
        <meta name="theme-color" content="#ffffff" />
        <meta name="apple-mobile-web-app-capable" content="yes" />
        <meta name="mobile-web-app-capable" content="yes" />
        <meta name="apple-mobile-web-app-status-bar-style" content="default" />
        <meta name="apple-mobile-web-app-title" content="Polianka" />
        <.styles />
        <script defer src="/assets/phoenix/phoenix.min.js"></script>
        <script defer src="/assets/lv/phoenix_live_view.min.js"></script>
        <.scripts />
      </head>
      <body>
        <a class="sr-only" href="#main">Skip to content</a>
        {@inner_content}
        <script><%= Phoenix.HTML.raw(shell_js()) %></script>
        <script><%= Phoenix.HTML.raw(PoliankaWeb.DupBeacon.js()) %></script>
      </body>
    </html>
    """
  end

  slot :crumbs
  attr :mainclass, :string, default: ""
  attr :side, :list, default: nil, doc: "PoliankaWeb.Sidebar model (assigned by its on_mount)"
  attr :cur_topic, :string, default: nil
  attr :tab, :atom, default: :sessions, doc: "which top tab is lit (Nav.tabs/0 ids; nil = none)"
  attr :needs, :integer, default: nil, doc: "count on the Needs you tab; nil reads the cached one"
  slot :inner_block, required: true

  def app(assigns) do
    assigns = assign(assigns, :needs, assigns.needs || PoliankaWeb.Attention.Needs.count())

    ~H"""
    <div class="app">
      <aside class="side" id="side" aria-label="Topics and sessions">
        <PoliankaWeb.Sidebar.side side={@side} cur_topic={@cur_topic} />
      </aside>
      <div class="side-resize" role="separator" aria-orientation="vertical" aria-label="Resize sidebar" aria-valuemin="200" aria-valuemax="480" aria-valuenow="280" tabindex="0" title="Drag to resize the sidebar. Double-click to reset."></div>
      <div class="scrim" data-drawer-close aria-hidden="true"></div>
      <div class="mainwrap">
        <div class="topstack">
          <PoliankaWeb.Attention.Nav.bar active={@tab} needs={@needs} />
          <header class="mtop">
            <button type="button" id="drawer-btn" class="btn ghost icon-btn" aria-label="Open menu"><PoliankaWeb.Sidebar.icon name="menu" /></button>
            <span class="crumbs">{render_slot(@crumbs)}</span>
          </header>
        </div>
        <main class={"main #{@mainclass}"} id="main">{render_slot(@inner_block)}</main>
      </div>
    </div>
    <div id="plk-toasts" class="fb-toasts" aria-live="polite"></div>
    <PoliankaWeb.Sidebar.picker :if={@side && Process.get(:plk_side_menu)} />
    <.live_component :if={@side && Process.get(:plk_side_menu)} module={PoliankaWeb.Controls.SideMenu} id="side-smenu" />
    """
  end

  # Sidebar/drawer/home-tree behaviour (port of the hub's app.js D39 + home.js), as LiveView hooks
  # registered before app.js boots the LiveSocket, plus document-level delegation.
  @shell_js ~S"""
  (function(){
  var KC='plk.collapsed',KP='plk.sideFilter',KH='plk.home',KD='plk.sideDone';
  function J(k,d){try{return JSON.parse(localStorage.getItem(k))||d}catch(_){return d}}
  function S(k,v){try{localStorage.setItem(k,JSON.stringify(v))}catch(_){}}
  function nodeOf(e){return e&&e.closest&&e.closest('.sb-node')}
  function cur(root){var p=location.pathname,best=null,bl=0;root.querySelectorAll('.sb-row > .lbl').forEach(function(a){[a.getAttribute('href')].concat((a.dataset.alt||'').split(' ')).forEach(function(h){if(h&&(p===h||p.indexOf(h+'/')===0)&&h.length>bl){best=a;bl=h.length}})});return best}
  function applySide(){var side=document.getElementById('side'),t=document.getElementById('side-tree');if(!side||!t)return;
    var c=J(KC,[]),d=J(KD,[]),fl=J(KP,'');
    ['need','star','jobs','old','recent'].forEach(function(k){t.classList.toggle('f-'+k,fl===k)});t.classList.toggle('filtered',!!fl);
    t.querySelectorAll('.pill[data-filter]').forEach(function(p){var on=p.dataset.filter===fl;p.classList.toggle('on',on);p.setAttribute('aria-pressed',on?'true':'false')});
    t.querySelectorAll('.sb-node.has-kids').forEach(function(n){n.classList.toggle('collapsed',c.indexOf(n.dataset.key)>=0)});
    t.querySelectorAll('.sb-topic').forEach(function(n){n.classList.toggle('jump-hit',n.dataset.key===hitK&&Date.now()-hitT<1600)});
    t.querySelectorAll('.sb-topic').forEach(function(n){var on=d.indexOf(n.dataset.key)>=0;n.classList.toggle('show-done',on);
      n.querySelectorAll('.sb-done:not(.is-star)').forEach(function(x){x.classList.toggle('sb-done-hide',!on)});
      n.querySelectorAll('[data-done-toggle]').forEach(function(b){b.textContent=b.textContent.replace(/^(show|hide)/,on?'hide':'show')})});
    t.querySelectorAll('.sel').forEach(function(r){r.classList.remove('sel')});t.querySelectorAll('.sel-path').forEach(function(r){r.classList.remove('sel-path')});
    var b=cur(t);if(b){b.setAttribute('aria-current','page');b.closest('.sb-row').classList.add('sel');var g=nodeOf(b.parentElement);while(g){g.classList.add('sel-path');g=nodeOf(g.parentElement)}}
    var st=document.getElementById('side-strip'),ct=t.querySelector('.sb-topic.sel-path');if(st)st.querySelectorAll('.sj').forEach(function(j){j.classList.toggle('on',!!ct&&j.dataset.jt===ct.dataset.key)})}
  // the strip's topic name: a tip that shows at once on hover or keyboard focus (a native title waits about a second)
  var stTip=null,STRIP='#side-strip .sj[data-tip]';
  function stipShow(j){if(!stTip){stTip=document.createElement('div');stTip.className='sj-tip';stTip.setAttribute('role','tooltip');document.body.appendChild(stTip)}
    stTip.textContent=j.dataset.tip;stTip.hidden=false;var r=j.getBoundingClientRect(),w=stTip.offsetWidth;stTip.style.left=Math.max(4,Math.min(r.left+r.width/2-w/2,window.innerWidth-w-4))+'px';stTip.style.top=(r.bottom+4)+'px'}
  function stipHide(){if(stTip)stTip.hidden=true}
  function stipAt(e){var j=e.target&&e.target.closest?e.target.closest(STRIP):null;if(j)stipShow(j);else stipHide()}
  document.addEventListener('mouseover',stipAt);document.addEventListener('focusin',stipAt);
  document.addEventListener('mouseout',function(e){if(!e.relatedTarget)stipHide()});
  document.addEventListener('scroll',stipHide,true);
  // the picture strip: scroll the list to a topic and open it (a filter that hides it goes back to All)
  var hitK=null,hitT=0; // the topic a strip tap just jumped to: re-marked by every list patch for a moment
  function topicNode(k){var r=null;document.querySelectorAll('#side-tree .sb-topic').forEach(function(n){if(n.dataset.key===k)r=n});return r}
  function jumpTopic(k){var t=document.getElementById('side-tree'),n=topicNode(k);if(!t||!n)return;var c=J(KC,[]),i=c.indexOf(k);if(i>=0){c.splice(i,1);S(KC,c)}
    if(J(KP,'')&&!n.offsetHeight)S(KP,'');hitK=k;hitT=Date.now();applySide();setTimeout(applySide,1650);var pin=t.querySelector('.sb-pin'),box=t.getBoundingClientRect();t.scrollTop+=n.getBoundingClientRect().top-box.top-(pin?pin.offsetHeight:0)-4}
  function stepTopic(dir){var t=document.getElementById('side-tree');if(!t)return;var ns=Array.prototype.filter.call(t.querySelectorAll('.sb-topic'),function(n){return n.offsetHeight>0});if(!ns.length)return;
    var pin=t.querySelector('.sb-pin'),top=t.getBoundingClientRect().top+(pin?pin.offsetHeight:0),cur=-1;ns.forEach(function(n,i){if(n.getBoundingClientRect().top<=top+8)cur=i});
    var k=dir>0?cur+1:(cur>=0&&ns[cur].getBoundingClientRect().top<top-8?cur:cur-1);k=Math.max(0,Math.min(ns.length-1,k));jumpTopic(ns[k].dataset.key)}
  function fillPick(g){if(!g||g.dataset.full)return;var pk=document.getElementById('side-pick'),names=(J2(pk.dataset.sets)||{})[g.dataset.set]||[];g.dataset.full='1';
    names.forEach(function(n){var b=document.createElement('button'),i=document.createElement('img');b.type='button';b.className='pk-i';b.dataset.pic=g.dataset.set+'/'+n;b.title=n;i.width=32;i.height=32;i.loading='lazy';i.alt=n;i.src='/static/pics/'+encodeURIComponent(g.dataset.set)+'/'+encodeURIComponent(n)+'.png';b.appendChild(i);g.appendChild(b)})}
  function J2(x){try{return JSON.parse(x)}catch(e){return null}}
  function openPick(img){var pk=document.getElementById('side-pick');if(!pk)return;fillPick(pk.querySelector('.pk-grid:not([hidden])'));var r=img.getBoundingClientRect(),w=Math.min(440,window.innerWidth-16);pk.dataset.tid=img.dataset.tpic;pk.style.width=w+'px';pk.hidden=false;
    pk.style.left=Math.max(8,Math.min(r.left,window.innerWidth-w-8))+'px';var h=pk.offsetHeight,top=r.bottom+6;if(top+h>window.innerHeight-8)top=Math.max(8,r.top-h-6);pk.style.top=top+'px'}
  function applyHome(){var t=document.getElementById('home-tree');if(!t)return;var st=J(KH,{o:{},d:0});
    t.classList.toggle('show-done',!!st.d);var db=document.querySelector('[data-done-all]');
    if(db){db.setAttribute('aria-pressed',st.d?'true':'false');db.textContent=db.textContent.replace(/^(show|hide)/,st.d?'hide':'show')}
    t.querySelectorAll('.ht-node[data-x]').forEach(function(n){var o=st.o[n.dataset.key];var open=o==null?n.dataset.auto==='1':o===1;
      n.classList.toggle('open',open);var l=n.querySelector(':scope > .ht-row > .ht-lbl');if(l)l.setAttribute('aria-expanded',open?'true':'false')})}
  var mine={SideTree:{mounted:function(){var s=this;applySide();window.__sideHook=this;var dn=J(KD,[]);if(dn.length)this.pushEvent('side_done',{keys:dn});this._pf=function(e){s.pushEvent('prefetch',{href:e.detail.href})};window.addEventListener('plk:prefetch',this._pf)},beforeUpdate:function(){window.PlkSideSnap&&window.PlkSideSnap()},updated:function(){applySide();window.PlkSideMoved&&window.PlkSideMoved()},destroyed:function(){if(window.__sideHook===this)window.__sideHook=null;window.removeEventListener('plk:prefetch',this._pf)}},HomeTree:{mounted:function(){applyHome();window.__homeHook=this;if(J(KH,{o:{},d:0}).d)this.pushEvent('home_done',{on:true})},updated:applyHome,destroyed:function(){if(window.__homeHook===this)window.__homeHook=null}}},hk=Object.assign({},mine);
  // app.js (deferred, runs after this) assigns window.PoliankaHooks = its Hooks object and boots with it: merge ours in on assignment
  Object.defineProperty(window,'PoliankaHooks',{configurable:true,get:function(){return hk},set:function(v){hk=Object.assign(v||{},mine)}});
  document.addEventListener('DOMContentLoaded',function(){applySide();applyHome();var s=document.querySelector('#side .sel');if(s&&s.scrollIntoView)s.scrollIntoView({block:'nearest'})});
  document.addEventListener('click',function(e){var x=e.target.closest?e.target:null;if(!x)return;var el;
    if(el=x.closest('#side .tw')){e.preventDefault();var n=nodeOf(el),c=J(KC,[]),i=c.indexOf(n.dataset.key);if(i>=0)c.splice(i,1);else c.push(n.dataset.key);S(KC,c);applySide();return}
    if(el=x.closest('#side-strip .sj')){jumpTopic(el.dataset.jt);if(el.classList.contains('on')||!el.dataset.phxLink)e.preventDefault();return}
    if(el=x.closest('.pill[data-filter]')){var fv=el.dataset.filter;S(KP,J(KP,'')===fv?'':fv);applySide();return}
    if(el=x.closest('.tpic[data-tpic]')){e.preventDefault();openPick(el);return}
    if(el=x.closest('#side-pick .pk-tab')){var pk=document.getElementById('side-pick');pk.querySelectorAll('.pk-tab').forEach(function(b){b.classList.toggle('on',b===el)});pk.querySelectorAll('.pk-grid').forEach(function(g){g.hidden=g.dataset.set!==el.dataset.set;if(!g.hidden)fillPick(g)});return}
    if(el=x.closest('#side-pick .pk-i')){var pk2=document.getElementById('side-pick'),tid=pk2.dataset.tid;pk2.hidden=true;if(tid&&window.__sideHook)window.__sideHook.pushEvent('side_pic',{tid:tid,pic:el.dataset.pic});return}
    var pkb=document.getElementById('side-pick');if(pkb&&!pkb.hidden&&!x.closest('#side-pick'))pkb.hidden=true;
    if(el=x.closest('[data-done-toggle]')){var k=nodeOf(el).dataset.key,d=J(KD,[]),j=d.indexOf(k);if(j>=0)d.splice(j,1);else d.push(k);S(KD,d);if(window.__sideHook)window.__sideHook.pushEvent('side_done',{keys:d});applySide();return}
    if(x.closest('#drawer-btn')){document.body.classList.add('drawer-open');return}
    if(x.closest('[data-drawer-close]')){document.body.classList.remove('drawer-open');return}
    if(el=x.closest('.ht-tw')){e.preventDefault();var hn=el.closest('.ht-node'),st=J(KH,{o:{},d:0});st.o[hn.dataset.key]=hn.classList.contains('open')?0:1;S(KH,st);applyHome();return}
    if(x.closest('[data-done-all]')){var s2=J(KH,{o:{},d:0});s2.d=s2.d?0:1;S(KH,s2);if(window.__homeHook)window.__homeHook.pushEvent('home_done',{on:!!s2.d});applyHome();return}
    if((el=x.closest('#side .sb-row'))&&!x.closest('a,button,input,select,textarea,summary,label,[role=button]')){var lb=el.querySelector('a.lbl');if(lb){e.preventDefault();lb.dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true,button:0,ctrlKey:e.ctrlKey,metaKey:e.metaKey,shiftKey:e.shiftKey,altKey:e.altKey}));return}}
    document.querySelectorAll('details.menu[open]').forEach(function(m){if(!m.contains(x))m.open=false})});
  // model picker: its `open` is client-owned (ignored by LiveView patches), so close it on any outside press
  document.addEventListener('pointerdown',function(e){document.querySelectorAll('details.modelsel[open]').forEach(function(m){if(!m.contains(e.target))m.open=false})},true);
  document.addEventListener('contextmenu',function(e){var r=e.target.closest&&e.target.closest('#side .sb-row.sess');if(!r||e.shiftKey)return;var b=r.querySelector('.sb-more');if(!b)return;e.preventDefault();b.click()});
  (function(){var t=null,fired=false;document.addEventListener('touchstart',function(e){var r=e.target.closest&&e.target.closest('#side .sb-row.sess');if(!r)return;fired=false;t=setTimeout(function(){var b=r.querySelector('.sb-more');if(b){fired=true;b.click()}},550)},{passive:true});['touchend','touchmove','touchcancel'].forEach(function(n){document.addEventListener(n,function(e){clearTimeout(t);if(n==='touchend'&&fired){e.preventDefault();fired=false}},{passive:false})})})();
  document.addEventListener('keydown',function(e){if(e.altKey&&!e.ctrlKey&&!e.metaKey&&(e.key==='ArrowUp'||e.key==='ArrowDown')&&document.getElementById('side-tree')){e.preventDefault();stepTopic(e.key==='ArrowDown'?1:-1);return}
  if(e.key==='Escape'){var pe=document.getElementById('side-pick');if(pe)pe.hidden=true;document.body.classList.remove('drawer-open');document.querySelectorAll('details.menu[open],details.modelsel[open]').forEach(function(m){m.open=false})}});
  window.addEventListener('phx:page-loading-stop',function(){document.body.classList.remove('drawer-open');applySide()});
  // error toasts (push_event "toast" {kind, text}): an error stays until dismissed (x), never auto-hides; others last 6 s
  window.addEventListener('phx:toast',function(e){var d=e.detail||{},box=document.getElementById('plk-toasts');if(!box||!d.text)return;
    var kind=d.kind==='err'?'err':'note';
    box.querySelectorAll('.fb-toast').forEach(function(t){if(t.dataset.text===d.text)t.remove()});
    var t=document.createElement('div');t.className='fb-toast '+kind;t.dataset.text=d.text;t.setAttribute('role',kind==='err'?'alert':'status');
    var m=document.createElement('span');m.textContent=d.text;var x=document.createElement('button');x.type='button';x.className='fb-x';x.setAttribute('aria-label','Dismiss');x.textContent='\u00d7';
    x.addEventListener('click',function(){t.remove()});t.appendChild(m);t.appendChild(x);box.appendChild(t);
    if(kind!=='err')setTimeout(function(){t.remove()},6000)});
  })();
  """
  def shell_js, do: @shell_js

  # priv/static/stepfold.js: folds the dead-rendered transcript's step runs before first paint (app.js hooks reuse it)
  @stepfold_path Path.expand("../../../priv/static/stepfold.js", __DIR__)
  @external_resource @stepfold_path
  @stepfold_js File.read!(@stepfold_path)
  def stepfold_js, do: @stepfold_js

  defp styles(assigns) do
    ~H"""
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("core.css")} />
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("lv.css")} />
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("shell.css")} />
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("cards.css")} />
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("jobs.css")} />
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("start_card.css")} />
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("pages_a.css")} />
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("ptable.css")} />
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("status.css")} />
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("decisions.css")} />
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("pop.css")} />
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("pages_b.css")} />
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("sidebar.css")} />
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("attention.css")} />
    """
  end

  defp scripts(assigns) do
    ~H"""
    <script defer src={PoliankaWeb.Assets.url("nav.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("sideresize.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("side_hold.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("stepfold.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("app.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("jobs.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("start_card.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("attach.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("presence.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("mermaid.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("lightbox.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("pop.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("table.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("modal.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("model_filter.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("assets_reload.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("keys.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("pwa.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("vega.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("localtime.js")}></script>
    <script defer src={PoliankaWeb.Assets.url("attention.js")}></script>
    """
  end
end
