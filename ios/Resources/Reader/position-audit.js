// Installed only by DEBUG builds launched with --ui-scroll-audit. Observation
// must never scroll, focus, clear selection, or change the reader's follow state.
(() => {
  let state = {view:'text',active:true,panel:false}, topInset = 0, bottomInset = 0, panelInset = 0, pending = false;
  let previous = null, watched = null;
  const visible = element => !element.closest('[hidden],[data-display-hidden="true"]');
  function firstVisibleCharacter(element) {
    const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
    let node, offset = 0;
    while ((node = walker.nextNode())) {
      if (!visible(node.parentElement) || node.parentElement.closest('.display-hidden')) {
        offset += node.length; continue;
      }
      for (let index = 0; index < node.length; index++) {
        if (/\s/.test(node.data[index])) continue;
        const range = document.createRange(); range.setStart(node,index); range.setEnd(node,index+1);
        const rect = [...range.getClientRects()].find(r => r.width > 0 && r.height > 0 &&
          r.bottom > topInset + 1 && r.top < window.innerHeight);
        if (rect) return {character:offset+index,lineTop:rect.top,
          lineOffset:topInset-rect.top,quote:element.textContent.slice(offset+index,offset+index+100)};
      }
      offset += node.length;
    }
    return null;
  }
  const rectValue = r => ({x:r.left,y:r.top,top:r.top,bottom:r.bottom,left:r.left,right:r.right,width:r.width,height:r.height});
  function rangeGeometry(range) {
    const rects=[...range.getClientRects()].filter(r=>r.width>0&&r.height>0).map(rectValue);
    if(!rects.length)return {rect:null,rects};
    const left=Math.min(...rects.map(r=>r.left)),right=Math.max(...rects.map(r=>r.right));
    const top=Math.min(...rects.map(r=>r.top)),bottom=Math.max(...rects.map(r=>r.bottom));
    return {rect:{x:left,y:top,left,right,top,bottom,width:right-left,height:bottom-top},rects};
  }
  function selectionGeometry() {
    const selection=window.getSelection();
    return selection&&!selection.isCollapsed&&selection.rangeCount
      ? rangeGeometry(selection.getRangeAt(0)) : {rect:null,rects:[]};
  }
  function selectionTargets(elements) {
    return elements.flatMap(element=>{
      // This known fixture word is measured only, never selected. Native input
      // must create the real range; a target outside the viewport is ineligible.
      if(!element.textContent.startsWith('Paragraph '))return [];
      const box=element.getBoundingClientRect();
      if(box.bottom<=topInset||box.top>=window.innerHeight)return [];
      const walker=document.createTreeWalker(element,NodeFilter.SHOW_TEXT);
      const first=walker.nextNode();if(!first)return [];
      const range=document.createRange();range.setStart(first,0);
      let node=first,remaining=9;
      while(node&&remaining>node.length){remaining-=node.length;node=walker.nextNode()}
      if(!node)return [];
      range.setEnd(node,remaining);
      const measured=rangeGeometry(range);
      if(range.toString()!=='Paragraph'||!measured.rect)return [];
      return [{block:Number(element.dataset.b),identity:element.dataset.readerAx??null,
        start:0,end:9,text:'Paragraph',...measured}];
    });
  }
  function d68Targets(elements) {
    // DEBUG observation only. Bound text walking and Range layout to four
    // visible paragraphs, 6000 UTF16 / 128 nodes each, eight measured ranges.
    const cost={paragraphs:0,characters:0,nodes:0,ranges:0,highlightRanges:0};
    const readableBottom=window.innerHeight-bottomInset-panelInset;
    const isVisible=node=>{
      for(let e=node.nodeType===1?node:node.parentElement;e;e=e.parentElement){
        const style=getComputedStyle(e);
        if(e.hidden||e.dataset.displayHidden==='true'||e.classList.contains('display-hidden')||
          style.display==='none'||style.visibility==='hidden')return false;
        if(e.id==='content')break;
      }return true;
    };
    const candidates=[];
    for(const element of elements){
      if(cost.paragraphs>=4)break;
      if(element.tagName!=='P'||!isVisible(element))continue;
      const box=element.getBoundingClientRect();
      if(box.bottom<=topInset||box.top>=readableBottom)continue;
      cost.paragraphs++;
      const text=element.textContent;if(text.length>6000)continue;
      const walker=document.createTreeWalker(element,NodeFilter.SHOW_TEXT),nodes=[];
      let node,offset=0;
      while((node=walker.nextNode())&&nodes.length<128){
        nodes.push({node,start:offset,end:offset+node.length});offset+=node.length;
      }
      cost.nodes+=nodes.length;cost.characters+=text.length;
      if(node||offset!==text.length)continue;
      const words=[...text.matchAll(/[A-Za-z]{2,}|[\u3400-\u9fff]/g)]
        .map(match=>({text:match[0],start:match.index,end:match.index+match[0].length}));
      candidates.push({element,text,nodes,words});
    }
    function target(candidate,word){
      if(!word||cost.ranges>=8)return null;
      const {element,nodes}=candidate;
      const a=nodes.find(n=>n.start<=word.start&&n.end>word.start);
      const b=nodes.find(n=>n.start<word.end&&n.end>=word.end);
      if(!a||!b||nodes.some(n=>n.end>word.start&&n.start<word.end&&!isVisible(n.node)))return null;
      const range=document.createRange();range.setStart(a.node,word.start-a.start);range.setEnd(b.node,word.end-b.start);
      cost.ranges++;const geometry=rangeGeometry(range);
      if(!geometry.rect||geometry.rects.some(r=>r.top<topInset||r.bottom>readableBottom||r.left<0||r.right>window.innerWidth))return null;
      return {block:Number(element.dataset.b),identity:element.dataset.readerAx??null,...word,...geometry};
    }
    let repeated=null,boundary=null;
    for(const candidate of candidates){
      const positions=new Map();
      for(const word of candidate.words){const list=positions.get(word.text)||[];list.push(word);positions.set(word.text,list)}
      const pair=[...positions.values()].find(list=>list.length>1);
      if(!pair)continue;
      const first=target(candidate,pair[0]),second=target(candidate,pair[1]);
      if(first&&second){repeated={text:pair[0].text,paragraph:candidate.text,first,second};break}
    }
    for(let i=0;i+1<candidates.length&&!boundary;i++){
      const a=candidates[i],b=candidates[i+1];
      // Only truly adjacent canonical paragraphs, never jump across an omitted
      // hidden paragraph or a heading to manufacture a cross-paragraph target.
      if(a.element.nextElementSibling!==b.element||a.element.dataset.b===b.element.dataset.b)continue;
      const from=target(a,a.words.at(-1)),to=target(b,b.words[0]);
      if(from&&to)boundary={from,to,fromParagraph:a.text,toParagraph:b.text};
    }
    function endpoint(node,offset){
      const element=(node.nodeType===1?node:node.parentElement)?.closest('#content [data-b]');
      if(!element)return null;
      const prefix=document.createRange();prefix.selectNodeContents(element);prefix.setEnd(node,offset);
      return {block:Number(element.dataset.b),identity:element.dataset.readerAx??null,offset:prefix.toString().length};
    }
    const selection=window.getSelection(),range=selection?.rangeCount&&!selection.isCollapsed?selection.getRangeAt(0):null;
    const selectionEndpoints=range?{start:endpoint(range.startContainer,range.startOffset),end:endpoint(range.endContainer,range.endOffset)}:null;
    // Preserve actual DOM boundaries even when a native Select All begins on
    // the article/body itself. Missing single-block anchors do not mean that
    // the real native selection is absent. This never changes that selection.
    const rawPoint=(node,offset)=>{
      const owner=(node.nodeType===1?node:node.parentElement)?.closest('#content [data-b]');
      return {nodeType:node.nodeType,nodeName:node.nodeName,offset,connected:node.isConnected,
        block:owner?Number(owner.dataset.b):null,identity:owner?.dataset.readerAx??null};
    };
    const nativeSelection=range?{text:range.toString(),
      start:rawPoint(range.startContainer,range.startOffset),end:rawPoint(range.endContainer,range.endOffset),
      scannedBlocks:Math.min(elements.length,512),truncated:elements.length>512,
      visibleBlocks:elements.slice(0,512).filter(element=>isVisible(element)&&range.intersectsNode(element)).map(element=>{
        const box=element.getBoundingClientRect();
        return {block:Number(element.dataset.b),identity:element.dataset.readerAx??null,text:element.textContent,
          inViewport:box.width>0&&box.height>0&&box.bottom>topInset&&box.top<readableBottom};
      })}:null;
    const painted=[],identities=new Set(candidates.map(c=>c.element.dataset.readerAx));
    // Inspect the existing CSS Highlight registry; do not reconstruct, register,
    // or style a highlight. Screenshots still establish its visible appearance.
    for(const mark of window.CSS?.highlights?.get('reader-user')||[]){
      if(cost.highlightRanges>=16)break;
      cost.highlightRanges++;
      const start=endpoint(mark.startContainer,mark.startOffset),end=endpoint(mark.endContainer,mark.endOffset);
      if(!start||!end||!identities.has(start.identity))continue;
      painted.push({start,end,text:mark.toString(),...rangeGeometry(mark)});
    }
    return {repeated,boundary,selectionEndpoints,nativeSelection,painted,cost};
  }
  function measureTrackedAnchor(){
    if(!watched)return null;
    const candidates=[...document.querySelectorAll('#content [data-b="'+watched.block+'"]')];
    const element=watched.identity ? candidates.find(item=>item.dataset.readerAx===watched.identity) : candidates[0];
    if(!element)return {...watched,available:false};
    const walker=document.createTreeWalker(element,NodeFilter.SHOW_TEXT);
    let node,remaining=watched.character;
    while((node=walker.nextNode())){
      if(remaining>=node.length){remaining-=node.length;continue}
      const range=document.createRange();range.setStart(node,remaining);range.setEnd(node,remaining+1);
      const rect=[...range.getClientRects()].find(r=>r.width>0&&r.height>0);
      if(!rect)return {...watched,available:false};
      const bounds={top:rect.top,bottom:rect.bottom,left:rect.left,right:rect.right,width:rect.width,height:rect.height};
      return {...watched,available:true,text:node.data[remaining],rect:bounds,
        visible:visible(element)&&rect.bottom>topInset+1&&rect.top<window.innerHeight-bottomInset-panelInset};
    }
    return {...watched,available:false};
  }
  let snapshotting=false;
  function snapshot(reason,details={}) {
    if(snapshotting)return null;
    snapshotting=true;
    try{return captureSnapshot(reason,details)}finally{snapshotting=false}
  }
  function captureSnapshot(reason,details) {
    if (!window.readerLocation) return;
    const elements = [...document.querySelectorAll('#content [data-b]')].filter(visible);
    let anchor = null;
    for (const element of elements) {
      const rect = element.getBoundingClientRect();
      if (rect.bottom <= topInset + 1 || rect.top >= window.innerHeight) continue;
      const text = firstVisibleCharacter(element);
      if (text) {
        anchor = {block:Number(element.dataset.b),identity:element.dataset.readerAx ?? null,
          paragraphOffset:topInset-rect.top,...text}; break;
      }
    }
    const articleWidth=document.getElementById('content')?.getBoundingClientRect().width ?? 0;
    const epoch=Date.now()/1000;
    if(!watched && previous?.anchor && previous.articleWidth!==articleWidth){
      watched={block:previous.anchor.block,character:previous.anchor.character,identity:previous.anchor.identity,
        sourceEpoch:previous.epoch,sourceWidth:previous.articleWidth,sourceLineTop:previous.anchor.lineTop};
    }
    const trackedAnchor=measureTrackedAnchor();
    // shell.html makes the table itself display:block/overflow-x:auto. Measure
    // that real scrolling element, not the enclosing paragraph or page offset.
    const tables=[...document.querySelectorAll('#content table')].map(table=>{
      const rect=table.getBoundingClientRect(),block=table.closest('[data-b]')?.dataset.b;
      return {block:block==null?null:Number(block),scrollLeft:table.scrollLeft,
        scrollWidth:table.scrollWidth,clientWidth:table.clientWidth,
        rect:{x:rect.x,y:rect.y,left:rect.left,right:rect.right,top:rect.top,
          bottom:rect.bottom,width:rect.width,height:rect.height}};
    });
    const visual = window.visualViewport;
    const measuredSelection=selectionGeometry(), targets=selectionTargets(elements);
    window.webkit?.messageHandlers?.reader?.postMessage({type:'auditPosition',
      reason,...details,epoch,...state,location:window.readerLocation(),anchor,articleWidth,trackedAnchor,tables,
      selection:window.readerSelection?.() ?? null,selectionRect:measuredSelection.rect,
      selectionRects:measuredSelection.rects,selectionTargets:targets,d68Targets:d68Targets(elements),y:window.scrollY,
      width:window.innerWidth,height:window.innerHeight,topInset,bottomInset,panelInset,
      visual:visual ? {width:visual.width,height:visual.height,offsetTop:visual.offsetTop,pageTop:visual.pageTop} : null});
    previous={anchor,articleWidth,epoch};
    return previous;
  }
  // UI-EVENT-AUDIT BEGIN
  // Capture the actual DOM click before the existing button handler disables it.
  // Never synthesize input or change propagation, selection or callback results.
  document.addEventListener('click',event=>{
    try{
      const button=event.target instanceof Element
        ? event.target.closest('#reader-translation button[data-action="saveTranslation"]') : null;
      if(!button)return;
      snapshot('translation-save:dom-click',{click:{clientX:event.clientX,clientY:event.clientY,
        trusted:event.isTrusted,disabled:button.disabled,buttonRect:rectValue(button.getBoundingClientRect())}});
    }catch{} // Observation failure cannot prevent the original click handler.
  },{capture:true,passive:true});
  // UI-EVENT-AUDIT END
  function schedule(reason) {
    if (pending) return;
    pending = true;
    requestAnimationFrame(() => { pending=false; snapshot(reason); });
  }
  // Native menu taps need not change the range or dispatch a DOM event. Read
  // the existing selection at the real source-read entry, before the operation
  // can present a panel or keyboard. Diagnostics must not block the operation.
  for(const name of ['readerValidateSelection','readerAskSnapshot','readerParagraph']){
    const original=window[name];
    if(typeof original!=='function')continue;
    window[name]=function(...args){
      if(!snapshotting){
        try{snapshot(name+':entry',name==='readerParagraph'
          ? {sourceReadBlock:typeof args[0]==='number'?args[0]:null} : {})}catch{}
      }
      return original.apply(this,args);
    };
  }
  for (const name of ['readerInsets','readerState']) {
    const original = window[name];
    window[name] = function (...arguments_) {
      const before=snapshot(name+':before');
      if(name==='readerState' && arguments_[0]?.panel===true && !state.panel && before?.anchor){
        watched={block:before.anchor.block,character:before.anchor.character,identity:before.anchor.identity,
          sourceEpoch:before.epoch,sourceWidth:before.articleWidth,sourceLineTop:before.anchor.lineTop};
      }
      const result = original.apply(this,arguments_);
      if (name === 'readerInsets') {topInset=Math.max(0,arguments_[0]);bottomInset=Math.max(0,arguments_[1]||0);panelInset=Math.max(0,arguments_[2]||0);}
      else state = {...state,...arguments_[0]};
      schedule(name+':after');
      return result;
    };
  }
  const originalHighlights=window.readerHighlights;
  window.readerHighlights=function(...arguments_){
    const result=originalHighlights.apply(this,arguments_);
    schedule('highlights:after');return result;
  };
  document.addEventListener('touchstart',()=>{watched=null;},{passive:true});
  document.addEventListener('wheel',()=>{watched=null;},{passive:true});
  // Retain every actual range transition; RAF coalescing must not hide a transient wrong selection.
  document.addEventListener('selectionchange',()=>snapshot('selectionchange'),{passive:true});
  for (const name of ['scroll','scrollend']) {
    document.addEventListener(name,()=>schedule(name),{passive:true});
  }
  // Element scroll does not bubble. Capture observes its actual native offset
  // without consuming the event or invoking any reader navigation method.
  document.addEventListener('scroll',event=>{
    if(event.target instanceof Element && event.target.matches('#content table'))schedule('table-scroll');
  },{capture:true,passive:true});
  window.addEventListener('resize',()=>schedule('resize'),{passive:true});
  window.visualViewport?.addEventListener('resize',()=>schedule('visual-resize'),{passive:true});
  window.visualViewport?.addEventListener('scroll',()=>schedule('visual-scroll'),{passive:true});
  document.fonts?.ready?.then(()=>schedule('fonts-ready'));
})();
