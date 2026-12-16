/// 原版阅读离散分页引擎（Pro 0.0.27）。
///
/// 定罪：CSS columns 在真机上栏宽/栏距/可视宽对不上，左右滑
/// 多栏重叠、半页、图片串页（0.0.25/0.0.26 两版录屏实锤），
/// 列布局的几何由 WebView 内部决定，宿主无法保证不重叠。
/// 改离散页：JS 把章节 DOM 切成一页页恰好一屏的 .cm-page
/// （克隆节点、实测高度、超高段落按字二分拆分），页与页在
/// flex 轨道上首尾相接、overflow:hidden 封口，物理上不可能
/// 重叠。滑动跟手、松手吸附整页；点按左右三分翻页、中间开
/// 关上下栏；链接点按跳章/锚点不翻页；图片限高整页内。
const String kReaderPagerJs = r'''
(function(){
  if(window.__cmPagerInstalled) return;
  window.__cmPagerInstalled=true;
  var S={mode:'scroll',simul:false,cover:false,dual:false,margin:20,
    page:0,total:1,step:1,ratio:0,building:false,vw:0,
    track:null,pageEls:[],raf:0,pendingDx:0,hasSel:false,
    dragging:false,fontRepaged:false,fs:20};
  window.__cmPaged=false;
  function $(id){return document.getElementById(id);}
  function call(name){
    try{
      var args=[name].concat([].slice.call(arguments,1));
      window.flutter_inappwebview.callHandler.apply(
        window.flutter_inappwebview,args);
    }catch(e){}
  }
  var BLOCK={P:1,H1:1,H2:1,H3:1,H4:1,H5:1,H6:1,LI:1,UL:1,OL:1,
    BLOCKQUOTE:1,DIV:1,SECTION:1,ARTICLE:1,MAIN:1,HEADER:1,
    FOOTER:1,NAV:1,ASIDE:1,FIGURE:1,FIGCAPTION:1,TABLE:1,PRE:1,
    HR:1,FORM:1,FIELDSET:1,DL:1,DT:1,DD:1,CENTER:1,ADDRESS:1};
  var CONTAINER={DIV:1,SECTION:1,ARTICLE:1,MAIN:1,HEADER:1,
    FOOTER:1,NAV:1,ASIDE:1,CENTER:1,FORM:1,FIELDSET:1,
    BLOCKQUOTE:1,LI:1,DD:1,FIGURE:1};
  var SKIP={SCRIPT:1,STYLE:1,LINK:1,META:1,TITLE:1,HEAD:1,
    NOSCRIPT:1,INPUT:1,BUTTON:1,SELECT:1,TEXTAREA:1};
  function hasBlockChild(el){
    for(var i=0;i<el.children.length;i++){
      if(BLOCK[el.children[i].tagName]) return true;
    }
    return false;
  }
  function collect(node,chain,out){
    var kids=node.childNodes;
    for(var i=0;i<kids.length;i++){
      var n=kids[i];
      if(n.nodeType===3){
        if(n.nodeValue.replace(/\s+/g,'')){
          var d=document.createElement('div');
          d.appendChild(document.createTextNode(n.nodeValue));
          out.push({el:d,chain:chain});
        }
      }else if(n.nodeType===1){
        if(SKIP[n.tagName]) continue;
        if(CONTAINER[n.tagName] && hasBlockChild(n)){
          collect(n,chain.concat([n]),out);
        }else{
          out.push({el:n,chain:chain});
        }
      }
    }
  }
  function stripIds(root){
    if(root.id){root.setAttribute('data-cm-anchor',root.id);
      root.removeAttribute('id');}
    var all=root.querySelectorAll('[id]');
    for(var i=0;i<all.length;i++){
      all[i].setAttribute('data-cm-anchor',all[i].id);
      all[i].removeAttribute('id');
    }
  }
  function wrapChain(unit,innerNode){
    var node=innerNode;
    for(var i=unit.chain.length-1;i>=0;i--){
      var c=unit.chain[i].cloneNode(false);
      c.removeAttribute('id');
      c.appendChild(node);
      node=c;
    }
    return node;
  }
  function textNodes(root){
    var out=[],w=document.createTreeWalker(root,NodeFilter.SHOW_TEXT);
    while(w.nextNode()) out.push(w.currentNode);
    return out;
  }
  function pruneText(root,from,to){
    var nodes=textNodes(root),pos=0;
    nodes.forEach(function(n){
      var len=n.nodeValue.length;
      var s=Math.max(from-pos,0),e=Math.min(to-pos,len);
      n.nodeValue=(e>s)?n.nodeValue.substring(s,e):'';
      pos+=len;
    });
  }
  function dropAtomics(root){
    var list=root.querySelectorAll('img,svg,video,iframe,table');
    for(var i=0;i<list.length;i++) list[i].remove();
  }
  function makeInner(){
    var inner=document.createElement('div');
    inner.className='cm-page-inner';
    return inner;
  }
  function paginate(){
    var wrap=$('cm-page-wrap');
    var pages=$('cm-pages');
    if(!wrap||!pages) return;
    S.building=true;
    var track=$('cm-track');
    track.innerHTML='';
    var measure=$('cm-measure');
    measure.innerHTML='';
    var inner=makeInner();
    measure.appendChild(inner);
    var units=[];
    collect(wrap,[],units);
    S.fs=parseFloat(getComputedStyle(document.body).fontSize)||20;
    var innerH=inner.clientHeight;
    var pageCount=0;
    function fits(){
      return inner.scrollHeight<=innerH+2;
    }
    function finalize(){
      var page=document.createElement('div');
      page.className='cm-page';
      page.appendChild(inner);
      track.appendChild(page);
      pageCount++;
      inner=makeInner();
      measure.appendChild(inner);
    }
    function tryAppend(node){
      inner.appendChild(node);
      if(fits()) return true;
      inner.removeChild(node);
      return false;
    }
    function isHeading(el){return /^H[1-6]$/.test(el.tagName);}
    function placeUnit(unit,node){
      // 标题不落在页尾孤行：后面至少留两行正文的高度
      if(isHeading(unit.el) && inner.childNodes.length>0){
        inner.appendChild(node);
        var left=innerH-inner.scrollHeight;
        var fs=S.fs;
        if(left<fs*2.4 && !fits()){
          inner.removeChild(node);
          finalize();
          inner.appendChild(node);
          return true;
        }
        if(left<fs*2.4){
          inner.removeChild(node);
          finalize();
          inner.appendChild(node);
          return true;
        }
        return true;
      }
      return tryAppend(node);
    }
    function splitUnit(unit){
      // 返回 true 表示已处理完（可能拆成多页）
      var proto=unit.el;
      var total=textNodes(proto).reduce(function(a,n){
        return a+n.nodeValue.length;},0);
      var hasAtomic=!!proto.querySelector('img,svg,video,iframe,table');
      if(total<8){
        // 原子块（图片/表格/分隔线）：独占一页，CSS 限高封口
        if(inner.childNodes.length>0) finalize();
        var solo=wrapChain(unit,proto.cloneNode(true));
        stripIds(solo);
        inner.appendChild(solo);
        finalize();
        return true;
      }
      var rest=0;
      var guard=0;
      while(rest<total && guard++<200){
        var remaining=total-rest;
        var whole=proto.cloneNode(true);
        pruneText(whole,rest,total);
        if(rest>0) dropAtomics(whole);
        var wholeNode=wrapChain(unit,whole);
        stripIds(wholeNode);
        if(tryAppend(wholeNode)) return true;
        // 二分找当前页能装下的最多字数
        var lo=0,hi=remaining;
        while(lo<hi){
          var mid=Math.ceil((lo+hi)/2);
          var cand=proto.cloneNode(true);
          pruneText(cand,rest,rest+mid);
          if(rest>0) dropAtomics(cand);
          var candNode=wrapChain(unit,cand);
          stripIds(candNode);
          inner.appendChild(candNode);
          var ok=fits();
          inner.removeChild(candNode);
          if(ok) lo=mid; else hi=mid-1;
        }
        if(lo<=0){
          if(inner.childNodes.length>0){finalize();continue;}
          lo=Math.min(remaining,1);
        }
        // 当前页只装得下零星几字且非空页：整段挪下一页更舒服
        if(inner.childNodes.length>0 && lo<24 && remaining>lo){
          finalize();
          continue;
        }
        var part=proto.cloneNode(true);
        pruneText(part,rest,rest+lo);
        if(rest>0) dropAtomics(part);
        var partNode=wrapChain(unit,part);
        stripIds(partNode);
        inner.appendChild(partNode);
        rest+=lo;
        if(rest<total) finalize();
      }
      return true;
    }
    units.forEach(function(unit){
      var clone=unit.el.cloneNode(true);
      var imgs=clone.querySelectorAll?clone.querySelectorAll('img'):[];
      for(var ii=0;ii<imgs.length;ii++){
        imgs[ii].decoding='async';
        if(imgs[ii].naturalWidth>0){
          imgs[ii].style.aspectRatio=
            imgs[ii].naturalWidth+'/'+imgs[ii].naturalHeight;
        }
      }
      var node=wrapChain(unit,clone);
      stripIds(node);
      if(placeUnit(unit,node)) return;
      splitUnit(unit);
    });
    if(inner.childNodes.length>0 || pageCount===0) finalize();
    measure.innerHTML='';
    S.total=Math.max(pageCount,1);
    S.building=false;
    S.track=track;
    S.pageEls=[].slice.call(track.children);
    updateWindow();
  }
  function maxStart(){
    if(S.dual) return Math.max(0,S.total-(S.total%2?1:2));
    return Math.max(0,S.total-1);
  }
  function align(p){
    p=Math.max(0,Math.min(p,maxStart()));
    if(S.dual) p=p-(p%2);
    return p;
  }
  function updateWindow(){
    // 虚拟化（Pro 0.0.28）：只画当前±2页，远页 visibility
    // hidden 跳过绘制（保留占位宽度，轨道几何不变）；目录/
    // 图片章页数多时滑动不再全章一起画
    var lo=S.page-2,hi=S.page+S.step+1;
    for(var i=0;i<S.pageEls.length;i++){
      var v=(i>=lo&&i<=hi)?'visible':'hidden';
      if(S.pageEls[i].style.visibility!==v){
        S.pageEls[i].style.visibility=v;
      }
    }
  }
  function clearPins(){
    if(S.pinTimer){clearTimeout(S.pinTimer);S.pinTimer=0;}
    (S.pinEls||[]).forEach(function(el){
      el.style.transform='';el.style.transition='';
      el.style.zIndex='';
    });
    S.pinEls=[];S.pinActive=false;
  }
  function pinPages(from,count,offset,animate,z){
    var els=[];
    for(var i=from;i<from+count;i++){
      var el=S.pageEls[i];
      if(!el) continue;
      el.style.zIndex=String(z);
      el.style.transition=animate
        ?('transform .25s cubic-bezier(.25,.8,.35,1)'):'none';
      el.style.transform='translate3d('+offset+'px,0,0)';
      els.push(el);
    }
    return els;
  }
  function applyTransform(dx,animate){
    var track=S.track||$('cm-track');
    if(!track) return;
    S.track=track;
    var w=S.vw||window.innerWidth;
    dx=dx||0;
    track.style.transition=animate
      ?('transform '+(S.simul?'.38s':'.25s')+' cubic-bezier(.25,.8,.35,1)')
      :'none';
    track.style.transform='translate3d('+
      (-S.page*(w/S.step)+dx)+'px,0,0)';
    if(!S.cover){clearPins();return;}
    // 覆盖：离场页钉在原位，入场页滑入盖过它（旧版覆盖
    // chip 实际传 simul，只变动画时长）。拖动中 dx 定方向；
    // 松手/点按落位时按 animFrom 定方向补钉
    if(dx<0 && S.page<maxStart()){
      clearPins();
      S.pinEls=pinPages(S.page,S.step,-dx,false,1)
        .concat(pinPages(S.page+S.step,S.step,0,false,2));
      S.pinActive=true;
    }else if(dx>0 && S.page>0){
      clearPins();
      S.pinEls=pinPages(S.page-S.step,S.step,w-dx,false,1)
        .concat(pinPages(S.page,S.step,0,false,2));
      S.pinActive=true;
    }else if(animate && S.animFrom!=null && S.animFrom!==S.page){
      var from=S.animFrom;
      var wasActive=S.pinActive;
      var oldPins=S.pinEls||[];
      S.pinEls=[];
      if(S.page>from){
        // 下一页：旧页钉住（本地偏移 0/拖动量 -> 整屏宽），
        // 新页在上层滑入
        oldPins.forEach(function(el){el.style.zIndex='1';});
        S.pinEls=pinPages(from,S.step,w,true,1)
          .concat(pinPages(S.page,S.step,0,false,2));
      }else{
        // 上一页：目标页钉住在下层，当前页滑出揭开它。
        // 点按（无拖动）时先无过渡预置偏移再过渡回 0，
        // 否则目标页跟着轨道一起动、不是覆盖
        if(!wasActive){
          pinPages(S.page,S.step,w,false,1);
          void track.offsetWidth;
        }
        S.pinEls=pinPages(S.page,S.step,0,true,1)
          .concat(pinPages(from,S.step,0,false,2));
      }
      S.pinActive=false;
      S.animFrom=null;
      if(S.pinTimer)clearTimeout(S.pinTimer);
      S.pinTimer=setTimeout(clearPins,320);
    }else if(animate){
      // 拖动取消回原页：钉页随轨道一起回位后清理
      var pins=S.pinEls||[];
      pins.forEach(function(el){
        el.style.transition=
          'transform .25s cubic-bezier(.25,.8,.35,1)';
        el.style.transform='translate3d(0,0,0)';
      });
      S.pinActive=false;
      if(S.pinTimer)clearTimeout(S.pinTimer);
      if(pins.length)S.pinTimer=setTimeout(clearPins,320);
    }else if(!animate){
      clearPins();
    }
  }
  function report(){
    S.ratio=S.total<=1?1:Math.min(1,S.page/(S.total-1));
    call('cmPage',String(S.page+1),String(S.total),
      S.ratio.toFixed(4));
  }
  function setPage(p,animate){
    S.animFrom=S.page;
    S.page=align(p);
    updateWindow();
    applyTransform(0,animate!==false);
    report();
  }
  window.__cmGo=function(dir){
    if(S.mode!=='paged') return 'scroll';
    var next=S.page+dir*S.step;
    if(dir>0 && S.page>=maxStart()) return 'end';
    if(dir<0 && S.page<=0) return 'start';
    setPage(next,true);
    return 'ok';
  };
  window.__cmGotoAnchor=function(anchor){
    if(!anchor) return false;
    var pages=document.querySelectorAll('#cm-track .cm-page');
    for(var i=0;i<pages.length;i++){
      if(pages[i].querySelector(
          '[data-cm-anchor="'+anchor.replace(/"/g,'')+'"]')){
        setPage(i,false);
        return true;
      }
    }
    var src=$('cm-page-wrap');
    if(src){
      var el=src.querySelector('[id="'+anchor.replace(/"/g,'')+'"]');
      if(el && S.mode!=='paged'){el.scrollIntoView();return true;}
    }
    return false;
  };
  var repTimer=null;
  function repaginateKeep(){
    if(S.mode!=='paged') return;
    var ratio=S.total<=1?0:S.page/(S.total-1);
    paginate();
    setPage(Math.round(ratio*(S.total-1)),false);
  }
  window.__cmRepaginate=function(){repaginateKeep();};
  function ensureDom(){
    if($('cm-pages')) return;
    var pages=document.createElement('div');
    pages.id='cm-pages';
    var track=document.createElement('div');
    track.id='cm-track';
    pages.appendChild(track);
    document.body.appendChild(pages);
    var measure=document.createElement('div');
    measure.id='cm-measure';
    measure.className='cm-page';
    document.body.appendChild(measure);
    bindTouch(pages);
  }
  window.__cmSetup=function(cfg){
    S.mode=cfg.mode;
    S.simul=!!cfg.simul;
    S.cover=!!cfg.cover;
    clearPins();
    S.dualWanted=!!cfg.dual;
    S.dual=S.dualWanted && window.innerWidth>window.innerHeight;
    S.margin=cfg.margin||20;
    S.vw=window.innerWidth;
    S.step=S.dual?2:1;
    window.__cmPaged=(S.mode==='paged');
    document.documentElement.classList.toggle('cm-paged',window.__cmPaged);
    document.documentElement.classList.toggle('cm-dual',S.dual);
    if(S.mode!=='paged'){
      var p=$('cm-pages'); if(p) p.style.display='none';
      var m=$('cm-measure'); if(m) m.style.display='none';
      return 'scroll';
    }
    ensureDom();
    $('cm-pages').style.display='block';
    $('cm-measure').style.display='block';
    paginate();
    if(cfg.anchor && window.__cmGotoAnchor(cfg.anchor)){
      return 'ok';
    }
    var ratio=(typeof cfg.ratio==='number')?cfg.ratio:0;
    setPage(Math.round(ratio*(S.total-1)),false);
    if(document.fonts && document.fonts.ready && !S.fontRepaged){
      S.fontRepaged=true;
      document.fonts.ready.then(function(){
        if(S.mode==='paged' && !S.dragging) repaginateKeep();
      });
    }
    return 'ok';
  };
  window.addEventListener('resize',function(){
    if(S.mode!=='paged') return;
    clearTimeout(repTimer);
    repTimer=setTimeout(function(){
      S.vw=window.innerWidth;
      S.dual=!!S.dualWanted && window.innerWidth>window.innerHeight;
      S.step=S.dual?2:1;
      document.documentElement.classList.toggle('cm-dual',S.dual);
      repaginateKeep();
    },250);
  });
  // 图片加载完不再重排（Pro 0.0.28）：图片页 CSS 限高封口、
  // 已加载图预留 aspect-ratio，迟到解码不改变页几何；
  // 旧版每张图到货整章重排正是图片页滑动卡顿源头
  document.addEventListener('selectionchange',function(){
    S.hasSel=!!window.getSelection().toString();
  });
  function linkTap(target){
    var a=target && target.closest ? target.closest('a') : null;
    if(!a) return false;
    var href=a.getAttribute('href')||'';
    if(!href) return false;
    if(href.charAt(0)==='#'){
      if(S.mode==='paged') window.__cmGotoAnchor(href.substring(1));
      return true;
    }
    call('cmLink',href,(a.textContent||'').trim());
    return true;
  }
  document.addEventListener('click',function(e){
    var a=e.target && e.target.closest ? e.target.closest('a') : null;
    if(a){
      var href=a.getAttribute('href')||'';
      if(href && href.charAt(0)!=='#'){
        e.preventDefault();
        // 触摸已处理过的不重复跳
        if(Date.now()-(window.__cmLinkAt||0)>600){
          call('cmLink',href,(a.textContent||'').trim());
        }
      }else if(href && S.mode==='paged'){
        e.preventDefault();
      }
    }
  },true);
  function bindTouch(pages){
    var sx=0,sy=0,st=0,dx=0,dragging=false,decided=false;
    pages.addEventListener('touchstart',function(e){
      var t=e.touches[0];
      sx=t.clientX;sy=t.clientY;st=Date.now();dx=0;
      dragging=false;decided=false;
      S.vw=window.innerWidth;
    },{passive:true});
    pages.addEventListener('touchmove',function(e){
      if(S.hasSel) return;
      var t=e.touches[0];
      dx=t.clientX-sx;
      var dy=t.clientY-sy;
      if(!decided){
        if(Math.abs(dx)>10 && Math.abs(dx)>Math.abs(dy)*1.2){
          dragging=true;decided=true;
        }else if(Math.abs(dy)>14){
          decided=true;
        }
      }
      if(dragging){
        e.preventDefault();
        S.dragging=true;
        var shown=dx;
        if((S.page<=0 && dx>0)||(S.page>=maxStart() && dx<0)){
          shown=dx*0.35;
        }
        // rAF 合帧：一帧只写一次 transform，不读布局
        S.pendingDx=shown;
        if(!S.raf){
          S.raf=requestAnimationFrame(function(){
            S.raf=0;
            applyTransform(S.pendingDx,false);
          });
        }
      }
    },{passive:false});
    pages.addEventListener('touchend',function(e){
      S.dragging=false;
      if(S.raf){cancelAnimationFrame(S.raf);S.raf=0;}
      var t=e.changedTouches[0];
      var dt=Date.now()-st;
      if(dragging){
        var thr=Math.min(70,window.innerWidth*0.18);
        var vel=dt>0?Math.abs(dx)/dt:0;
        if(dx<-thr||(dx<-24&&vel>0.45)){
          if(S.page>=maxStart()){applyTransform(0,true);call('cmEdge','1');}
          else setPage(S.page+S.step,true);
        }else if(dx>thr||(dx>24&&vel>0.45)){
          if(S.page<=0){applyTransform(0,true);call('cmEdge','-1');}
          else setPage(S.page-S.step,true);
        }else{
          applyTransform(0,true);
        }
        dragging=false;
        return;
      }
      if(dt<400 && Math.abs(t.clientX-sx)<24 &&
         Math.abs(t.clientY-sy)<24 &&
         !S.hasSel){
        if(e.target && e.target.tagName==='IMG' && e.target.src){
          call('cmImage',e.target.src);
          return;
        }
        if(linkTap(e.target)){
          window.__cmLinkAt=Date.now();
          return;
        }
        var x=t.clientX/window.innerWidth;
        if(x<=0.33){
          if(window.__cmGo(-1)==='start') call('cmEdge','-1');
        }else if(x>=0.67){
          if(window.__cmGo(1)==='end') call('cmEdge','1');
        }else{
          call('cmTap','0.5');
        }
      }
    },{passive:true});
  }
})();
''';
