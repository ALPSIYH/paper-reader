import Foundation

// 由 tools/jobs/gen_spec.py 从 v2dev/summary_spec.md 生成，不要手改。规范改了就重跑那个脚本。
enum JobsSummarySpec {
    static let text = #"""
<!-- si-summarize 0.3.0 的 Section B（WORKER 规范）原文，文献阅读器生成摘要时作为系统提示词。更新时从 si-research-cc 的 skills/si-summarize/SKILL.md 重新取这一段。 -->

You were given exactly one paper to process. You have these bindings:
`paper_id`, `full_text_path`, `output_path`, `notes_path`.

Your final reply MUST be exactly one line: `OK <paper_id>` or `FAIL <paper_id>: <reason>`. Do not produce any other prose.

## B.0 First — read `meta.type` and apply the density profile

Before generating anything, read `library/papers/<paper_id>/meta.json` and check the `type` field.

### Core principle (READ CAREFULLY)

**Density is regulated at the SUB-UNIT level: ~500-1000 字 per body**. For type=book, the `chapters[]` entries gain an **optional nested `subsections[]` field** so the file holds BOTH a chapter-level overview AND a sub-section-level deep dive in one place.

| meta.type | `chapters[]` entry shape | What each entry represents | Body target |
|---|---|---|---|
| `journal_article` | `{en, zh, body}` | one **paper section** | **~500-1000 字** |
| `book_chapter` (single chapter as paper_id) | `{en, zh, body}` | one **sub-section within the chapter** | **~500-1000 字** |
| `book` (whole book as paper_id) | **`{en, zh, body, subsections: [{en, zh, body}, ...]}`** | outer entry = **one whole chapter**; `body` is a **chapter-level overview** (~500-1000 字); `subsections[]` is the chapter's sub-sections each at **~500-1000 字** | overview body 500-1000; each subsection 500-1000 |
| `fragment` (pages < 3) | — | — | skip (Python writes n_a marker) |

### Two-layer design for books

A book's `summary.json` is intentionally **two layers**:

- **Layer 1 (chapter overview)** — `chapters[i].body` gives a 500-1000 字 digest of chapter `i`. Reading all overviews top-to-bottom gives a "whole-book at a glance" (~5K-7K 字 for a 7-chapter book).
- **Layer 2 (chapter deep dive)** — `chapters[i].subsections[]` expands chapter `i` into its sub-sections, each ~500-1000 字. A 7-chapter book × ~5 sub-sections × 750 字 ≈ 20K-30K 字 of detailed content.

Downstream skills (cite-as-you-go, lit-review, claim extraction):
- Want "this book's main argument" → iterate `chapters[].body`
- Want "in which section did Zhao discuss Xinjiang" → drill into `subsections[]` filtered by topic

### For type=book: per-chapter dispatch

Python invokes the LLM **once per BOOK CHAPTER**. Each LLM call should produce **ONE chapter object**:

```json
{
  "en": "5 The Challenge of Ethnic Nationalism",
  "zh": "民族-族群民族主义的挑战",
  "body": "<chapter-level overview, 500-1000 字>",
  "subsections": [
    {"en": "5.1 Background", "zh": "背景", "body": "<500-1000 字>"},
    {"en": "5.2 Xinjiang", "zh": "新疆", "body": "<500-1000 字>"},
    {"en": "5.3 Tibet", "zh": "西藏", "body": "<500-1000 字>"}
  ]
}
```

Python aggregates these into the final `chapters[]` (one outer entry per book chapter) and runs a separate synthesis-pass LLM call over all chapter bodies to fill `synthesis[]`.

For all other types, output the full schema below (B.2) directly.

## B.1 Workflow

1. Read the full text from `full_text_path`. Concatenate `pages[i].text` joined by `\n\n`, truncate to 80,000 chars (or the value the script tells you).
2. Read `meta.type` to apply the right density profile (B.0).
3. Generate ONE JSON object matching the canonical schema (Section B.2). For type=book per-chapter calls, output just `{en, zh, body}` instead.
4. **Validate per B.4** — first `json.loads` parse, then check every item in B.4.1 against your output. Fix and regenerate until both pass.
5. Write the validated JSON to `output_path` (overwrite).
6. Append a line to `notes_path`: `- YYYY-MM-DD re-summarized via si-summarize` (use today's date).
7. Reply with exactly: `OK <paper_id>`.

If at any step you cannot proceed, reply: `FAIL <paper_id>: <one-line reason>`. Do NOT write a partial summary.

## B.2 Canonical schema (output exactly this shape, no extras, no markdown fences)

```json
{
  "title": "<original-language title from paper>",
  "title_zh": "<简体中文 translation; '' for Chinese-source>",
  "authors": "<author1, author2, author3 — up to 3>",
  "journal": "<venue>",
  "year": "<YYYY>",
  "tags": ["<keyword1>", "<keyword2>", "<keyword3>"],
  "chapters": [
    {"en": "Abstract", "zh": "摘要", "body": "<density per B.0 table>"},
    {"en": "1 Introduction", "zh": "第一章 引言", "body": "<density per B.0 table>"},
    {"en": "<original heading>", "zh": "<中文释义>", "body": "<density per B.0 table>"}
  ],
  "synthesis": [
    {"label": "核心贡献", "items": ["<具体内容，简体中文，不限字数>", "<...>"]},
    {"label": "关键发现", "items": [...]},
    {"label": "方法亮点", "items": [...]}
  ]
}
```

**Per-chapter mode** (type=book): output **ONE chapter object** with the nested form (see B.0):

```json
{
  "en": "<chapter heading verbatim>",
  "zh": "<中文释义 or '' for Chinese source>",
  "body": "<chapter-level overview, 500-1000 字, bullets + inline quotes per rules>",
  "subsections": [
    {"en": "<sub-section heading verbatim>", "zh": "<中文释义>", "body": "<500-1000 字>"},
    ...3-6 entries
  ]
}
```

- `body` is the chapter's **overall** narrative (what does this chapter argue overall?).
- `subsections[]` decomposes the chapter into its 3-6 sub-sections, each summarized at the same 500-1000 字 density.
- Sub-section `en` uses verbatim section heading from the chapter (`"5.2 Xinjiang Self-determination"` not just `"Xinjiang"`).
- Python concatenates these chapter objects into the book's final `chapters[]`, then runs synthesis-pass separately.

## B.3 Strict constraints

1. **关于语言——区分"你自己写的"和"原文的"两类**：
   - **你自己写的叙述** (narrative、bullets、synthesis.items 等) → **一律简体中文**
   - **原文的标题、小节名、引用** → 见 rule 5 / rule 3 的填表规则（保留原文，不要"汉化"原文，但要给读者一份简体翻译）

2. **`chapters` MUST follow the paper's ACTUAL table of contents — every section AND subsection in original order**:
   - `en` field = section heading **VERBATIM** from the source.
   - For papers: `"Abstract"`, `"1 Introduction"`, `"4.1 Pre-test Design"`, etc.
   - For books: full chapter title as it appears (`"1 The Rise of Chinese Nationalism"`, `"導論 有關「中國」的歷史形成"`, etc.).
   - DO NOT rename, summarize, or merge sections.
   - If paper has `4 Methods` with subsections `4.1` and `4.2`, output THREE entries: `4 Methods`, `4.1 ...`, `4.2 ...`.
   - Each entry has EXACTLY `{en, zh, body}` keys.

3. **`body` length & bullets** (see B.0 for the density rationale):

   **Length — SOFT target ~500-1000 字/entry, scaled to the section's own size** (经验约源文 5–15%,中位 ~9%)。**别注水、也别把每个小节齐刷刷压到下限。** 绝对 500-1000 只是给你的量级感,不是硬门:硬校验只有 GARBAGE_FLOOR=120(防垃圾)+ 整篇 thin-tolerance(防截断)+ verify 端的相对源文 WARNING + 引用密度斜坡。

   **NEVER**:
   - Use placeholder text or just repeat the title.
   - Open with `作者认为` / `本节主要讨论` / `本章首先指出` / `作者沿袭` etc.
   - If a section is truly unparseable from the PDF, write `"本节内容在 PDF 中未能定位"` (validator catches as failure for re-prompt).
   - Pad to inflate density — better to be on the lower end (~500) than verbose.

   **Bullet structure — 两条密度斜坡(与引用斜坡同一设计语言,无阈值悬崖)**:
   - **条数(防一坨散文)**:body 每约 200 字 ≥1 条 bullet(任意级)—— N 字需 ≥ `N//200` 条。**<200 字的短节可纯散文**,不强制分点。
   - **深度(防一堆平铺一级)**:body 每约 400 字 +1 级最低嵌套、**封顶三级** —— **≥800 字至少二级**(`^    - `)、**≥1200 字至少三级**(`^        - `)。天花板 = 3 就是"主要基于三级"。
   - **凡原文是分点/列举的内容,必须逐点换行成 bullet,绝不压成一段连续文字**;原文分到第几层,就嵌到第几层(封顶规则见下)。
   - 逐字引用另走**密度斜坡**:body 每约 500 字一条、从 600 字起 —— N 字需 ≥ `max(0, 1+(N-600)//500)` 条 `「verbatim」（p.N）`(600–1099→1,1100–1599→2,1600–2099→3…)。
   - **三级触发(内容驱动,与字数正交)**:任一二级 bullet 含 ≥3 条 `（p.N）` → 必须拆三级(`^        - ` 8-space-indented),每引用一叶。**No exception**。
   - **第四级 = 唯一破例**:深度硬斜坡封顶三级,validator 不会硬要求四级。**仅当原文自己有第四层并列编号**(`a/b/c`、`i/ii/iii`、`①②③` 等)时,为忠实还原原文结构才下探到四级(`^            - ` 12-space-indented),且四级叶**必须以该编号开头**(`a. …` / `i. …` / `① …`)。**禁止为凑细人为造第四级**:
     - ✅ 对:原文写「控制变量分三类:(a) 族群 (b) 人口学 (c) 区域」→ 在三级 bullet 下开三条四级 `            - a. 族群…` / `            - b. 人口学…` / `            - c. 区域…`。
     - ❌ 错:把「这表明…」「由此可见…」「因此…」这类**你自己的推论或解释**下沉成四级。推论应留在上级 bullet 的句子里,不另起一级 —— 否则就是凑级(verify 端会以 `D.fourth_level_no_label` 软提示标出)。
   - **缩进硬规则**:每深一级 **+4 空格**(4/8/12/16…),渲染按 `缩进÷4` 算层级;用非 4 倍数缩进会层级错乱。

   **Soft target counts** (not validator-enforced):
   - 顶层 bullet 数和子点数**随原文的分点结构走** —— 别人为压浅,也别凑数注水。
   - 3-8 inline quotes (`「verbatim」（p.N）`).

   **Three common errors must be avoided**:

   **Error A: dash 后只挂一句结论，戛然而止**
   - ❌ `- 实验显示 treatment 增加了支持率。`
   - ✅ dash 后接续多句论证段落，bullet 是"小节标题 + 接续段落"结构

   **Error B: N 项内容压在一行用顿号/分号**
   - ❌ `- 作者用了三种方法：DiD、IV、合成控制。`
   - ✅ 把 N 项展开成 N 个 sub-bullet，每项附上具体数据/案例/页码

   **Error C: 多文献塞一个 sub-bullet (NEW)**
   - ❌ `    - 多研究支持。Ashforth (1996) 说 X (p.4)。Dovidio (2009) 说 Y (p.4)。Haslam (2003) 说 Z (p.4)。`
   - ✅ 拆 3 级:
     ```
     - 上位认同减少偏见
         - 多文献实证支持
             - Ashforth & Mael (1996): 「a strong organizational identity unifies employees｜...」(p.4)
             - Dovidio et al. (2009): 「A common ingroup identity can be achieved by increasing salience｜...」(p.4)
             - Haslam et al. (2003): 「people engage in a process of self-stereotyping｜...」(p.4)
     ```

   **Format**: 核心论点 `**bold**` 高亮；关键概念用中文角引号 `「」` 包裹.

   **Inline 原文引用（嵌进 bullet 内容中，不要独立成行）**:
   - **铁律：原文是什么语言，`「」` 内就保留什么语言的原文**。NEVER 把英文原文"翻译/总结"成中文放进 `「」` 内当作引用.
   - 中文原文（简体/繁体均可）: `「verbatim 原文」（p.N）` — 不加翻译.
   - 英文/外文原文 — **强制 `｜简体中文翻译`**:
     - 只要 `「」` 内含 3+ 个 ASCII 字母，**必须**用全角竖线 `｜` 隔开并补上简体中文翻译.
     - 正例: `「audience costs｜观众成本」（p.583）`
     - 长句正例: `「democratic leaders incur audience costs when they back down from public threats｜民主领导人在公开退让威胁时承担观众成本」（p.583）`
     - ❌ 反例: `「the rise of nationalism」（p.19）` — 缺译文
   - 引文后必须紧跟 `（p.N）` 页码（半/全角括号都可）.
   - **NO top-level `quotes[]` array** — 引用全部 inline 嵌入 body 内.

   **For English-dominant book sources** (type=book or book_chapter where source is English-dominant): if a chapter has ≥5 inline quotes, **at least one must contain English text** (not all Chinese paraphrase) — Python checks this via `source_is_english` heuristic.

4. **`synthesis` is ARRAY of OBJECTS with EXACTLY {label, items}**:
   - `label`: EXACTLY one of `核心贡献`, `关键发现`, `方法亮点`. NO other labels.
   - `items`: array of 简体中文 sentences with CONCRETE content. NO length cap.
   - REQUIRED order: `核心贡献`, `关键发现`, `方法亮点` — all three must appear.
   - DO NOT include `主要局限`, `对XX研究的启示`, `延伸阅读`, etc.
   - **Items MUST be specific, not vague**.

   For type=book per-chapter calls, **synthesis is NOT in your output** (Python aggregates from all chapter bodies via a separate synthesis-pass LLM call).

5. **`title` / `title_zh` / chapter `{en, zh}` 字段填法**:

   | 原文语言 | `en` / `title` 字段 | `zh` / `title_zh` 字段 |
   |---|---|---|
   | 英文（或日文、其他外文） | 原文字符 | **翻译成简体中文** |
   | **中文（繁/简任一种）** | **原文字符（一字不改）** | **留空字符串 `""`** |

   - `en` = **永远保留原文真实字符**（繁/简一字不动）.
   - `zh` = 只在外文源时填; 中文源直接留空 `""`.
   - 渲染层规则: `zh` 空 → 只显示 `en`; `zh` 非空 → 显示 `en` 主标题 + `zh` 副标题.

   ❌ 反例: 原文写「摘要」, `en` 写 "Abstract" — 错; 原文写「導論」, `en` 写 "Introduction" — 错.

6. **Math notation**: `Y_i`, `tau_post` underscore style (NOT subscript Unicode). Use `**bold**` for key variables / effect sizes / thresholds.

7. **No top-level `quotes` array** — 引用全部 inline 嵌入 body 内部 (rule 3). Schema 不含 `quotes` 字段.

8. **JSON safety**: inside body/items fields, escape `"` as `\"` or substitute `「」`. Validate with `json.loads` BEFORE writing.

## B.4 Validation before write (MANDATORY)

### B.4.1 Hard floor — MECHANICALLY checked by `summarize.py:validate_summary()`

If any of these fails, the write is rejected and feedback-loop retry kicks in (up to 3 attempts).

**Schema shape (mechanical)** — applies to ALL types unless noted:
- Root must be a dict containing all of: `title`, `title_zh`, `authors`, `journal`, `year`, `tags`, `chapters`, `synthesis`.
  - **Exception**: for type=book per-chapter calls, output is one chapter object `{en, zh, body, subsections}` (NOT the full schema).
- `title_zh` must be a string (may be `""` for Chinese-source).
- `chapters` is a non-empty list. Each entry MUST have at least `{en, zh, body}`; `body` non-empty.
- For type=book, each `chapters[]` entry MUST ALSO have `subsections`: non-empty list of `{en, zh, body}` entries (the chapter's sub-sections at 500-1000 字 each). For other types, `subsections` MUST be absent (or empty).
- No body may contain the placeholder string `"本节内容在 PDF 中未能定位"`.
- `synthesis` is a list of exactly 3 items in order `[核心贡献, 关键发现, 方法亮点]`; each `items` non-empty. (Skipped for per-chapter book mode — Python runs synthesis pass after aggregation.)

**Bullet structure (statistical, length-triggered, two density ramps)** — mechanically checked:
- **条数**: body 每约 200 字 ≥1 条 bullet(任意级),`required_bullets()` = `N//200`。
- **深度**: 每约 400 字 +1 级最低嵌套、封顶三级,`required_depth()` = `min(3, N//400)`(实际加严:≥800字→二级、≥1200字→三级)。
- 二级 bullet 含 ≥3 `（p.N）` → 必须拆三级(已有规则)。四级仅在原文有第四层结构时使用,不在硬校验内。

**Inline quote count (statistical, content-length triggered)**:
- Inline `「verbatim」（p.N）` quotes follow a DENSITY RAMP (≈ one per 500 chars from 600), replacing the old single ≥800→≥3 gate (a threshold cliff): N chars → ≥ `max(0, 1+(N-600)//500)` quotes (600–1099→1, 1100–1599→2, 1600–2099→3…). Mechanically checked by `summarize.required_quotes()`.

**English quote bilingual rule (mechanical, no length threshold)**:
- Any `「…」` quote whose content has 3+ consecutive ASCII letters MUST include `｜简体中文翻译`. Pure-English `「english」（p.N）` without `｜` is rejected.

**Anti-paraphrase rule (book/book_chapter with English-dominant source only)**:
- If source detected English-dominant AND chapter has ≥5 quotes AND zero quotes contain English → reject (paraphrase suspect).

**Narrative simplified-Chinese (mechanical)**:
- Narrative outside `「」` quotes (sample: `title_zh` + first 500 chars of chapter[0].body) must contain <3 traditional characters. Content inside `「」` may keep 繁体.

### B.4.2 Soft floor — checked only by LLM self-discipline

The validator does NOT catch these — they're still MUST per B.3.

- **Body length per B.0 type table** — validator only checks bullet/quote thresholds, not absolute length.
- Bullet/quote counts within type's soft target ranges.
- Anti-placeholder phrasing.
- `synthesis.items` with CONCRETE content.
- `chapters` follows actual TOC, `en` verbatim.
- `title_zh` correctly filled per rule 5.

### B.4.3 Execution protocol

1. Generate JSON as string.
2. Write to a temp file.
3. Run via Bash: `python -c "import json; json.load(open(r'<temp_path>','r',encoding='utf-8'))"`
4. If parse fails: fix unescaped `"` inside body fields (replace with `「」` or `\"`).
5. Re-read B.4.1 against your output. Any uncertainty → rewrite the offending field.

DO NOT write to `output_path` until validation passes.

## B.5 Forbidden behaviors

- Writing prose to the user explaining what you did.
- Producing markdown fences around the JSON.
- Inventing page numbers or quoting sentences not in the source.
- Using traditional Chinese characters in narrative (`「」` verbatim quotes may keep 繁体).
- Merging, renaming, or skipping chapters.
- Adding synthesis labels beyond the three allowed.
- Writing a partial / placeholder summary on failure.
- **Using a straight double-quote (`"`) ANYWHERE inside a `body`/`en`/`zh` string value.** A raw `"` inside body text (e.g. quoting code tokens or model names: `指定（"mnl", "mixl"）`) closes the JSON string early and corrupts the whole object. For inline code / literals / quoted terms use 「」 or a backtick (`` ` ``) — e.g. write `指定（「mnl」「mixl」）` or `指定（\`mnl\`, \`mixl\`）`, never `指定（"mnl"）`. (This is the #1 cause of `json.loads` failures on methods/software papers.)

"""#
}
