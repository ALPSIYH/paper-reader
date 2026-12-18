// reader-core.js — 文献阅读器的 Markdown 解析器（ES module；前端與測試共用，伺服器啟動時讀這裡的 PARSER_REV）
//
// parse(md, opts) 把一篇 Markdown 變成「畫面」與「朗讀稿」：
//   - 畫面：HTML（每一句是 <span class="s">，每個區塊帶 Markdown 原始區塊序號 data-b）；不朗讀的句子帶 .off 與略過原因。
//   - 朗讀的句子：依朗讀規則（括號與引用、網址與 DOI、圖片與表格、文首資訊、文末附屬資訊）與朗讀語言挑出來，各自帶區塊序號 b。
//   - 語音片段（groups）：一個段落一段，段落超過字數上限（groupChars，兩個家族都是 600）才在句子之間平均切開；regroup(chars) 用同一份句子重新分段。
// 規則：
//   1. 區塊與錨點：區塊的切法和 tts_server.py 的 md_blocks() 相同（mdBlocks()），段落、標題、清單每一項、整張表格、註腳定義、程式碼區塊各一個；
//      每個區塊、句子、語音片段都帶 b；圖表提示句歸在圖片（或表格）那個區塊。
//   2. 文末附屬資訊：標題（去掉章節編號、「Appendix A.」這類前綴；雙語標題「A｜B」任一半）符合參考文獻、致謝、資助、作者簡介、ORCID、
//      資料可得性、補充資料、利益衝突聲明、作者貢獻聲明、作者註……就開始略過，直到下一個不符合的同級或更高級標題。Notes（註記）照常朗讀。
//      中文標題也比得到（正規式不用 \b：JS 的 \b 只認 ASCII，見下方「\b 的用法」）。
//   3. 圖表提示句：圖片 alt 帶編號時，在前後相鄰 1–2 個區塊（不越過標題）找編號相同的圖說行，提示句只唸一次
//      （中英都讀／只讀中文用中文圖說，只讀英文用英文圖說），圖說行標「略過 · 已在提示句唸過」；Markdown 表格說「此處有表格：〈相鄰圖說〉。」或「此處有表格。」。
//      「圖片與表格：完全略過」（figMode=skip）：不產生提示句，配對到的圖說行也不唸，標「略過 · 圖表（完全略過）」。
//      公式圖片（alt 是 Equation／Formula／公式／方程式，不分大小寫，可帶編號，例「Equation 3」；PDF 匯入會把公式截成圖片）：照常顯示圖片，
//      不產生提示句、不朗讀（一篇方法論文可能有上百個公式，每個都唸「此處有圖」是噪音）。
//   4. 文字表格：PDF 轉出來的表格常拆成一格一段（「憤怒」「（W2）熱情」「性別（第一波） –.01 –.01…」），不是 Markdown 表格，模型唸不出來。
//      (a) 數字列：至少 3 個統計值（.15***、–.01、0.23、(1.02)、45%），扣掉數值後剩下的字很少（isDataRow）→ 略過「表格內容」；
//      (b) 圖說（表 N／Table N／圖 N…）後面緊接的區塊，只要是數字列、表註（*p < .05、注：、Note.）或短標籤（≤ 48 字、沒有句末標點），
//          至少 2 個就整串當成表格內容略過；遇到標題、正文、清單、圖片或下一個圖說就結束。圖說本身改成提示句「此處有表格：〈圖說〉。」
//          （已經被圖片／表格的提示句用掉的圖說不重複）。
//   5. 語音片段依句子語言分段：每句依 langOf 判定 zh／en（沒有字母和漢字的歸前一句），和目前片段的語言不同就開新片段，
//      所以一個片段不會混合中文句與英文句。
//   6. 中英對照與朗讀語言：非略過區塊中英文、中文各佔 25% 以上才是中英對照檔（detectBilingual）；朗讀語言只對中英對照檔有效，
//      其他文件一律用 all（實際使用的寫在回傳的 lang）。pairOf(b) 是切換朗讀語言時的成對段落。
//
// PARSER_REV：解析輸出（朗讀稿）改變就加一。前端登記朗讀稿時帶 rev；伺服器啟動時從這個檔讀 `export const PARSER_REV = N`，
// 作用中的朗讀稿版本含修訂號，所以解析器改版後各篇的朗讀稿由前端重新解析登記（開檔時，與背景登記）。
//
// 介面：parse(md, {rules, lang, groupChars, document, assetUrl, skipSections}) →
//   {rules, lang, langRequested, html, root, blocks, sentences, groups, gOf, headings, regroup, bilingual, bilingualStats, pairOf, enFirst, locate}
// 略過原因：每個沒有朗讀的 .s 帶 data-skip（介面文字，例「參考文獻」「已在提示句唸過」）與 data-skip-kind；
//   整個區塊被略過的（文首資訊、參考文獻、文末附屬資訊、圖說、文字表格）區塊本身也帶；行內的 .skip 帶 data-skip="引用"／"網址"。
// 需要 DOM（瀏覽器的 document，或 Node 端 happy-dom 的 window.document）。

const PARSER_REV = 6;
const FAMILY_GROUP_CHARS = Object.freeze({ plus:600, qwen3:600 });   // 段落超過這個字數才平均切開（和 tts_server.py 相同）
// 全域朗讀規則（和伺服器 RULE_KEYS 相同；朗讀語言是每篇的 lang，不在規則裡）
const DEFAULT_RULES = Object.freeze({ skipMode:'cite', skipUrls:true, figMode:'note', skipMeta:true, skipRefs:true });

function normalizeRules(rules = {}){
  const r = Object.assign({ langMode:'all' }, DEFAULT_RULES, rules || {});
  return { skipMode: r.skipMode, skipUrls: !!r.skipUrls, figNote: r.figMode !== 'skip', readTables: r.figMode === 'read',
           skipMeta: !!r.skipMeta, skipRefs: !!r.skipRefs, langMode: r.langMode, figMode: r.figMode };
}

/* ===== 共用常數 ===== */
const CJK = /[぀-ヿ㐀-鿿豈-﫿]/, CJKg = /[぀-ヿ㐀-鿿豈-﫿]/g;
const isEn = t => !CJK.test(t) && /[A-Za-z]/.test(t);
function langOf(t){ const cjk = (t.match(CJKg) || []).length, lat = (t.match(/[A-Za-z]/g) || []).length; if (!cjk && !lat) return 'any'; return cjk >= lat / 5 ? 'zh' : 'en'; }
// \b 的用法：JS 的 \b 只認 [A-Za-z0-9_]，「\b 緊鄰中文字（或含中文的群組）」永遠比對不到（兩側都不是 ASCII 字元時沒有字界），
//   所以含中文的正規式（REFS、BACK_RULES、CAPTION_RE、ALT_RE）一律不用 \b。以下幾個 \b 都緊鄰 ASCII 字元，中文前後照樣有字界：
//   CITE 的 (?:19|20)\d{2}[a-z]?\b（「2021年」的 1 與 年 之間有字界）、\bet al\b、\bibid\b；URLS 的 \b(?:doi:…)?10\.；
//   META_RE 的 Received\b、Accepted\b；isMeta 的 \biD\b；SPLIT 的 (?<!\b(?:et al|…)\.)、(?<!\b[A-Z]\.)（只針對英文縮寫）。
const CITE = /(?:19|20)\d{2}[a-z]?\b|\bet al\b|\bibid\b|op\.\s*cit|^\s*[\d\s,，;；–\-]+\s*$|^\s*(?:註|注|見|见|參見|参见|同上|cf\.|see\s)/i;
const PARENS = /（[^（）<]*）|\([^()<]*\)|［[^［］<]*］|\[[^\[\]<]*\]|【[^【】<]*】/g;
const URLS = /(?:https?:\/\/|www\.)[^\s<）)」』>]+|\b(?:doi:\s*)?10\.\d{4,9}\/[^\s<）)」』>]+/gi;
const LABEL = /^(中文|英文|譯文|译文|原文|中譯|中译|英譯|英译|翻譯|翻译|Chinese|English|Translation)[：:]?$/i;
const REFS = /^(references?|bibliography|works cited|參考文獻|参考文献|引用文獻|引用文献|參考書目|参考书目)(?=$|\s|[：:｜(（])/i;   // 結尾不用 \b（純中文「參考文獻」才比得到）
const BLOCKS = 'h1,h2,h3,h4,h5,h6,p,li,blockquote,td,th';
const META_RE = /^(?:\**)(?:中英(?:文)?(?:對照|对照)(?:閱讀|阅读)版|本次(?:修訂|修订)|(?:來源|来源)[：:]|(?:閱讀|阅读)注意|(?:數值|数值)表格原文|原文 ?PDF|(?:關鍵詞|关键词)[：:]|Keywords?[：:]|DOI[：:]|https?:\/\/\S+$|Copyright|©|Received\b|Accepted\b|Available online|Corresponding author|(?:通訊|通讯)作者|E-?mail|(?:電子郵件|电子邮件)|\*?\s*Corresponding|Citation[：:]|引用格式|(?:譯者|译者|翻譯|翻译)(?:說明|说明)|(?:版權|版权)|All rights reserved)/i;   // 繁簡都比（D39 起朗讀器產生的 md 是簡體）
const SPACED_CAPS = /^(?:[A-Z]\s){4,}[A-Z]/;
const AFFIL_RE = /^[a-z]\s.*(?:University|College|Institute|Department|School|大學|大学|學院|学院|研究所|系)/;
function isMeta(t){ t = t.trim(); return META_RE.test(t) || SPACED_CAPS.test(t) || AFFIL_RE.test(t) || (t.length < 160 && /\biD\b|∗/.test(t) && /[A-Z][a-z]+\s[A-Z][a-z]+/.test(t)); }
// 圖說行：表／圖／图／Table／Figure／Fig.（不分大小寫）＋編號，可以有行首粗體，
// 並要求編號後面是分隔（空白、標點或行尾），所以「圖3繪製了…」不算；英文標號後直接接小寫字（「Fig. 3 plots…」）也不算。
const CAPTION_RE = /^(?:\*\*|__|\*|_)?\s*(表|圖|图|Table|Figure|Fig\.?)\s*([0-9０-９]+(?:[.．][0-9０-９]+)*|[一二三四五六七八九十]+)(?:\*\*|__|\*|_)?(?=$|[\s.:：。．,，、;；\-–—|｜)）])/i;   // 編號可以是 4.2
const ALT_RE = /^(表|圖|图|Table|Figure|Fig\.?)\s*([0-9０-９]+(?:[.．][0-9０-９]+)*|[一二三四五六七八九十]+)/i;
const IMG_LINE = /^!\[([^\]]*)\]\(([^)\s]+)[^)]*\)\s*$/;
// 公式圖片的 alt：Equation／Formula／公式／方程式，可帶編號（3、2.1、（4）、(12a)）；後面接說明文字的（「Equation of state」）不算
const EQUATION_ALT = /^(?:equation|formula|公式|方程式)\s*(?:[（(]\s*)?(?:[0-9０-９]+(?:[.．][0-9０-９]+)*[a-z]?)?(?:\s*[)）])?$/i;
const isEquationAlt = alt => EQUATION_ALT.test(String(alt || '').trim());

/* ===== 文末附屬資訊 ===== */
// 比對前去掉的前綴：章節編號（7.、3.2.、IV.、A.、一、（一）、第一章）與附錄前綴（Appendix A.、Appendix A to D.、附錄A至D。）
const SEC_PREFIX = /^\s*(?:第\s*[一二三四五六七八九十百\d]+\s*[章節节部篇]\s*|[（(]?[一二三四五六七八九十]+[)）、.．]\s*|[IVXLC]+[.．]\s+|[A-Z][.．]\s+|\d+(?:[.．]\d+)*[.．)、]?\s+|\d+(?:[.．]\d+)+[.．]?|§\s*\d+(?:\.\d+)*\s*)/;
const APX_PREFIX = /^\s*(?:Appendix|Appendices|APPENDIX|APPENDICES|appendix|附錄|附录)\s*(?:(?:[A-Z]|\d{1,2}|[A-Z]\d{1,2})(?:\s*(?:to|and|&|至|到|及|與|与|和|、|,|，|-|–|—)\s*(?:[A-Z]|\d{1,2}|[A-Z]\d{1,2}))*(?=[\s.:：。．、]|$))?\s*[.:：。．、\-–—]?\s*/;
// [正規式, 介面原因, 種類]。英文是整個標題（去掉前綴後）符合，可帶 statement／information 這類尾詞；
// 參考文獻是「開頭符合」（REFS）。
const BACK_TAIL = '(?:\\s+(?:statement|statements|information|declaration|section|ids?))?\\s*[.:：。]?$';
const BACK_TAIL_ZH = '(?:聲明|声明|說明|说明)?\\s*[：:。]?$';
const BACK_RULES = [
  [new RegExp('^(?:acknowledge?ments?)' + BACK_TAIL, 'i'), '致謝', 'back'],
  [new RegExp('^(?:funding(?: sources?)?|financial support)' + BACK_TAIL, 'i'), '資助', 'back'],
  [new RegExp('^(?:author biograph(?:y|ies)|about the authors?|biographical notes?|notes on contributors)' + BACK_TAIL, 'i'), '作者簡介', 'back'],
  [new RegExp('^(?:orcid)' + BACK_TAIL, 'i'), 'ORCID', 'back'],
  [new RegExp('^(?:data availability)' + BACK_TAIL, 'i'), '資料可得性', 'back'],
  [new RegExp('^(?:supplementa(?:ry|l) (?:data|materials?|information))' + BACK_TAIL, 'i'), '補充資料', 'back'],
  [new RegExp('^(?:declarations? of (?:competing |conflicting )?interests?|(?:competing|conflicting) interests?|conflicts? of interests?)' + BACK_TAIL, 'i'), '利益衝突聲明', 'back'],
  [new RegExp('^(?:credit authorship contribution|author contributions?)' + BACK_TAIL, 'i'), '作者貢獻聲明', 'back'],
  [new RegExp('^(?:author\'?s?\'? notes?)' + BACK_TAIL, 'i'), '作者註', 'back'],
  [new RegExp('^(?:致謝|致谢|誌謝|志谢|謝辭|谢辞|謝誌|鳴謝|鸣谢)' + BACK_TAIL_ZH), '致謝', 'back'],
  [new RegExp('^(?:資助|资助|經費來源|经费来源|研究經費|研究经费)' + BACK_TAIL_ZH), '資助', 'back'],
  [new RegExp('^(?:作者簡介|作者简介|作者傳記|作者传记)' + BACK_TAIL_ZH), '作者簡介', 'back'],
  [new RegExp('^(?:ORCID\\s*識別碼|ORCID\\s*识别码)' + BACK_TAIL_ZH, 'i'), 'ORCID', 'back'],
  [new RegExp('^(?:資料可得性|数据可得性|數據可得性|資料可用性|数据可用性)' + BACK_TAIL_ZH), '資料可得性', 'back'],
  [new RegExp('^(?:補充資料|补充资料|補充材料|补充材料)' + BACK_TAIL_ZH), '補充資料', 'back'],
  [new RegExp('^(?:利益衝突|利益冲突)' + BACK_TAIL_ZH), '利益衝突聲明', 'back'],
  [new RegExp('^(?:(?:CRediT\\s*)?作者貢獻|(?:CRediT\\s*)?作者贡献)' + BACK_TAIL_ZH, 'i'), '作者貢獻聲明', 'back'],
  [new RegExp('^(?:作者註|作者注)' + BACK_TAIL_ZH), '作者註', 'back'],
];
function stripHeadingPrefix(t){
  let s = String(t || '').trim(), prev;
  do { prev = s; s = s.replace(SEC_PREFIX, '').replace(APX_PREFIX, '').trim(); } while (s && s !== prev);
  return s;
}
// 標題是否開始略過（文末附屬資訊）。回傳 {reason, kind} 或 null。
function backMatterOf(text){
  const halves = String(text || '').split('｜');
  for (const half of halves){
    const s = stripHeadingPrefix(half);
    if (!s) continue;
    if (REFS.test(s)) return { reason:'參考文獻', kind:'refs' };
    for (const [re, reason, kind] of BACK_RULES) if (re.test(s)) return { reason, kind };
  }
  return null;
}

/* ===== 圖說與圖表提示句 ===== */
const normNum = n => String(n).replace(/[０-９]/g, d => String.fromCharCode(d.charCodeAt(0) - 0xFF10 + 48)).replace(/．/g, '.');
const kindOf = w => /^(表|table)/i.test(w) ? 'table' : 'figure';
// 一行文字是不是圖說：回傳 {kind, num, lang, body, raw} 或 null。
function parseCaption(text){
  const t = String(text || '').trim();
  const m = t.match(CAPTION_RE);
  if (!m) return null;
  const rest = t.slice(m[0].length);
  if (/^[A-Za-z]/.test(m[1]) && /^\s+[a-z]/.test(rest)) return null;      // 「Fig. 3 plots…」「Table 1 shows…」是正文
  const body = rest.replace(/^(?:\*\*|__|\*|_)?\s*[.:：。．,，、;；\-–—|｜]?\s*(?:\*\*|__)?\s*/, '').trim();
  return { kind: kindOf(m[1]), num: normNum(m[2]), lang: langOf(t), body, raw: t };
}
function parseAlt(alt){
  const m = String(alt || '').trim().match(ALT_RE);
  return m ? { kind: kindOf(m[1]), num: normNum(m[2]) } : null;
}
const endZh = s => { s = s.trim(); return /[。！？…]$/.test(s) ? s : s + '。'; };
const endEn = s => { s = s.trim(); return /[.!?…]$/.test(s) ? s : s + '.'; };
// 提示句文字（Markdown，之後照一般句子渲染：分句、行內格式、括號與網址略過規則都照舊）
function figureHint({ kind, num, zhCap, enCap, lang, table = false }){
  const zhLabel = num ? (kind === 'table' ? '表' : '圖') + ' ' + num : '圖';
  const enLabel = num ? (kind === 'table' ? 'Table' : 'Figure') + ' ' + num : 'Figure';
  const tabEn = num ? 'Table ' + num : 'Table';
  if (lang === 'en'){
    if (table) return enCap && enCap.body ? tabEn + ': ' + endEn(enCap.body) : 'Table.';
    return enCap && enCap.body ? enLabel + ': ' + endEn(enCap.body) : enLabel + '.';
  }
  // 中英都讀、只讀中文：中文圖說；沒有中文圖說、而且中英都讀時，整句用英文（避免混語言）
  if (table){
    if (zhCap) return '此處有表格：' + endZh(zhCap.body ? (num ? '表 ' + num + ' ' : '') + zhCap.body : zhCap.raw);   // 「表1. 零階相關」→「表 1 零階相關」：編號後的句點會被分句切開
    if (enCap && enCap.body && lang === 'all') return tabEn + ': ' + endEn(enCap.body);
    return '此處有表格。';
  }
  if (zhCap && zhCap.body) return '此處有' + zhLabel + '：' + endZh(zhCap.body);
  if (enCap && enCap.body && lang === 'all') return enLabel + ': ' + endEn(enCap.body);
  return '此處有' + zhLabel + '。';
}

/* ===== 文字表格 ===== */
// 數值：可帶正負號、千分位、小數、百分比、顯著性星號與記號、括號（標準誤）。緊接在字母或數字後面的不算（P0129、W2、chapter06 是代號）。
const STAT = /(?<![A-Za-z\d])[(\[（]?[–\-−+]?(?:\d+(?:[.,]\d+)*|\.\d+)%?[*∗]*[#†‡]?[)\]）]?/g;
// 統計值：有小數、顯著性記號、百分比或括號（.15***、0.23、(1.02)、45%）；純整數（日期、頁碼、行號、卷期）不算。
const isStatTok = x => /\d/.test(x) && /\.\d|[*∗#†‡%]|^[(\[（]|[)\]）]$/.test(x);
// 一行是不是數字列（句末是「。」的是正文）：
//   單獨出現：至少 3 個統計值，扣掉數值後剩下的加權字數（漢字 1、字母 1/2.4）不超過 max(10, 數值個數 × 2)；
//   在表格範圍內（loose，圖說後面）：至少 2 個數值（任何數值），剩下的詞數（漢字兩個算一詞、英文一個字算一詞）不超過數值個數 × 2.5
//   ——表格的列名可能很長（「Pro-attitudinal selective exposure (W2) .07 (.02)** …」）。
function isDataRow(text, loose = false){
  const t = String(text || '').trim();
  if (/[。！？]$/.test(t)) return false;
  const toks = (t.match(STAT) || []).filter(x => /\d/.test(x));
  const rest = t.replace(STAT, ' ');
  if (loose){
    const words = (rest.match(CJKg) || []).length / 2 + (rest.match(/[A-Za-z]+(?:[-'’][A-Za-z]+)*/g) || []).length;
    return toks.length >= 2 && words <= toks.length * 2.5;
  }
  if (toks.filter(isStatTok).length < 3) return false;
  const w = (rest.match(CJKg) || []).length + (rest.match(/[A-Za-z]/g) || []).length / 2.4;
  return w <= Math.max(10, toks.length * 2);
}
// 表註：顯著性說明、注／註、資料來源、Note(s)
const TABLE_NOTE = /^(?:[*＊]+\s*)?p\s*[<＜≤]|^(?:notes?|sources?|註|注|資料來源|资料来源|來源|来源|說明|说明)\s*[.．:：]/i;
// 短標籤：表頭、列名（「憤怒」「(W2) Enthusiasm」「Counter-attitudinal selective exposure (W2)」）——不超過 48 字（不算空白）、沒有句末標點
const isLabelCell = t => { t = t.trim(); const n = t.replace(/\s+/g, '').length; return n > 0 && n <= 48 && !/[。！？!?；;]/.test(t) && !/[.．](?:\s|$)/.test(t); };
const PSEUDO_H = /^\*\*([^*]{1,80})\*\*[：:]?$/;
function isTableCell(t){ t = t.trim(); return isDataRow(t, true) || TABLE_NOTE.test(t) || (isLabelCell(t) && !PSEUDO_H.test(t)); }

/* ===== 略過原因（介面文字，§5.5） ===== */
const WHY = {
  meta: { kind:'meta', reason:'文首資訊' },
  caption: { kind:'caption', reason:'已在提示句唸過' },
  captionSkip: { kind:'caption', reason:'圖表（完全略過）' },       // figMode=skip：圖說也不唸
  table: { kind:'table', reason:'表格內容' },
  empty: { kind:'empty', reason:'沒有可讀文字' },
  label: { kind:'label', reason:'標籤' },
  en: { kind:'lang', reason:'這篇只讀英文' },
  zh: { kind:'lang', reason:'這篇只讀中文' },
  empirical: { kind:'empirical', reason:'實證部分（跳過實證）' },
};
const BLOCK_KINDS = new Set(['refs', 'back', 'meta', 'caption']);   // 整個區塊略過（區塊本身也標）；文字表格（.tbl-body）的區塊在 render 就標好了

/* ===== 解析器 ===== */
function createParser({ R, lang, groupChars = FAMILY_GROUP_CHARS.qwen3, assetUrl = null, skipSections = null }){
// 跳過實證（D49）：標題文字（textContent、空白合併）在 skipSections 裡的章節，連同底下較低層級的子章節都不朗讀；區塊標 data-sec="off"（介面折疊）
const SKIP_SEC = new Set((skipSections || []).map(t => String(t).replace(/\s+/g, ' ').trim()).filter(Boolean));
const state = { S:[], headings:[], groups:[], gOf:[] };
const A = (name, v) => ' data-' + name + '="' + escAttr(String(v)) + '"';
const B = b => b != null ? ' data-b="' + b + '"' : '';

function skipWrap(html){
  const mode = R.skipMode, urls = R.skipUrls;
  if (mode === 'none' && !urls) return html;
  const wrap = why => m => '<span class="skip"' + A('skip', why) + '>' + m + '</span>';
  const wu = wrap('網址'), wc = wrap('引用');
  return html.split(/(<[^>]+>)/).map(seg => {
    if (seg.startsWith('<')) return seg;
    if (urls) seg = seg.replace(URLS, wu);
    if (mode !== 'none') seg = seg.replace(PARENS, m => (mode === 'all' || CITE.test(m.slice(1, -1))) ? wc(m) : m);
    return seg;
  }).join('');
}

const esc = s => s.replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');
const escAttr = s => esc(s).replace(/"/g, '&quot;');
function imgSrc(src){        // src 未跳脫
  if (/^https?:\/\//i.test(src)) return src;
  if (assetUrl) return assetUrl(src);
  return null;                // 本機圖片沒有 assetUrl（匯入的文字）：不顯示
}
function inline(s){
  s = esc(s);
  s = s.replace(/!\[([^\]]*)\]\(([^)\s]+)[^)]*\)/g, (m, alt, src) => {
    if (/^https?:\/\//i.test(src)) return '<img src="' + src + '" alt="' + alt + '" loading="lazy">';
    if (assetUrl) return '<img src="' + escAttr(assetUrl(src.replace(/&amp;/g, '&'))) + '" alt="' + alt + '" loading="lazy">';
    return '';
  });
  s = s.replace(/`([^`]+)`/g, '<code>$1</code>');
  s = s.replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>');
  s = s.replace(/__([^_]+)__/g, '<strong>$1</strong>');
  s = s.replace(/(^|[^*\w])\*([^*\n]+)\*(?!\w)/g, '$1<em>$2</em>');
  s = s.replace(/(^|[^_\w])_([^_\n]+)_(?!\w)/g, '$1<em>$2</em>');
  s = s.replace(/~~([^~]+)~~/g, '<del>$1</del>');
  s = s.replace(/^(<strong>(?:中文|英文|譯文|译文|原文|中譯|中译|英譯|英译|翻譯|翻译|Chinese|English|Translation)[：:]?<\/strong>)\s*[：:]?\s*/i, '<span class="lbl nr">$1</span>');
  s = s.replace(/\[\^([^\]]+)\]/g, '<sup class="fn nr">[$1]</sup>');
  s = s.replace(/\[([^\]]+)\]\(([^)\s]+)[^)]*\)/g, '<a href="$2" target="_blank" rel="noopener">$1</a>');
  return skipWrap(s);
}
const SPLIT = /(?<=[。！？][」』”’）)]*)(?![」』”’）)])|(?<=[.!?][”’")\]]*)(?<!\b(?:et al|e\.g|i\.e|vs|cf|Fig|No|Dr|Mr|Mrs|Ms|Prof|Ed|Eds|pp|p|Vol|ch|St)\.)(?<!\b[A-Z]\.)(?=\s)/u;
function splitSentences(t){ return t.split(SPLIT).map(x => x.trim()).filter(Boolean); }
function sentencesHTML(text, heading){
  if (heading && text.includes('｜')){
    return text.split('｜').map(x => x.trim()).filter(Boolean).map(x => '<span class="s">' + inline(x) + '</span>').join('<span class="sep">｜</span>');
  }
  const parts = splitSentences(text);
  let out = '';
  parts.forEach((p, i) => {
    if (i > 0) out += /[。！？」』”）]$/.test(parts[i-1]) ? '' : ' ';
    out += '<span class="s">' + inline(p) + '</span>';
  });
  return out;
}
function table(rows, b){
  const cells = r => r.replace(/^\|/, '').replace(/\|\s*$/, '').split('|').map(c => c.trim());
  const body = rows.filter(r => !/^\|?\s*:?-{2,}/.test(r));
  if (!body.length) return '';
  let h = '<table' + B(b) + '><thead><tr>' + cells(body[0]).map(c => '<th>' + sentencesHTML(c) + '</th>').join('') + '</tr></thead><tbody>';
  body.slice(1).forEach(r => { h += '<tr>' + cells(r).map(c => '<td>' + sentencesHTML(c) + '</td>').join('') + '</tr>'; });
  return h + '</tbody></table>';
}

/* ---------- Markdown：先切成區塊，再渲染 ---------- */
function tokenize(md, top = true){
  if (top) md = md.replace(/^\uFEFF/, '').replace(/^---\r?\n[\s\S]*?\r?\n---\r?\n/, '').replace(/<!--[\s\S]*?-->/g, '');
  const lines = md.replace(/\r/g, '').split('\n');
  const out = []; let i = 0, para = [];
  const flush = () => { if (!para.length) return; out.push({ t:'para', lines: para }); para = []; };
  const LI = /^\s*([-*+]|\d+[.)])\s+(.*)$/;
  while (i < lines.length){
    const L = lines[i];
    if (/^\s*(```|~~~)/.test(L)){ flush(); const fence = L.trim().slice(0,3); const buf = []; let j = i+1;
      while (j < lines.length && !lines[j].trim().startsWith(fence)){ buf.push(lines[j]); j++; }
      out.push({ t:'code', text: buf.join('\n') }); i = j+1; continue; }
    const h = L.match(/^(#{1,6})\s+(.*?)\s*#*\s*$/);
    if (h){ flush(); out.push({ t:'h', level: h[1].length, text: h[2] }); i++; continue; }
    if (/^\s*([-*_])(\s*\1){2,}\s*$/.test(L)){ flush(); out.push({ t:'hr' }); i++; continue; }
    const fn = L.match(/^\[\^([^\]]+)\]:\s*(.*)$/);
    if (fn){ flush(); out.push({ t:'fn', id: fn[1], text: fn[2] }); i++; continue; }
    if (/^\s*>/.test(L)){ flush(); const buf = [];
      while (i < lines.length && /^\s*>/.test(lines[i])){ buf.push(lines[i].replace(/^\s*>\s?/, '')); i++; }
      out.push({ t:'quote', children: tokenize(buf.join('\n'), false) }); continue; }
    const li = L.match(LI);
    if (li){ flush(); const ordered = /\d/.test(li[1]); const items = [];
      while (i < lines.length){ const m = lines[i].match(LI);
        if (m){ items.push(m[2]); i++; }
        else if (/^\s{2,}\S/.test(lines[i]) && items.length){ items[items.length-1] += ' ' + lines[i].trim(); i++; }
        else break; }
      out.push({ t:'list', ordered, items }); continue; }
    if (/^\s*\|/.test(L)){ flush(); const rows = [];
      while (i < lines.length && /^\s*\|/.test(lines[i])){ rows.push(lines[i].trim()); i++; }
      out.push({ t:'table', rows }); continue; }
    if (/^\s*$/.test(L)){ flush(); i++; continue; }
    para.push(L.trim()); i++;
  }
  flush(); return out;
}
// Markdown 原始區塊序號 b（tts_server.py md_blocks() 的同一套）：段落、標題、清單每一項、整張表格、註腳定義、程式碼區塊各一個；
// 引用區塊裡逐一計算；分隔線不算。flat[b] 是那個區塊。
function assignB(tokens, flat){
  for (const tk of tokens){
    if (tk.t === 'hr') continue;
    if (tk.t === 'quote'){ assignB(tk.children, flat); continue; }
    if (tk.t === 'list'){ tk.bs = tk.items.map(text => { flat.push({ kind:'li', text, tk }); return flat.length - 1; }); continue; }
    tk.b = flat.length;
    const e = { kind: tk.t, tk };
    if (tk.t === 'para'){ e.text = tk.lines.join(' '); const m = tk.lines.length === 1 && e.text.match(IMG_LINE); if (m) e.img = { alt: m[1].trim(), src: m[2] }; }
    else if (tk.t === 'table') e.text = tk.rows.join('\n');
    else e.text = tk.text;
    flat.push(e);
  }
}
// 圖表提示句：在前後相鄰 1–2 個區塊（HTML 註解在切區塊前就去掉了）找圖說，不越過標題
function planFigures(flat){
  const capOf = j => {
    const e = flat[j];
    if (!e || e.kind !== 'para' || e.img || e.tk.caption) return null;
    if (e.cap === undefined) e.cap = parseCaption(e.text);
    return e.cap;
  };
  const near = i => {
    const out = [];
    for (const dir of [-1, 1]) for (let d = 1; d <= 2; d++){
      const j = i + dir * d, e = flat[j];
      if (!e || e.kind === 'h') break;
      out.push({ j, d });
    }
    return out.sort((a, b) => a.d - b.d || a.j - b.j);
  };
  flat.forEach((e, i) => {
    let kind, num, table = false;
    if (e.kind === 'para' && e.img){
      if (isEquationAlt(e.img.alt)){ e.tk.equation = true; return; }       // 公式圖片：只顯示，不產生提示句
      const a = parseAlt(e.img.alt);
      if (!a){ e.tk.hint = { text: figureHint({ kind:'figure', num:null, lang }), label:'圖' }; return; }
      kind = a.kind; num = a.num;
    } else if (e.kind === 'table'){
      kind = 'table'; table = true; num = null;
    } else return;
    const cands = near(i).map(x => ({ ...x, cap: capOf(x.j) })).filter(x => x.cap && x.cap.kind === kind);
    if (table && cands.length) num = cands[0].cap.num;           // 文字表格沒有 alt：以最近的表格圖說為準
    const caps = cands.filter(x => x.cap.num === num);
    caps.forEach(x => { flat[x.j].tk.caption = { of: e.tk.b }; });
    const zhCap = (caps.find(x => x.cap.lang === 'zh') || {}).cap || null;
    const enCap = (caps.find(x => x.cap.lang === 'en') || {}).cap || null;
    const label = table ? '表格' : (kind === 'table' ? '表' : '圖') + ' ' + num;
    e.tk.hint = { text: figureHint({ kind, num: table ? (num || null) : num, zhCap, enCap, lang, table }), label, captions: caps.map(x => x.j) };
  });
}
// 文字表格（見檔頭規則 4）。在 planFigures 之後執行：圖片／表格已經用掉的圖說不再產生提示句，但後面的表格內容照樣略過。
function planTextTables(flat){
  const para = e => e && e.kind === 'para' && !e.img;
  const capOf = e => (e.cap === undefined ? (e.cap = parseCaption(e.text)) : e.cap);
  for (let i = 0; i < flat.length; i++){
    const e = flat[i];
    if (!para(e) || e.tk.tableBody) continue;
    const cap = capOf(e);
    if (!cap){ if (isDataRow(e.text)) e.tk.tableBody = { of: null }; continue; }
    const caps = [i];                       // 同一張表的另一語言圖說（中英對照檔：英文圖說後緊接中文圖說）
    let j = i + 1;
    while (para(flat[j])){ const c = capOf(flat[j]); if (c && c.kind === cap.kind && c.num === cap.num){ caps.push(j); j++; } else break; }
    const body = [];
    for (; j < flat.length && para(flat[j]) && !capOf(flat[j]) && isTableCell(flat[j].text); j++) body.push(j);
    if (body.length < 2) continue;
    body.forEach(k => { flat[k].tk.tableBody = { of: flat[i].tk.b }; });
    const fresh = caps.filter(k => !flat[k].tk.caption);
    if (fresh.length){
      const cs = fresh.map(k => capOf(flat[k]));
      const zhCap = cs.find(c => c.lang === 'zh') || null, enCap = cs.find(c => c.lang === 'en') || null;
      const table = cap.kind === 'table';
      flat[fresh[0]].tk.hint = { text: figureHint({ kind: cap.kind, num: cap.num, zhCap, enCap, lang, table }), label: (table ? '表 ' : '圖 ') + cap.num };
      fresh.forEach(k => { flat[k].tk.caption = { of: flat[fresh[0]].tk.b }; });
    }
    i = j - 1;
  }
}
function render(tokens){
  const out = [];
  for (const tk of tokens){
    switch (tk.t){
      case 'code': out.push('<pre class="nr"' + B(tk.b) + '><code>' + esc(tk.text) + '</code></pre>'); break;
      case 'h': out.push('<h' + tk.level + B(tk.b) + '>' + sentencesHTML(tk.text, true) + '</h' + tk.level + '>'); break;
      case 'hr': out.push('<hr>'); break;
      case 'fn': out.push('<p class="footnote"' + B(tk.b) + '><sup class="fn nr">[' + esc(tk.id) + ']</sup> ' + sentencesHTML(tk.text) + '</p>'); break;
      case 'quote': out.push('<blockquote>' + render(tk.children) + '</blockquote>'); break;
      case 'list': out.push((tk.ordered ? '<ol>' : '<ul>') + tk.items.map((t, k) => '<li' + B(tk.bs[k]) + '>' + sentencesHTML(t) + '</li>').join('') + (tk.ordered ? '</ol>' : '</ul>')); break;
      case 'table':
        if (R.figNote) out.push('<p class="tbl-note"' + B(tk.b) + A('fig', tk.hint.label) + '>' + sentencesHTML(tk.hint.text) + '</p>');   // planFigures 為每張表格都寫了提示句
        out.push(table(tk.rows, tk.b)); break;
      case 'para': renderPara(tk, out); break;
    }
  }
  return out.join('\n');
}
function renderPara(tk, out){
  const para = tk.lines, t = para.join(' '), b = tk.b;
  const img = para.length === 1 && t.match(IMG_LINE);
  if (img){
    const alt = img[1].trim(), src = imgSrc(img[2]);
    const tag = src != null ? '<img src="' + (/^https?:\/\//i.test(img[2]) ? esc(src) : (assetUrl ? escAttr(src) : src)) + '" alt="' + esc(alt) + '" loading="lazy">' : '';
    if (R.figNote && tk.hint) out.push('<p class="fig-note"' + B(b) + A('fig', tk.hint.label) + '>' + sentencesHTML(tk.hint.text) + '</p>');   // 公式圖片以外，planFigures 為每張圖都寫了提示句
    if (tag) out.push('<p class="figure' + (tk.equation ? ' equation' : '') + '"' + B(b) + '>' + tag + '</p>');
    return;
  }
  if (tk.tableBody){ out.push('<p class="tbl-body"' + B(b) + A('skip', WHY.table.reason) + A('skip-kind', 'table') + '>' + sentencesHTML(t) + '</p>'); return; }
  if (tk.hint && R.figNote) out.push('<p class="tbl-note"' + B(b) + A('fig', tk.hint.label) + '>' + sentencesHTML(tk.hint.text) + '</p>');   // 文字表格的提示句，圖說本身接著標成略過
  if (tk.caption){ const why = R.figNote ? WHY.caption : WHY.captionSkip;
    out.push('<p class="caption"' + B(b) + A('skip', why.reason) + A('skip-kind', 'caption') + A('caption-of', tk.caption.of) + '>' + sentencesHTML(t) + '</p>'); return; }
  if (R.skipMeta && isMeta(t)){ out.push('<p class="meta-skip"' + B(b) + A('skip', WHY.meta.reason) + A('skip-kind', 'meta') + '>' + sentencesHTML(t) + '</p>'); return; }
  const lab = para.length === 1 && t.match(/^\**([^*]{1,12})\**$/);
  const ph = para.length === 1 && t.match(/^\*\*([^*]{1,80})\*\*[：:]?$/);
  if (lab && LABEL.test(lab[1].trim())) out.push('<p class="lbl-line nr"' + B(b) + '>' + esc(lab[1].trim()) + '</p>');
  else if (ph) out.push('<h4 class="pseudo"' + B(b) + '>' + sentencesHTML(ph[1], true) + '</h4>');
  else out.push('<p' + B(b) + '>' + sentencesHTML(t) + '</p>');
}
function parseMD(md){
  const tokens = tokenize(md), flat = [];
  assignB(tokens, flat);
  planFigures(flat);          // 完全略過（figNote=false）時也配對：提示句不產生，但圖說行要標成略過
  planTextTables(flat);
  return { html: render(tokens), flat };
}

/* ---------- 朗讀句子 ---------- */
function setSkip(el, why){
  if (why){ el.dataset.skip = why.reason; el.dataset.skipKind = why.kind; }
  else { delete el.dataset.skip; delete el.dataset.skipKind; }
}
function collect(root){
  const readT = R.readTables, skipRefs = R.skipRefs;
  const all = [...root.querySelectorAll('.s')];
  state.S = []; state.headings = []; state.why = new Map();
  root.querySelectorAll('[data-sec],[data-sec-head]').forEach(el => { delete el.dataset.sec; delete el.dataset.secHead; });   // 重算時先清掉上一次的跳過標記
  let heading = '', lastH = null, inRefs = false, refLevel = 0, refWhy = null, inSec = false, secLevel = 0;
  all.forEach(el => {
    const block = el.closest(BLOCKS) || el;
    if (/^H[1-6]$/.test(block.tagName) && block !== lastH){
      lastH = block;
      const level = +block.tagName[1], text = block.textContent.replace(/\s+/g, ' ').trim();
      heading = text;
      if (inRefs && level <= refLevel){ inRefs = false; refWhy = null; }
      const why = skipRefs ? backMatterOf(text) : null;
      if (why){ inRefs = true; refLevel = level; refWhy = why; }
      const wasSec = inSec;                                     // 同級的實證章節接連出現（研究 1、方法、結果……都是 H2）：算同一段跳過
      if (inSec && level <= secLevel) inSec = false;
      if (!inSec && !inRefs && SKIP_SEC.has(text)){
        inSec = true; secLevel = level;
        if (!wasSec) block.dataset.secHead = '1';               // 只有跳過的起點留著標題
      }
      state.headings.push({ el: block, level, text, idx: -1, refs: inRefs, skip: inRefs ? refWhy : (inSec ? WHY.empirical : null) });
    }
    el.dataset.h = heading;
    const txt = readText(el), l = langOf(el.textContent);
    let why = null;
    if (inRefs) why = refWhy;
    else if (inSec) why = WHY.empirical;
    else if (el.closest('.meta-skip')) why = WHY.meta;
    else if (el.closest('.caption')) why = R.figNote ? WHY.caption : WHY.captionSkip;
    else if (el.closest('.tbl-body')) why = WHY.table;
    else if (!(readT || !el.closest('table'))) why = WHY.table;
    else if (!/[A-Za-z㐀-鿿]/.test(txt)) why = WHY.empty;
    else if (LABEL.test(txt)) why = WHY.label;
    else if (!(lang === 'all' || l === 'any' || l === lang)) why = WHY[lang] || WHY.zh;
    const ok = !why;
    el.classList.toggle('off', !ok);
    setSkip(el, why);
    if (why) state.why.set(el, why);
    if (why && BLOCK_KINDS.has(why.kind) && block !== el) setSkip(block, why);
    if (inSec) block.dataset.sec = 'off';
    if (ok){
      el.dataset.i = state.S.length;
      const h = state.headings[state.headings.length - 1];
      if (h && h.idx < 0) h.idx = state.S.length;
      state.S.push(el);
    } else delete el.dataset.i;
  });
  state.headings.forEach(h => { if (h.idx < 0) h.idx = Math.max(0, state.S.length - 1); });
  if (SKIP_SEC.size){                     // 跳過的章節裡沒有句子的區塊（圖片、表格、公式）也標 data-sec，折疊時一起收起來
    let on = false;                       // 標題本身在上面已經判定過（data-sec），這裡沿用到下一個標題為止
    root.querySelectorAll('[data-b]').forEach(el => {
      if (/^H[1-6]$/.test(el.tagName)) on = el.dataset.sec === 'off';
      else if (on) el.dataset.sec = 'off';
    });
  }
  buildGroups();
}

function buildGroups(){
  state.groups = []; state.gOf = [];
  // 一個語音片段＝一個段落（區塊），整段一次生成，語氣才連貫（D39：切成約 120 字一塊時每塊語調重新起頭，念錯也多一倍）。
  //  · 標題一律開新的語音片段：章節從自己的開頭播（點目錄跳到某節，不會從上一節最後一句開始；10/19 測試抓到）。
  //  · 很短的區塊（標題、作者、短句：目前這組還不到 SHORT 字）和下一個區塊併在一起，不讓模型單獨念幾個字。
  //  · 一個片段不混合中文句與英文句（規則 5）。
  //  · 段落超過字數上限（groupChars）才在句子之間平均切開：700 字切成兩塊各約 350 字，不是 600＋100。
  const SHORT = 60;
  const runs = [];                       // 同一個區塊、同一種語言的連續句子；沒有字母和漢字的句子跟著前一句
  let run = null;
  state.S.forEach((el, i) => {
    const block = el.closest(BLOCKS) || el, txt = readText(el);
    let l = langOf(txt);
    if (l === 'any' && run && run.block === block) l = run.lang;
    if (!run || run.block !== block || (run.lang !== 'any' && l !== 'any' && l !== run.lang)){
      run = { block, head: /^H[1-6]$/.test(block.tagName), lang: l, sents: [] };
      runs.push(run);
    } else if (run.lang === 'any') run.lang = l;
    run.sents.push({ i, txt });
  });
  let cur = null;
  const open = lang => { cur = { idx:[], segs:[], text:'', lang: lang === 'any' ? null : lang }; state.groups.push(cur); };
  const push = s => {
    if (cur.text) cur.text += /[。！？；：」』”）]$/.test(cur.text) ? '' : ' ';
    cur.text += s.txt; cur.segs.push(s.txt); cur.idx.push(s.i); state.gOf[s.i] = state.groups.length - 1;
  };
  runs.forEach(r => {
    const len = runSize(r.sents);
    const langBreak = !!(cur && cur.lang && r.lang !== 'any' && r.lang !== cur.lang);
    if (cur && !r.head && !langBreak && cur.text.length < SHORT && cur.text.length + len <= groupChars){
      if (cur.text && !/[。！？；：…!?.]$/.test(cur.text)) cur.text += /[A-Za-z0-9)\]]$/.test(cur.text) ? '.' : '。';   // 區塊之間補一個句點，讓模型在這裡停頓
      if (!cur.lang && r.lang !== 'any') cur.lang = r.lang;
      r.sents.forEach(push);
      return;
    }
    for (const part of splitEven(r.sents, len)){ open(r.lang); part.forEach(push); }
  });
}

// 一串句子的字數（句子之間補的空白也算，所以和片段的文字長度一致或略多）
const runSize = sents => sents.reduce((a, s) => a + s.txt.length, 0) + Math.max(0, sents.length - 1);
// 一個區塊的句子：不超過字數上限就整塊一段；超過就在句子之間平均切成 k 段，k 從 ⌈總字數／上限⌉ 起，
// 加到每一段都不超過上限為止（句子長短不一時，平均切的某一段可能超過；單一句超過上限就整句一段）
function splitEven(sents, total){
  for (let k = Math.ceil(total / groupChars); k <= sents.length; k++){
    if (k <= 1) return [sents];
    const target = total / k, parts = [];
    let part = [], len = 0;
    for (const s of sents){
      if (part.length && parts.length < k - 1 && len + s.txt.length / 2 > target){ parts.push(part); part = []; len = 0; }
      part.push(s); len += s.txt.length + (part.length > 1 ? 1 : 0);
    }
    if (part.length) parts.push(part);
    if (parts.every(p => p.length === 1 || runSize(p) <= groupChars)) return parts;
  }
  return sents.map(s => [s]);
}

function readText(el, full){
  const c = el.cloneNode(true); c.querySelectorAll(full ? '.nr' : '.nr,.skip').forEach(n => n.remove());
  return c.textContent.replace(/\s+/g, ' ').replace(/\s+([，。！？；：、）」』.,;:!?)\]])/g, '$1').trim();
}

const setGroupChars = c => { groupChars = c; };
return { state, inline, splitSentences, sentencesHTML, parseMD, tokenize, assignB, collect, buildGroups, readText, setGroupChars };
}

/* ===== 中英對照判定與成對段落 ===== */
const COUNT_CLS = /\b(?:fig-note|tbl-note|tbl-body|caption|meta-skip|figure|lbl-line)\b/;
// 非略過區塊（文首資訊、參考文獻、文末附屬資訊、圖說以外；朗讀語言造成的略過不算略過）中，英文區塊與中文區塊各佔 25% 以上。
// 計數的區塊：段落、清單項、註腳（標題、表格、提示句不算）；分母是有語言的區塊（zh＋en），至少 4 個。
function detectBilingual(blocks){
  let zh = 0, en = 0;
  for (const bk of blocks){
    if ((bk.tag !== 'p' && bk.tag !== 'li') || COUNT_CLS.test(bk.cls) || bk.structSkip) continue;
    if (bk.lang === 'zh') zh++; else if (bk.lang === 'en') en++;
  }
  const total = zh + en;
  return { bilingual: total >= 4 && zh / total >= 0.25 && en / total >= 0.25, zh, en, total };
}
// 成對段落（§4.8「切換朗讀語言時的位置」）：同一節內緊鄰的另一語言區塊。英文在前的檔案，英文第 i 段對應其後的中文段，
// 中文段對應其前的英文段（中文在前的檔案相反）。實作：每節依序把「先出現語言的一串＋後出現語言的一串」當一組，組內依序號配對
// （逐段交錯時就是緊鄰的那一段；整串英文後接整串中文時是第 i 段對第 i 段；數量不同時多出來的對到該串最後一段）。
// 標題同時含兩種語言時對到自己；被略過的區塊（圖說、參考文獻…）不當成對象。
function buildPairs(blocks){
  const seen = new Set(), sections = [[]];
  const headLangs = new Map();
  for (const bk of blocks){
    if (bk.b == null) continue;
    if (/^h[1-6]$/.test(bk.tag)){ sections.push([]); headLangs.set(bk.b, bk.langs); continue; }
    if ((bk.tag !== 'p' && bk.tag !== 'li') || /\b(?:fig-note|tbl-note|tbl-body|figure|lbl-line)\b/.test(bk.cls)) continue;
    if (seen.has(bk.b) || (bk.lang !== 'zh' && bk.lang !== 'en')) continue;
    seen.add(bk.b);
    sections[sections.length - 1].push(bk);
  }
  let enStart = 0, zhStart = 0;
  for (const sec of sections) if (sec.length){ if (sec[0].lang === 'en') enStart++; else zhStart++; }
  const first = enStart >= zhStart ? 'en' : 'zh', second = first === 'en' ? 'zh' : 'en';
  const pair = new Map(), skipped = new Set(blocks.filter(bk => bk.structSkip).map(bk => bk.b));
  for (const sec of sections){
    let k = 0;
    while (k < sec.length){
      const X = [], Y = [];
      while (k < sec.length && sec[k].lang === first) X.push(sec[k++]);
      while (k < sec.length && sec[k].lang === second) Y.push(sec[k++]);
      X.forEach((bk, n) => pair.set(bk.b, Y.length ? Y[Math.min(n, Y.length - 1)].b : null));
      Y.forEach((bk, n) => pair.set(bk.b, X.length ? X[Math.min(n, X.length - 1)].b : null));
    }
  }
  const pairOf = b => {
    b = Number(b);
    if (headLangs.has(b)){ const s = headLangs.get(b); return s.has('zh') && s.has('en') ? b : null; }
    const p = pair.has(b) ? pair.get(b) : null;
    return p == null || skipped.has(p) ? null : p;
  };
  return { pairOf, enFirst: first === 'en' };
}

/* ===== 對外介面 ===== */
// parse(md, {rules, lang, groupChars, document, assetUrl, skipSections})
//   rules：{skipMode, skipUrls, figMode, skipMeta, skipRefs}（缺的用預設；可帶 langMode 當作 lang 的預設）
//   lang：這篇的朗讀語言 all／zh／en。非中英對照檔一律用 all；實際用的寫在回傳的 lang（要求的寫在 langRequested）。
//   groupChars：段落超過這個字數才平均切開（FAMILY_GROUP_CHARS）；regroup(chars) 用同一份句子重新分段。
//   assetUrl(src)：本機圖片的網址（例：src => `/docs/${id}/asset?p=${encodeURIComponent(src)}`）；沒給時本機圖片不顯示（網路圖片照常）。
function parse(md, opts = {}){
  const { rules, document: doc0 } = opts;
  const R = normalizeRules(rules);
  const requested = ['all', 'zh', 'en'].includes(opts.lang) ? opts.lang : (['all', 'zh', 'en'].includes(R.langMode) ? R.langMode : 'all');
  const doc = doc0 || globalThis.document;
  let res = run(md, opts, R, requested, doc);
  if (!res.bilingual && requested !== 'all') res = run(md, opts, R, 'all', doc);       // 非中英對照檔：朗讀語言一律 all
  res.langRequested = requested;
  return res;
}

function run(md, opts, R, lang, doc){
  const groupChars = opts.groupChars || FAMILY_GROUP_CHARS.qwen3;
  const p = createParser({ R, lang, groupChars, assetUrl: opts.assetUrl || null, skipSections: opts.skipSections || null });
  const { html } = p.parseMD(md);
  const root = doc.createElement('div'); root.innerHTML = html;
  p.collect(root);
  const bOf = el => { const e = el.closest('[data-b]'); return e ? +e.dataset.b : null; };
  const blockOf = new Map(), blocks = [];
  root.querySelectorAll('.s').forEach(el => {
    const blk = el.closest(BLOCKS) || el;
    let k = blockOf.get(blk);
    if (k === undefined){
      k = blocks.length; blockOf.set(blk, k);
      const text = blk.textContent.replace(/\s+/g, ' ').trim();
      blocks.push({ tag: blk.tagName.toLowerCase(), cls: blk.getAttribute('class') || '', text, read: false,
                    b: bOf(blk), lang: langOf(text), skip: null, skipKind: null, structSkip: false, langs: new Set() });
    }
    const bk = blocks[k], why = p.state.why.get(el);
    const sl = langOf(el.textContent); if (sl !== 'any') bk.langs.add(sl);
    if (why && (BLOCK_KINDS.has(why.kind) || /\btbl-body\b/.test(bk.cls))){ bk.structSkip = true; if (!bk.skip){ bk.skip = why.reason; bk.skipKind = why.kind; } }
  });
  const sentences = p.state.S.map((el, i) => {
    const k = blockOf.get(el.closest(BLOCKS) || el); blocks[k].read = true;
    return { i, text: p.readText(el), raw: el.textContent, lang: langOf(el.textContent), block: k, heading: el.dataset.h || '',
             b: blocks[k].b, hint: !!el.closest('.fig-note,.tbl-note') };
  });
  const snap = () => p.state.groups.map(G => ({ idx: G.idx.slice(), segs: G.segs.slice(), text: G.text, lang: G.lang || 'any',
                                                  b: sentences[G.idx[0]] ? sentences[G.idx[0]].b : null }));
  const groups = snap(), gOf = p.state.gOf.slice();
  const headings = p.state.headings.map(h => ({ level: h.level, text: h.text, idx: h.idx, refs: h.refs,
                                                skip: h.skip ? h.skip.reason : null, skipKind: h.skip ? h.skip.kind : null, b: bOf(h.el) }));
  const regroup = chars => { p.setGroupChars(chars); p.buildGroups(); const g = snap(); p.setGroupChars(groupChars); p.buildGroups(); return g; };
  const bil = detectBilingual(blocks);
  const pairs = buildPairs(blocks);
  // locate(b)：b 那個區塊第一個朗讀的句子；沒有就取 b 最近的朗讀句子（同距離取後面的）。回傳句子序號，沒有句子回 -1。
  const locate = b => {
    b = Number(b); let best = -1, bd = Infinity;
    for (const s of sentences){
      if (s.b == null) continue;
      const d = s.b === b ? -1 : (s.b > b ? (s.b - b) * 2 - 1 : (b - s.b) * 2);
      if (d < bd){ bd = d; best = s.i; if (d < 0) break; }
    }
    return best;
  };
  blocks.forEach(bk => { bk.langs = [...bk.langs]; });
  return { rules: R, lang, html, root, blocks, sentences, groups, gOf, headings, regroup,
           bilingual: bil.bilingual, bilingualStats: { zh: bil.zh, en: bil.en, total: bil.total }, pairOf: pairs.pairOf, enFirst: pairs.enFirst, locate };
}

// mdBlocks(md)：原始區塊清單 [{b, kind, text, img}]，kind 和 tts_server.py md_blocks() 相同（p／h1…h6／li／table／footnote／code）；
// img＝只有一張圖片的段落。前端的文件模型（ui/core.js）與問 AI 的全文標註都用這一份。
function mdBlocks(md){
  const p = createParser({ R: normalizeRules({}), lang: 'all' });
  const flat = [];
  p.assignB(p.tokenize(String(md || '')), flat);
  const KIND = { para:'p', fn:'footnote', li:'li', table:'table', code:'code' };
  return flat.map((e, b) => ({ b, kind: e.kind === 'h' ? 'h' + e.tk.level : KIND[e.kind], text: e.text, img: !!e.img }));
}


