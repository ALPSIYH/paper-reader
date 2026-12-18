(function(){
  let parsed = null, timer = null, displayMode = 'all', sourceMD = '', sourceBlockCount = 0, viewKey = 'text';
  let detached = false, spokenIndex = null, manualUntil = 0, manualScrolling = false, programmatic = false, lastY = 0;
  let generationState = null, overviewGenerationState = null, accessibilitySerial = 0;
  const accessibilityNodes = new Map();
  let inset = {top:0,bottom:0,panel:0}, panel = false, finding = false, active = true;
  let textHighlights = [], accessibilityPending = false, lastAccessibility = "", resizeObserver = null, mutationObserver = null;
  let visualAnchor = null, layoutWidth = contentLayoutWidth(), layoutRevision = 0, layoutPending = null;
  let lastSelectionKey = '';
  function contentLayoutWidth(){
    // WebKit can reflow text and emit scroll before innerWidth/resize catch up.
    // Read the actual article box, respecting max-width, so this intermediate
    // event cannot replace the previous visible character with a new one.
    return document.getElementById('content')?.getBoundingClientRect().width || window.innerWidth;
  }
  const shared = () => { if (!window.readerShared) throw new Error('缺少电脑版朗读规则资源'); return window.readerShared; };
  const options = (lang, rules) => ({document, lang, skipSections:rules?.skipSections || [], groupChars:shared().FAMILY_GROUP_CHARS.plus, rules:rules || shared().DEFAULT_RULES,
    assetUrl:src => 'paper-asset://asset/?path=' + encodeURIComponent(src)});
  // Keep section names identical to v2dev/ui/core.js: sectionLabel,
  // sectionTitle and headingDisplay. Bilingual headings can put either language first.
  const SEC_NUM = /^(?:§\s*)?((?:\d+|[A-Z])(?:\.\d+)*)\.?(?=\s|$)/;
  function sectionLabel(text){
    const t = String(text || '').replace(/\s+/g, ' ').trim();
    const first = t.split('｜')[0].trim() || t;
    const m = first.match(SEC_NUM);
    return m && /\d/.test(m[1]) ? '§' + m[1] : first.slice(0, 40);
  }
  function sectionTitle(text){
    const t = String(text || '').replace(/\s+/g, ' ').trim();
    const first = t.split('｜')[0].trim() || t;
    const m = first.match(SEC_NUM);
    return m && /\d/.test(m[1]) ? `§${m[1]} ${first.slice(m[0].length).trim()}`.trim() : first;
  }
  function headingDisplay(hd, lang){
    const parts = String((hd && hd.text) || '').split(/\s*[｜|]\s*/).map(x => x.trim()).filter(Boolean);
    const cjk = x => /[\u3400-\u9fff]/.test(x);
    const pick = parts.length === 2 && lang === 'zh' ? parts.find(cjk) : parts.length === 2 && lang === 'en' ? parts.find(x => !cjk(x)) : null;
    const num = ((hd && hd.label) || '').match(/^§[\d.]*\d/) || [];
    return [num[0], pick || (hd && (hd.label || hd.title)) || ''].filter(Boolean).join(' ').trim();
  }
  const model = (res, md) => {
    const blocks = mdBlocks(md);
    return {sentences:res.sentences.map(s=>({text:s.text, block:s.b ?? 0, kind:blocks[s.b]?.kind || 'p'})),
      groups:res.groups.map(g=>({text:g.text,indices:g.idx})),
      headings:res.headings.filter(h=>!h.skip && !h.refs).map(h=>({
        title:headingDisplay({text:h.text,label:sectionLabel(h.text),title:sectionTitle(h.text)},res.lang),
        index:res.locate(h.b),level:h.level
      })).filter(h=>h.index>=0),
      bilingual:res.bilingual, language:res.lang};
  };
  window.readerModel = (md,lang,rules) => model(parse(md,options(lang,rules)),md);
  window.readerPreview = (lang,rules,index) => {
    const next=parse(sourceMD,options(lang,rules)), old=parsed.sentences[index];
    let at=0;
    if(old){
      const hits=next.sentences.filter(s=>s.raw===old.raw);
      const same=next.sentences.find(s=>s.b===old.b && s.lang===old.lang);
      const pair=next.pairOf(old.b), paired=next.sentences.find(s=>s.b===pair);
      at=hits.length ? hits.reduce((a,b)=>Math.abs(b.b-old.b)<Math.abs(a.b-old.b)?b:a).i : (same || paired || next.sentences.find(s=>s.b===old.b))?.i ?? next.locate(old.b);
    }
    return {model:model(next,sourceMD),index:Math.max(0,at)};
  };
  const post = payload => window.webkit?.messageHandlers?.reader?.postMessage({view:viewKey,...payload});
  const safeLink = value => !/^\s*(?:javascript|data|vbscript):/i.test(value || '');
  const visible = element => element && !element.closest('[data-display-hidden="true"],[hidden]');
  const contentBlocks = () => [...document.querySelectorAll('#content [data-b]')].filter(visible);
  function textNodes(element){
    const nodes=[],walker=document.createTreeWalker(element,NodeFilter.SHOW_TEXT);let node;
    while((node=walker.nextNode()))nodes.push(node);
    return nodes;
  }
  function characterRect(element,character){
    for(const node of textNodes(element)){
      if(character>=node.length){character-=node.length;continue}
      const range=document.createRange();range.setStart(node,character);range.setEnd(node,character+1);
      return [...(range.getClientRects?.()||[])].find(r=>r.width>0&&r.height>0)||null;
    }
    return null;
  }
  function captureVisualAnchor(){
    for(const element of contentBlocks()){
      const bounds=element.getBoundingClientRect();
      if(bounds.bottom<=inset.top+1 || bounds.top>=window.innerHeight)continue;
      let offset=0;
      for(const node of textNodes(element)){
        const start=offset;offset+=node.length;
        if(!node.length || !visible(node.parentElement) || node.parentElement.closest('.display-hidden'))continue;
        const rectAt=index=>{
          const range=document.createRange();range.setStart(node,index);range.setEnd(node,index+1);
          return [...(range.getClientRects?.()||[])].find(r=>r.width>0&&r.height>0)||null;
        };
        const end=rectAt(node.length-1);if(!end || end.bottom<=inset.top+1)continue;
        let low=0,high=node.length-1;
        while(low<high){const mid=Math.floor((low+high)/2),r=rectAt(mid);
          if(!r || r.bottom<=inset.top+1)low=mid+1;else high=mid}
        const rect=rectAt(low);
        if(rect && rect.top<window.innerHeight)return {element,character:start+low,lineTop:rect.top};
      }
      // Images/empty blocks still retain their own visual position.
      return {element,character:null,lineTop:bounds.top};
    }
    return null;
  }
  function rememberVisualAnchor(){
    if(layoutPending || contentLayoutWidth()!==layoutWidth)return;
    if(visualAnchor?.element.isConnected){
      const rect=visualAnchor.character==null ? visualAnchor.element.getBoundingClientRect() :
        characterRect(visualAnchor.element,visualAnchor.character);
      // Reflow can put an earlier character on the same visible line. Keep
      // the original character while it still occupies the saved lineTop;
      // recapturing that earlier line start would drift on the return resize.
      // Real manual input/navigation clears this anchor before taking over.
      if(rect && Math.abs(rect.top-visualAnchor.lineTop)<=0.5)return;
    }
    visualAnchor=captureVisualAnchor();
  }
  function cancelLayoutRecovery(){
    layoutRevision++;layoutPending=null;layoutWidth=contentLayoutWidth();visualAnchor=null;programmatic=false;
  }
  function recoverWidthChange(){
    if(contentLayoutWidth()===layoutWidth)return;
    layoutWidth=contentLayoutWidth();
    if(manualScrolling){cancelLayoutRecovery();return}
    if(layoutPending)return;
    recoverVisualAnchor(visualAnchor);
  }
  function recoverVisualAnchor(anchor,waitForFonts=false){
    if(manualScrolling){cancelLayoutRecovery();return}
    if(!anchor?.element.isConnected)return;
    layoutWidth=contentLayoutWidth();visualAnchor=anchor;
    const revision=++layoutRevision;
    layoutPending={anchor,signature:'',quiet:0};programmatic=true;
    const frame=()=>{
      if(revision!==layoutRevision || !layoutPending)return;
      if(manualScrolling || !anchor.element.isConnected){cancelLayoutRecovery();return}
      const rect=anchor.character==null ? anchor.element.getBoundingClientRect() : characterRect(anchor.element,anchor.character);
      if(!rect){cancelLayoutRecovery();return}
      const delta=rect.top-anchor.lineTop, beforeY=window.scrollY;
      if(Math.abs(delta)>0.5)window.scrollBy(0,delta);
      if(waitForFonts && document.fonts?.status==='loading'){
        // Font metrics can change after the first layout (font-display:swap).
        // Wait for the real font set, retaining this exact character/revision;
        // a new gesture, selection, navigation or typography change cancels it.
        layoutPending.quiet=0;
        document.fonts.ready.then(()=>{
          if(revision===layoutRevision && layoutPending)requestAnimationFrame(frame);
        },()=>{if(revision===layoutRevision && layoutPending)cancelLayoutRecovery()});
        return;
      }
      const clamped=Math.abs(delta)>0.5 && Math.abs(window.scrollY-beforeY)<0.1;
      const signature=[contentLayoutWidth(),window.innerHeight,window.scrollY,
        document.documentElement.scrollHeight].join('|');
      layoutPending.quiet=signature===layoutPending.signature && (Math.abs(delta)<=0.5 || clamped) ? layoutPending.quiet+1 : 0;
      layoutPending.signature=signature;
      // Follow actual layout/scroll changes, including WebKit's own viewport
      // adjustment. Six unchanged paint frames end this transaction; there is
      // no delayed scrollTo that can outlive a new gesture or navigation.
      if(layoutPending.quiet<6){requestAnimationFrame(frame);return}
      layoutPending=null;programmatic=false;postViewport(false);rememberVisualAnchor();
    };
    requestAnimationFrame(frame);
  }
  const targetFor = block => {
    const content = document.getElementById('content');
    const requested = content?.querySelector('[data-b="'+Number(block)+'"]');
    if (visible(requested)) return requested;
    if (requested) {
      const paired = parsed?.pairOf(Number(block));
      const other = paired == null ? null : content.querySelector('[data-b="'+paired+'"]');
      if (visible(other)) return other;
      return contentBlocks().find(element => Number(element.dataset.b) >= Number(block)) || contentBlocks().at(-1);
    }
    return contentBlocks()[0];
  };
  window.readerVisibleBlock = () => {
    const blocks = contentBlocks();
    let block = Number(blocks[0]?.dataset.b) || 0;
    for (const element of blocks) {
      if (element.getBoundingClientRect().top > inset.top + 28) break;
      block = Number(element.dataset.b) || 0;
    }
    return block;
  };
  const applyDisplay = mode => {
    displayMode = ['all','zh','en'].includes(mode) ? mode : 'all';
    const content = document.getElementById('content');
    content.dataset.displayLanguage = displayMode;
    // Reuse the desktop parser's sentence language and paired-block model. Display
    // filtering is independent of the parser's spoken-language skip decisions.
    content.querySelectorAll('.s').forEach(element => {
      const language = langOf(element.textContent);
      element.classList.toggle('display-hidden', displayMode !== 'all' && language !== 'any' && language !== displayMode);
    });
    content.querySelectorAll('p,li,blockquote,h1,h2,h3,h4,h5,h6').forEach(element => {
      const sentences = [...element.querySelectorAll('.s')];
      const hidden = sentences.length > 0 && sentences.every(sentence => sentence.classList.contains('display-hidden')) && !element.querySelector('img,table');
      if (hidden) element.dataset.displayHidden = 'true'; else delete element.dataset.displayHidden;
      element.querySelectorAll(':scope > .sep,:scope > .bisep').forEach(separator => separator.classList.toggle('display-hidden', displayMode !== 'all'));
    });
    let note = document.getElementById('display-note');
    if (!note) { note = document.createElement('p'); note.id = 'display-note'; content.before(note); }
    const hasText = [...content.querySelectorAll('.s')].some(sentence => !sentence.classList.contains('display-hidden') && visible(sentence));
    note.hidden = displayMode === 'all' || hasText;
    note.textContent = displayMode === 'en' ? '当前稿没有可显示的英文段落，可切换为中英对照。' : '当前稿没有可显示的中文段落，可切换为中英对照。';
  };
  const visibleHeadings = () => parsed.headings.filter(h=>visible(document.querySelector('#content [data-b="'+h.b+'"]'))).map(h=>{
      const element=document.querySelector('#content [data-b="'+h.b+'"]');
      const title=displayMode==='all' ? h.text : [...element.querySelectorAll('.s:not(.display-hidden)')].map(s=>s.textContent).join(' ');
      return {title:title||h.text,block:h.b??0,level:h.level};
    });
  const postParsed = () => post({type:'parsed',model:model(parsed,sourceMD),segments:parsed.groups.map(g=>g.text),blocks:parsed.groups.map(g=>g.b??0),
    headings:visibleHeadings()});
  window.readerDisplay = mode => {
    if (!parsed || mode === displayMode) return;
    const location = window.readerLocation();
    applyDisplay(mode); post({type:'headings',headings:visibleHeadings()}); window.readerRestore(location);scheduleAccessibility();
    if (spokenIndex != null) window.readerHighlight(spokenIndex,!detached,false);
  };
  function annotatePages(md){
    // Desktop Draft.parse carries <!-- p:N --> forward to following blocks.
    // Use the shared block tokenizer for a separate page map; never change its
    // speech input, block indices, or synchronized parser copy.
    const prefix='\uE000READER_PAGE_BOUNDARY_',pages=[];
    const instrumented=md.replace(/^[ \t]*<!--\s*(?:p|page):\s*(\d+)\s*-->[ \t]*$/gm,(_,page)=>{
      pages.push(Number(page));return '\n\n'+prefix+(pages.length-1)+'\uE001\n\n';
    });
    if(!pages.length)return;
    const entries=mdBlocks(instrumented),mapping=[];let page=null,first=false;
    for(const entry of entries){
      if(entry.text.startsWith(prefix)&&entry.text.endsWith('\uE001')){
        const next=pages[Number(entry.text.slice(prefix.length,-1))];first=next!==page;page=next;continue;
      }
      mapping.push({page,first});first=false;
    }
    if(mapping.length!==mdBlocks(md).length)return;
    for(const [block,item] of mapping.entries()){
      if(!item.page)continue;
      const element=document.querySelector('#content [data-b="'+block+'"]');if(!element)continue;
      element.dataset.page=String(item.page);
      if(item.first){const label=document.createElement('a');label.className='reader-page';
        label.href='#page='+item.page;label.textContent='p. '+item.page;
        label.setAttribute('aria-label','跳到 PDF 第 '+item.page+' 页');element.before(label)}
    }
  }
  window.readerRender = function(md, lang, size, block, display = 'all', rules = null){
    try {
      cancelLayoutRecovery();
      window.getSelection()?.removeAllRanges();
      cancelTranslationSelection();
      sourceMD=md; sourceBlockCount=mdBlocks(md).length; parsed = parse(md, options(lang,rules));
      // Render only the parser's output; strip event attributes and non-document links.
      const root = parsed.root;
      root.querySelectorAll('script,iframe,object,embed,form').forEach(x=>x.remove());
      root.querySelectorAll('*').forEach(el=>{
        [...el.attributes].forEach(a=>{if(/^on/i.test(a.name))el.removeAttribute(a.name)});
        if(el.hasAttribute('href')&&!safeLink(el.getAttribute('href')))el.removeAttribute('href');
      });
      const content=document.getElementById('content');content.replaceChildren(...root.childNodes);
      content.querySelectorAll('p,li,blockquote,h1,h2,h3,h4,h5,h6,h1 .s,h2 .s,h3 .s,h4 .s,h5 .s,h6 .s').forEach(el=>{
        const han=(el.textContent.match(/[\u3400-\u9fff]/gu)||[]).length;
        const letters=(el.textContent.match(/\p{L}/gu)||[]).length;
        const chinese = han>0 && han>=letters*0.3;
        el.classList.add(chinese?'reader-cjk':'reader-latin');
        el.lang = chinese ? 'zh-Hans' : 'en';
        if (/^H[1-6]$/.test(el.tagName)) { el.setAttribute('role','heading'); el.setAttribute('aria-level',el.tagName.slice(1)); }
      });
      content.querySelectorAll('sup.fn').forEach(sup=>{
        if(sup.closest('.footnote'))return;
        sup.setAttribute('role','button');sup.setAttribute('tabindex','0');
        sup.setAttribute('aria-label','注释 '+sup.textContent.replace(/[\[\]]/g,''));
      });
      document.getElementById('status').hidden=true;
      document.body.style.fontSize=Math.max(1,size)+'px';
      content.querySelectorAll('img').forEach(img=>img.addEventListener('error',()=>{
        if(img.classList.contains('failed'))return;
        img.classList.add('failed');img.alt=img.alt||'图片尚未下载';
        const note=document.createElement('p');note.className='image-note';
        note.textContent='这张图片尚未准备好，可切换到 PDF 查看原图，或联网后重新打开文献。';img.after(note);
      }));
      annotatePages(md);applyDisplay(display); postParsed();observeContentLayout();
      requestAnimationFrame(()=>{ window.readerGo(block||0,false); postAccessibility(); post({type:'ready'}); });
    }catch(e){document.getElementById('status').textContent='无法显示阅读稿：'+e.message;post({type:'error',text:e.message})}
  };
  window.readerReload=(md,lang=parsed?.lang||'all',size=parseFloat(document.body.style.fontSize)||17,
      display=displayMode,rules=parsed?.rules||null)=>{
    const location=window.readerLocation();
    window.readerRender(md,lang,size,0,display,rules);
    requestAnimationFrame(()=>{window.readerRestore(location);postAccessibility()});
  };
  const selected = () => !!window.getSelection()?.toString().trim();
  const reducedMotion = () => window.matchMedia?.('(prefers-reduced-motion: reduce)').matches || false;
  const setDetached = value => {
    if(detached === value)return;
    detached=value;post({type:'follow',detached});
  };
  const rectVisible = element => {
    const r=element?.getBoundingClientRect();
    const bottom=window.innerHeight-inset.bottom-inset.panel;
    return bottom>inset.top && !!r && r.bottom>inset.top && r.top<bottom;
  };
  const spokenTarget = () => {
    const sentence=parsed?.sentences[spokenIndex];
    if(!sentence)return null;
    const actual=document.querySelector('#content .s[data-i="'+spokenIndex+'"]');
    return visible(actual) && !actual?.classList.contains('display-hidden') ? actual : targetFor(sentence.b);
  };
  function postViewport(manual=false,settled=true,knownDirection=null){
    rememberVisualAnchor();
    if(!active)return;
    const position=window.readerLocation(), y=window.scrollY||0;
    const direction=knownDirection ?? (y===lastY?0:y>lastY?1:-1);lastY=y;
    const narrationVisible=spokenIndex!=null&&rectVisible(spokenTarget());
    post({type:'viewport',...position,y,direction,manual,settled,atTop:y<=1,
      progress:viewKey==='text'&&sourceBlockCount?Math.min(1,Math.max(0,position.block/sourceBlockCount)):null,
      atBottom:y+window.innerHeight>=document.documentElement.scrollHeight-2,
      selection:selected(),panel,finding,narrationVisible});
    if(manual && spokenIndex!=null && !narrationVisible)setDetached(true);
    return position;
  }
  function settleScroll(manual,direction=null){
    scrollSignature=null;
    const position=postViewport(manual,true,direction);
    if(position)post({type:'position',...position,manual,reportedByViewport:true});
  }
  function scheduleAccessibility(){
    if(accessibilityPending)return;
    accessibilityPending=true;
    requestAnimationFrame(()=>{accessibilityPending=false;postAccessibility()});
  }
  function observeContentLayout(){
    const content=document.getElementById('content');
    resizeObserver?.disconnect();mutationObserver?.disconnect();
    if(window.ResizeObserver){resizeObserver=new ResizeObserver(scheduleAccessibility);resizeObserver.observe(content)}
    if(window.MutationObserver){mutationObserver=new MutationObserver(scheduleAccessibility);
      mutationObserver.observe(content,{childList:true,subtree:true,characterData:true})}
    document.fonts?.ready?.then(scheduleAccessibility);
  }
  function postAccessibility(){
    const selectors=['[data-b]','.reader-bibliography:not(hr)','button','a','sup.fn[role="button"]',
      'img','[role="status"]','progress','.overview-missing','#reader-translation p'];
    const elements=[...document.querySelectorAll(selectors.map(s=>'#content '+s).join(','))].filter(visible);
    accessibilityNodes.clear();
    const paragraphs=elements.map(el=>{
      if(!el.dataset.readerAx)el.dataset.readerAx='reader-ax-'+(++accessibilitySerial);
      const id=el.dataset.readerAx;accessibilityNodes.set(id,el);
      const role=el.tagName==='A'?'link':el.matches('button,sup.fn[role="button"]')?'button':
        el.tagName==='IMG'?'image':el.tagName==='PROGRESS'?'progress':'text';
      const r=el.getBoundingClientRect();
      return {id,block:Number(el.closest('[data-b]')?.dataset.b??-1),
        text:el.getAttribute('aria-label')||el.innerText||el.textContent||el.alt||'图片',
        role,action:['link','button','image'].includes(role)?'activate':null,
        value:role==='progress'?Math.round(el.value/el.max*100)+'%':null,
        language:el.lang||el.closest('[lang]')?.lang||'zh-Hans',heading:/^H[1-6]$/.test(el.tagName),
        x:r.x??r.left??0,y:(r.y??r.top??0)+(window.scrollY||0),width:r.width,height:r.height};
    }).filter(p=>p.text.trim());
    const serialized=JSON.stringify(paragraphs);
    if(serialized===lastAccessibility)return;
    lastAccessibility=serialized;post({type:'accessibility',paragraphs});
  }
  window.readerAccessibilityActivate=id=>{
    const element=accessibilityNodes.get(id);if(!element || !visible(element))return false;
    element.click();return true;
  };
  window.readerLocation=()=>{
    const block=window.readerVisibleBlock(), target=targetFor(block);
    return {block,offset:target ? inset.top-target.getBoundingClientRect().top : 0};
  };
  const scrollTarget=(target,offset=0,follow=false)=>{
    cancelLayoutRecovery();
    programmatic=true;manualUntil=0;
    if(target)target.scrollIntoView({block:follow?'center':'start',behavior:follow&&!reducedMotion()?'smooth':'instant'});
    else window.scrollTo(0,0);
    if(!follow && target)window.scrollBy?.(0,target.getBoundingClientRect().top-inset.top+offset);
    requestAnimationFrame(()=>{if(!follow)programmatic=false;postViewport(false)});
  };
  window.readerRestore=location=>scrollTarget(targetFor(location.block),Number(location.offset)||0);
  window.readerGo = (block,detach=true) => {
    const target=targetFor(block);clearTimeout(timer);
    if(detach && spokenIndex!=null)setDetached(true);
    scrollTarget(target);
    post({type:'restoreChrome'});
    post({type:'position',block:target ? Number(target.dataset.b)||0 : 0,offset:0,manual:false,navigation:detach});
  };
  window.readerInsets=(top,bottom,panelHeight)=>{
    const next={top:Math.max(0,top),bottom:Math.max(0,bottom),panel:Math.max(0,panelHeight)};
    const changed=next.top!==inset.top || next.bottom!==inset.bottom || next.panel!==inset.panel;
    inset=next;
    document.documentElement.style.scrollPaddingTop=(inset.top+12)+'px';
    document.documentElement.style.scrollPaddingBottom=(inset.bottom+inset.panel+12)+'px';
    document.body.style.paddingBottom=(inset.bottom+inset.panel)+'px';scheduleAccessibility();
    if(changed){postViewport(false);if(spokenIndex!=null)followSpokenTarget(spokenTarget())}
  };
  window.readerState=state=>{
    if('view' in state)viewKey=state.view;
    if('panel' in state)panel=state.panel;
    if('finding' in state){finding=state.finding;if(finding)setDetached(true)}
    if('active' in state){
      active=state.active;
      if(!active){
        cancelTranslationSelection();
        manualScrolling=false;manualUntil=0;
        window.getSelection()?.removeAllRanges();
      }
    }
    if('detached' in state)setDetached(state.detached);
    postViewport(false);
  };
  window.readerReturnToNarration=()=>{
    setDetached(false);if(spokenIndex!=null)window.readerHighlight(spokenIndex,true,true);
  };
  function followSpokenTarget(target){
    const top=inset.top+12,bottom=window.innerHeight-inset.bottom-inset.panel-12;
    if(!active || detached || selected() || finding || bottom<=top)return;
    const rect=target?.getBoundingClientRect();
    if(rect && (rect.width||rect.height) && (rect.top<top || rect.bottom>bottom))scrollTarget(target,0,true);
  }
  window.readerHighlight = (index, follow = true, reveal = false) => {
    document.querySelectorAll('.speaking,.cur,.narrated-block').forEach(x=>x.classList.remove('speaking','cur','narrated-block'));
    spokenIndex=index>=0?index:null;
    if(index<0){setDetached(false);postViewport(false);return}
    const sentence=parsed?.sentences[index];if(!sentence)return;
    const actual=document.querySelector('#content .s[data-i="'+index+'"]');
    const shown=actual && visible(actual) && !actual.classList.contains('display-hidden');
    if(shown)actual.classList.add('speaking','cur');
    const target=shown?actual:targetFor(sentence.b);
    target?.closest('[data-b]')?.classList.add('narrated-block');
    if(window.readerAuditEnabled && target)requestAnimationFrame(()=>{
      // Report only a highlight that survived to this rendering frame, not an estimated audio boundary.
      if(window.readerAuditEnabled && spokenIndex===index &&
        (actual?.classList.contains('cur') || target.closest('[data-b]')?.classList.contains('narrated-block')))
        post({type:'auditHighlight',index,epoch:performance.timeOrigin+performance.now()});
    });
    if(reveal)setDetached(false);
    postViewport(false);
    if(follow)followSpokenTarget(target);
  };
  window.readerMetadata=metadata=>{
    document.querySelectorAll('.reader-bibliography').forEach(el=>el.remove());
    const title=document.querySelector('#content h1');if(!title)return;
    if(metadata.journal){const journal=document.createElement('p');journal.className='reader-bibliography journal';
      journal.textContent=metadata.journal;title.before(journal)}
    const line=document.createElement('p');line.className='reader-bibliography authors';
    line.textContent=[metadata.authors,metadata.year].filter(Boolean).join(' · ');title.after(line);
    const rule=document.createElement('hr');rule.className='reader-bibliography';line.after(rule);scheduleAccessibility();
  };
  window.readerNumericNotice=count=>{
    document.getElementById('reader-numeric-notice')?.remove();if(!count)return;
    const button=document.createElement('button');button.id='reader-numeric-notice';button.className='numeric-notice';
    button.textContent=count+' 处数字与原文不符';button.addEventListener('click',()=>post({type:'action',kind:'reviewNumbers'}));
    const after=[...document.querySelectorAll('.reader-bibliography')].at(-1)||document.querySelector('#content h1');
    if(after)after.after(button);else document.getElementById('content').prepend(button);
  };
  window.readerRegeneration=label=>{
    document.getElementById('reader-regeneration')?.remove();if(!label)return;
    const button=document.createElement('button');button.id='reader-regeneration';button.className='reader-regeneration';
    button.hidden=!!(generationState?.running || generationState?.error);
    button.textContent=label;button.addEventListener('click',()=>post({type:'action',kind:'regenerate'}));
    document.getElementById('content').append(button);
  };
  window.readerGeneration=state=>{
    const overview=state.view==='overview';
    if(overview)overviewGenerationState=state;else generationState=state;
    const id=overview?'reader-overview-generation-state':'reader-generation-state';
    document.getElementById(id)?.remove();
    const pending=!!state.running || !!state.error;
    const entry=overview?document.querySelector('#reader-overview-action button'):document.getElementById('reader-regeneration');
    entry?.toggleAttribute('hidden',pending);
    if(!pending){scheduleAccessibility();return}
    const container=document.createElement('aside');container.id=id;container.className='reader-generation-state';
    const status=document.createElement('p');status.setAttribute('role','status');status.setAttribute('aria-live','polite');
    status.textContent=state.error || state.stage || (overview?'正在生成概览…':'正在生成…');container.append(status);
    if(state.running){const progress=document.createElement('progress');progress.max=1;
      progress.value=Math.max(0,Math.min(1,Number(state.progress)||0));progress.setAttribute('aria-label','生成进度');
      container.append(progress)}
    const button=document.createElement('button');button.className='reader-regeneration';
    button.textContent=state.running?'取消':'重试';
    button.addEventListener('click',()=>post({type:'action',kind:state.running?'cancelGeneration':'retryGeneration',view:state.view}));
    container.append(button);
    const anchor=overview?document.getElementById('reader-overview-action'):null;
    if(anchor)anchor.after(container);else document.getElementById('content').append(container);
    scheduleAccessibility();
  };
  window.readerOverview=available=>{
    document.getElementById('reader-overview-action')?.remove();
    const container=document.createElement('div');container.id='reader-overview-action';
    const button=document.createElement('button');button.className='reader-regeneration';
    button.hidden=!!(overviewGenerationState?.running || overviewGenerationState?.error);
    button.textContent=available?'重新生成概览…':'生成概览…';
    button.addEventListener('click',()=>post({type:'action',kind:available?'regenerateOverview':'generateOverview'}));
    if(!available){const explanation=document.createElement('p');explanation.className='overview-missing';
      explanation.textContent='没有概览';container.append(explanation)}
    container.append(button);
    if(available)document.getElementById('content').append(container);
    else {
      const title=document.querySelector('#content h1');
      const metadata=[...document.querySelectorAll('.reader-bibliography')].at(-1);
      if(metadata||title)(metadata||title).after(container);else document.getElementById('content').prepend(container);
    }
    if(overviewGenerationState)window.readerGeneration(overviewGenerationState);
    scheduleAccessibility();
  };
  function changeTypography(change){
    rememberVisualAnchor();
    const anchor=layoutPending?.anchor || visualAnchor;
    change();recoverVisualAnchor(anchor,true);postAccessibility();
  }
  window.readerSize = size => {
    const value=Math.max(1,size)+'px';if(document.body.style.fontSize===value)return;
    changeTypography(()=>{document.body.style.fontSize=value});
    if(spokenIndex!=null)window.readerHighlight(spokenIndex,false);
  };
  window.readerFont = css => {
    let style=document.getElementById('reader-font-choice');
    if(!style){style=document.createElement('style');style.id='reader-font-choice';document.head.append(style)}
    if(style.textContent===css)return;
    changeTypography(()=>{style.textContent=css});
  };
  const pageFor=element=>{
    if(element?.dataset.page)return Number(element.dataset.page)-1;
    const link=element?.querySelector('a[href*="#page="]');
    const match=link?.getAttribute('href')?.match(/#page=(\d+)/);
    return match?Number(match[1])-1:null;
  };
  window.readerParagraph=block=>{
    const element=document.querySelector('#content [data-b="'+Number(block)+'"]');if(!element)return null;
    const pair=parsed?.pairOf(Number(block)), paired=pair==null?null:document.querySelector('#content [data-b="'+pair+'"]');
    return {block:Number(block),text:element.textContent,language:langOf(element.textContent),
      pairedBlock:pair??null,pairedText:paired?.textContent??null,page:pageFor(element)};
  };
  window.readerSelection=()=>{
    const selection=window.getSelection();if(!selection || !selection.rangeCount || !selection.toString().trim())return null;
    const range=selection.getRangeAt(0), node=range.startContainer.nodeType===1?range.startContainer:range.startContainer.parentElement;
    const element=node?.closest('[data-b]');if(!element)return null;
    const before=range.cloneRange();before.selectNodeContents(element);before.setEnd(range.startContainer,range.startOffset);
    const start=before.toString().length, sentence=node.closest('.s');
    let index=sentence?.hasAttribute('data-i')?Number(sentence.dataset.i):parsed?.locate(parsed?.pairOf(Number(element.dataset.b))??Number(element.dataset.b));
    if(index==null || index<0)index=parsed?.sentences.find(s=>s.b>=Number(element.dataset.b))?.i;
    return {block:Number(element.dataset.b),text:selection.toString(),start,end:start+selection.toString().length,
      sentence:index??null,page:pageFor(element)};
  };
  // Saving is stricter than quoting text to AI: preserve native selection reports,
  // but retain range-boundary evidence even after a system menu clears the range.
  const selectionEvidence=new Map();
  const selectionIdentity=s=>JSON.stringify([s.block,s.start,s.end,s.text]);
  function selectionBoundary(s){
    const native=window.getSelection();if(!native?.rangeCount)return null;
    const range=native.getRangeAt(0);
    const owner=n=>(n.nodeType===1?n:n.parentElement)?.closest('[data-b]');
    const a=owner(range.startContainer),b=owner(range.endContainer);
    return a&&b?a===b:null;
  }
  document.addEventListener('selectionchange',()=>{
    const s=window.readerSelection();if(!s)return;
    selectionEvidence.set(selectionIdentity(s),selectionBoundary(s));
    if(selectionEvidence.size>100)selectionEvidence.delete(selectionEvidence.keys().next().value);
  });
  // This token belongs only to the native range processed by one translation.
  // Freeze validation first in Swift; consume it before publishing the first card.
  let pendingTranslationSelection=null;
  const cancelTranslationSelection=()=>{pendingTranslationSelection=null};
  function matchesTranslationSelection(value){
    const native=window.getSelection(), current=window.readerSelection();
    if(!value || !active || viewKey!=='text' || native?.rangeCount!==1 || !current)return false;
    const range=native.getRangeAt(0);
    return range===value.range && range.startContainer.isConnected && range.endContainer.isConnected &&
      range.startContainer===value.startNode && range.startOffset===value.startOffset &&
      range.endContainer===value.endNode && range.endOffset===value.endOffset &&
      selectionIdentity(current)===value.identity;
  }
  window.readerBeginTranslationSelection=(s,token)=>{
    cancelTranslationSelection();
    const native=window.getSelection(),current=window.readerSelection();
    if(typeof token!=='string' || !token || !s || !current || native?.rangeCount!==1 || !active || viewKey!=='text' ||
       selectionIdentity(current)!==selectionIdentity(s))return null;
    const range=native.getRangeAt(0);
    pendingTranslationSelection={token,range,identity:selectionIdentity(s),
      startNode:range.startContainer,startOffset:range.startOffset,
      endNode:range.endContainer,endOffset:range.endOffset};
    return token;
  };
  window.readerConsumeTranslationSelection=token=>{
    const value=pendingTranslationSelection;
    if(!value || value.token!==token)return false;
    cancelTranslationSelection();
    if(!matchesTranslationSelection(value))return false;
    window.getSelection().removeAllRanges();
    return true;
  };
  document.addEventListener('selectionchange',()=>{
    if(pendingTranslationSelection && !matchesTranslationSelection(pendingTranslationSelection))cancelTranslationSelection();
  });
  document.addEventListener('touchstart',cancelTranslationSelection,{passive:true});
  window.readerValidateSelection=(s,requireVisible=true)=>{
    const error='选区无法在当前可见段落中定位，请重新选择后保存';
    const fail=()=>({error});
    if(!s||!Number.isInteger(s.block)||s.block<0||!Number.isInteger(s.start)||!Number.isInteger(s.end))return fail();
    const element=document.querySelector('#content [data-b="'+s.block+'"]');
    if(!element||s.start<0||s.end<=s.start||s.end>element.textContent.length||element.textContent.slice(s.start,s.end)!==s.text)return fail();
    // A previously validated immutable capture is checked against the current
    // original text, not today's display filter or a different live selection.
    if(!requireVisible)return {anchor:{block:s.block,quote:s.text,start:s.start,end:s.end},paragraph:element.textContent};
    const current=window.readerSelection();
    if(current&&selectionIdentity(current)===selectionIdentity(s))selectionEvidence.set(selectionIdentity(s),selectionBoundary(s));
    if(selectionEvidence.get(selectionIdentity(s))===false)return fail();
    const visible=n=>{for(let el=n.nodeType===1?n:n.parentElement;el;el=el.parentElement){
      const style=window.getComputedStyle(el);
      if(el.hidden||el.dataset.displayHidden==='true'||el.classList.contains('display-hidden')||style.display==='none'||style.visibility==='hidden')return false;
      if(el.id==='content')break;
    }return true};
    if(!visible(element))return fail();
    const walker=document.createTreeWalker(element,NodeFilter.SHOW_TEXT);let n,offset=0;
    while((n=walker.nextNode())){const end=offset+n.textContent.length;
      if(end>s.start&&offset<s.end&&!visible(n)&&n.textContent.slice(Math.max(0,s.start-offset),s.end-offset).trim())return fail();offset=end;
    }
    return {anchor:{block:s.block,quote:s.text,start:s.start,end:s.end},paragraph:element.textContent};
  };
  window.readerSelectionAction=kind=>{
    if(viewKey!=='text')return;
    const selection=window.readerSelection();if(!selection)return;
    if(['highlight','removeHighlight','note'].includes(kind)&&window.readerValidateSelection(selection).error){post({type:'action',kind:'invalidSelection'});return}
    post({type:'action',kind,selection});
    if(kind==='speak'){window.getSelection()?.removeAllRanges();setDetached(false);post({type:'restoreChrome'})}
  };
  window.readerParagraphAction=(kind,block)=>{
    if(viewKey!=='text')return;
    const p=window.readerParagraph(block);if(!p)return;
    const sentence=parsed?.locate(block);
    post({type:'action',kind,selection:{block,text:p.text,start:0,end:p.text.length,sentence:sentence>=0?sentence:null,page:p.page}});
  };
  window.readerBlockForPage=page=>{
    const candidates=[...document.querySelectorAll('#content [data-page="'+(Number(page)+1)+'"]')];
    const first=candidates.find(el=>el.matches('p,li,blockquote')&&!el.classList.contains('footnote'))||candidates[0];
    return first?Number(first.dataset.b):null;
  };
  window.readerFindParagraph=text=>{
    const normalize=value=>String(value||'').replace(/\s+/gu,'').trim();
    const wanted=normalize(text);if(!wanted)return null;
    const matches=[...document.querySelectorAll('#content [data-b]')].filter(el=>normalize(el.textContent)===wanted);
    return matches.length===1?Number(matches[0].dataset.b):null;
  };
  // Port of desktop ui/ask.js buildAskText/captionsOf. Build from original
  // Markdown blocks, never nested DOM nodes or transient progress/translation UI.
  function askText(){
    const mdb=mdBlocks(sourceMD),out=[];let images=0,blocks=0;
    const heading=B=>/^h[1-6]$/.test(B.kind);
    const img=/^!\[([^\]]*)\]\(([^)\s]+)[^)]*\)\s*$/;
    const captions=(b,alt)=>{
      const a=parseAlt(alt);if(!a)return[];const near=[];
      for(const dir of [-1,1])for(let d=1;d<=2;d++){
        const E=mdb[b+dir*d];if(!E||heading(E))break;near.push({j:b+dir*d,d});
      }
      near.sort((x,y)=>x.d-y.d||x.j-y.j);
      return near.map(x=>mdb[x.j]).filter(E=>E.kind==='p'&&!E.img).map(E=>parseCaption(E.text))
        .filter(c=>c&&c.kind===a.kind&&c.num===a.num).map(c=>c.raw);
    };
    mdb.forEach((B,b)=>{
      if(heading(B)){const label=sectionLabel(B.text);out.push('['+(label.startsWith('§')?label:'§')+'] '+B.text);return}
      blocks++;
      if(B.img){images++;const alt=((B.text.match(img)||[])[1]||'').trim(),caps=captions(b,alt);
        out.push('[¶'+b+']［图片：'+(caps.length?caps.join(' ／ '):(alt||'没有说明'))+'；内容为图片，看不到］');return}
      out.push(B.kind==='table'||B.kind==='code'?'[¶'+b+']\n'+B.text:'[¶'+b+'] '+B.text);
    });
    return {text:out.join('\n'),blocks,images,mdb};
  }
  window.readerFullText=()=>askText().text;
  // Notes and ordinary Ask share the same visible, original-UTF16 capture.
  // The complete paragraph remains context; only the saved heading anchor is narrowed.
  function unselectedParagraphCapture(block,paragraph){
    let candidate=block>=0&&paragraph?{block,text:paragraph,start:0,end:paragraph.length}:null;
    let captureAnchor=null;
    const element=document.querySelector('#content [data-b="'+block+'"]');
    const heading=element?.matches('h1,h2,h3,h4,h5,h6')?element:null;
    if(heading?.querySelector(':scope > .sep')){
      const parts=[...heading.querySelectorAll(':scope > .s')];
      if(displayMode==='all')parts.sort((a,b)=>Number(langOf(b.textContent)==='zh')-Number(langOf(a.textContent)==='zh'));
      for(const part of parts){
        const before=document.createRange();before.selectNodeContents(heading);before.setEnd(part,0);
        const start=before.toString().length,text=part.textContent;
        const proposed={block,text,start,end:start+text.length},checked=window.readerValidateSelection(proposed);
        if(checked.error)continue;
        candidate=proposed;captureAnchor={...checked.anchor,captureValidated:true};break;
      }
    }
    return {captureAnchor,captured:candidate?window.readerValidateSelection(candidate):null};
  }
  window.readerNoteCapture=block=>{
    const paragraph=window.readerParagraph(block);
    if(!paragraph)return {error:'当前段落尚未载入'};
    return unselectedParagraphCapture(block,paragraph.text).captured||{error:'当前段落尚未载入'};
  };
  window.readerAskSnapshot=(selection,locationBlock,playback)=>{
    const source=askText(),selected=selection||window.readerSelection();
    const block=selected?.block??locationBlock??window.readerVisibleBlock();
    const B=source.mdb[block],paragraph=block<0?'':['table','code'].includes(B?.kind)?B.text:window.readerParagraph(block)?.text||B?.text||'';
    const section=block<0?null:source.mdb.slice(0,block+1).filter(B=>/^h[1-6]$/.test(B.kind)).at(-1);
    const progress=[];
    if(playback?.document){
      const doc=playback.document,heard=new Set(playback.heard||[]),weights=playback.weights||[];
      const h1=doc.headings.filter(h=>h.level===1);
      const cand=h1.length===1?doc.headings.filter(h=>h.level>1):doc.headings;
      const top=cand.length?Math.min(...cand.map(h=>h.level)):0;
      const sections=cand.length?cand.filter(h=>h.level===top):[{title:'全文',index:0}];
      sections.forEach((h,k)=>{
        const end=sections[k+1]?.index??doc.sentences.length;let total=0,listened=0;const flags=[];
        for(let i=h.index;i<end;i++){
          const weight=Number(weights[i])||0;if(weight<=0)continue;
          const done=heard.has(i);total+=weight;if(done)listened+=weight;flags.push(done);
        }
        if(!total)return;const percent=listened/total*100;let note=null;
        if(percent>0&&percent<100){const first=flags.indexOf(true),last=flags.lastIndexOf(true);
          if(flags.slice(first,last+1).includes(false))note='跳过中段';
          else if(first>0)note=last<flags.length-1?'只听了中段':'跳过开头';}
        progress.push({section:h.title,heardPercent:Math.round(percent*10)/10,note});
      });
    }
    const index=playback?.sentenceIndex,doc=playback?.document;
    const current=Number.isInteger(index)&&doc?.sentences[index]?doc.sentences[index]:null;
    // An explicit selection never falls back to an ordinary paragraph capture.
    const {captureAnchor,captured}=selected
      ?{captureAnchor:null,captured:window.readerValidateSelection(selected)}
      :unselectedParagraphCapture(block,paragraph);
    return {title:'',fullText:source.text,block,paragraph,selection:selected?.text??null,
      selectionStart:selected?.start??null,selectionEnd:selected?.end??null,
      captureAnchor,
      selectionValidationError:captured?.error??null,anchorCaptureValidated:captured? !captured.error:null,
      section:section?.text??null,blocks:source.blocks,images:source.images,progress,
      sentence:current?.text??null,sentenceNumber:current?index+1:null,sentenceTotal:current?doc.sentences.length:null};
  };
  window.readerPatchTranslation=(block,text)=>{
    const element=document.querySelector('#content [data-b="'+Number(block)+'"]');if(!element)return false;
    const location=window.readerLocation();element.textContent=text;window.readerRestore(location);postAccessibility();return true;
  };
  window.readerHighlights=highlights=>{
    textHighlights=highlights||[];
    // CSS Highlight API retains the parser's sentence nodes and text-selection offsets.
    if(!window.CSS?.highlights || !window.Highlight)return;
    const ranges=[];
    for(const mark of textHighlights){
      const el=document.querySelector('#content [data-b="'+mark.block+'"]');if(!el)continue;
      const walker=document.createTreeWalker(el,NodeFilter.SHOW_TEXT);let n,offset=0,start=null,end=null;
      while((n=walker.nextNode())){const next=offset+n.textContent.length;
        if(!start && mark.start>=offset && mark.start<next)start=[n,mark.start-offset];
        if(mark.end>offset && mark.end<=next){end=[n,mark.end-offset];break}offset=next;}
      if(start&&end){const r=document.createRange();r.setStart(...start);r.setEnd(...end);ranges.push(r)}
    }
    // Empty the registered ranges before replacing their highlight collection.
    CSS.highlights.get('reader-user')?.clear();
    CSS.highlights.set('reader-user',new Highlight(...ranges));
  };
  window.readerTranslation=(block,source,result,error,saved=false,pending=false)=>{
    document.getElementById('reader-translation')?.remove();const target=targetFor(block);if(!target)return;
    const card=document.createElement('aside');card.id='reader-translation';card.className='translation-card';
    const text=document.createElement('p');text.textContent=error||result||'正在翻译…';card.append(text);
    const actions=error?[['重试','retryTranslation'],['关闭','closeTranslation']]:[['存成笔记','saveTranslation'],['关闭','closeTranslation']];
    for(const [title,kind]of actions){const button=document.createElement('button');button.textContent=title;button.dataset.action=kind;
      if(kind==='saveTranslation'){button.disabled=!result||saved||pending;button.textContent=saved?'已存成笔记':'存成笔记'}
      button.addEventListener('click',()=>{if(kind==='saveTranslation')button.disabled=true;if(kind==='closeTranslation')card.remove();
        post({type:'action',kind,selection:{block,text:result||source,start:0,end:(result||source).length}})});card.append(button)}
    target.after(card);
  };
  window.readerTranslationSaveState=(saved,pending)=>{
    const button=document.querySelector('#reader-translation [data-action="saveTranslation"]');if(!button)return;
    button.textContent=saved?'已存成笔记':'存成笔记';button.disabled=!!(saved||pending);
  };
  window.readerManualScrolling=scrolling=>{
    if(scrolling)cancelLayoutRecovery();
    manualScrolling=!!scrolling;programmatic=false;
    if(!scrolling){clearTimeout(timer);settleScroll(true)}
  };
  window.readerMarkManual=()=>{cancelLayoutRecovery();manualUntil=Date.now()+1500;programmatic=false;setDetached(true)};
  window.addEventListener('resize',()=>{recoverWidthChange();scheduleAccessibility()});
  document.addEventListener('scrollend',()=>{if(!layoutPending)programmatic=false;postViewport(false)},{passive:true});
  document.addEventListener('contextmenu',event=>{
    if(viewKey!=='text')return;
    const media=event.target.closest('img,table');if(!media)return;
    event.preventDefault();const block=Number(media.closest('[data-b]')?.dataset.b)||0;
    const p=window.readerParagraph(block), index=parsed?.locate(block);
    post({type:'mediaContext',x:event.clientX,y:event.clientY,
      selection:{block,text:p?.text||'',start:0,end:p?.text.length||0,sentence:index>=0?index:null,page:p?.page??null}});
  });
  for(const event of ['touchmove','wheel'])document.addEventListener(event,()=>{
    cancelLayoutRecovery();
    manualUntil=Date.now()+500;programmatic=false;
    if(spokenIndex!=null && !rectVisible(spokenTarget()))setDetached(true);
  },{passive:true});
  document.addEventListener('touchstart',()=>{
    if(layoutPending){cancelLayoutRecovery();rememberVisualAnchor()}
  },{passive:true});
  document.addEventListener('selectionchange',()=>{
    const selection=window.readerSelection();
    const key=selection ? JSON.stringify([selection.block,selection.start,selection.end,selection.text]) : '';
    if(selection && key!==lastSelectionKey && layoutPending){cancelLayoutRecovery();rememberVisualAnchor()}
    lastSelectionKey=key;
    post({type:'selection',selection});if(selected())post({type:'restoreChrome'});
  });
  document.addEventListener('click',e=>{
    if(selected() && !e.target.closest('button,.translation-card')){
      e.preventDefault();window.getSelection()?.removeAllRanges();post({type:'selection',selection:null});return;
    }
    const footnote=e.target.closest('sup.fn');
    if(footnote && !footnote.closest('.footnote')){
      const id=footnote.textContent.trim();
      const note=[...document.querySelectorAll('.footnote')].find(p=>p.querySelector('sup.fn')?.textContent.trim()===id);
      if(note)post({type:'media',kind:'footnote',source:note.textContent.replace(id,'').trim(),title:'注释 '+id});
      return;
    }
    const link=e.target.closest('a');
    if(link){e.preventDefault();post({type:'link',url:link.getAttribute('href')||''});return}
    const media=e.target.closest('img,table');
    if(media){post({type:'media',kind:media.tagName==='IMG'?'image':'table',source:media.tagName==='IMG'?media.src:media.outerHTML,title:media.alt||''});return}
    if(e.detail<=1)post({type:'restoreChrome'});
  });
  // A message per scroll frame made the native reader redraw and save on
  // every frame. While moving, report only what the toolbar and the return
  // capsule react to; position and progress go out once the motion settles.
  let scrollSignature=null,scrollFrom=null,scrollDirection=0;
  document.addEventListener('scroll',()=>{
    const manual=!programmatic && (manualScrolling || Date.now()<manualUntil);
    const y=window.scrollY||0;
    if(scrollFrom!=null && y!==scrollFrom)scrollDirection=y>scrollFrom?1:-1;
    scrollFrom=y;
    const signature=[scrollDirection,y<=1,y+window.innerHeight>=document.documentElement.scrollHeight-2,manual,
      spokenIndex!=null&&rectVisible(spokenTarget())].join();
    if(signature!==scrollSignature){scrollSignature=signature;postViewport(manual,false,scrollDirection)}
    clearTimeout(timer);
    if(!manualScrolling)timer=setTimeout(()=>settleScroll(manual,scrollDirection),350);
  },{passive:true});
})();
