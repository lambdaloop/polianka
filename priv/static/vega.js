// Vega-Lite island (loaded on demand; vendored, no CDN)
(function(){
  var loading = null;
  function load(){ if (loading) return loading; loading = new Promise(function(res){ var urls = ['/static/vendor/vega.min.js','/static/vendor/vega-lite.min.js','/static/vendor/vega-embed.min.js']; (function next(i){ if (i>=urls.length) return res(); var s=document.createElement('script'); s.src=urls[i]; s.onload=function(){ next(i+1); }; document.head.appendChild(s); })(0); }); return loading; }
  // ef-cherie: vega-lite draws on white with black axes by default; in the dark theme use the hub's tokens (surface, line, muted) and the ef-cherie rainbow-0..8 for categories. Light is untouched.
  var RAINBOW = ['#f470df','#e5b76f','#ef80bf','#8fbaef','#f59280','#a897ef','#ff78aa','#9ac0e4','#df7fff'];
  function vcfg(){
    if (document.documentElement.dataset.theme === 'light') return {};
    var cs = getComputedStyle(document.documentElement), v = function(n){ return cs.getPropertyValue(n).trim(); };
    var fg = v('--fg'), muted = v('--muted'), line = v('--line');
    return {background: v('--surface-2'), view: {stroke: line}, range: {category: RAINBOW},
      title: {color: fg, subtitleColor: muted}, axis: {domainColor: line, gridColor: line, tickColor: line, labelColor: muted, titleColor: fg},
      legend: {labelColor: muted, titleColor: fg}, header: {labelColor: muted, titleColor: fg}};
  }
  function scan(){ var els = document.querySelectorAll('[data-vega]:not([data-done])'); if (!els.length) return; load().then(function(){ els.forEach(function(el){ el.setAttribute('data-done','1'); fetch(el.dataset.vega).then(function(r){ return r.json(); }).then(function(spec){ vegaEmbed(el, spec, {actions:false, config: vcfg()}); }).catch(function(e){ el.textContent = 'could not render plot: ' + e; }); }); }); }
  document.addEventListener('DOMContentLoaded', scan); window.addEventListener('phx:page-loading-stop', scan);
  new MutationObserver(function(){ if (document.querySelector('[data-vega]:not([data-done])')) scan(); }).observe(document.documentElement, {childList: true, subtree: true});
})();
