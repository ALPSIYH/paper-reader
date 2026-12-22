# Paper Reader

**An open-source app for organizing papers, planning research, translating articles and reading them in English and Chinese.**

macOS · iOS · iPadOS · Swift · MIT

[Source release 1.4.0](https://github.com/ALPSIYH/paper-reader/releases/tag/v1.4.0) · [Sample library](https://github.com/ALPSIYH/paper-reader/releases/download/v1.4.0/Dawn-Notes.zip) · [中文](../README.md) · [Build and test](Development.md)

- **Journal inbox** — Check journals on demand, review abstracts, and add selected records to a project.
- **Library** — Import PDFs, group papers by topic or project, and filter by year, tag or research method.
- **Research projects** — Write a research plan, link topics, set a target journal and keep a dated progress log.
- **Translation and reading** — Translate English papers into Chinese and read each paragraph with its translation. Highlight passages, take notes, open the original PDF or start narration from a sentence.
- **Literature reviews** — Draft a review by topic, compare samples, methods and findings across papers, and export the table as CSV.

![Papers in a topic, bilingual text and notes linked to passages in the Mac app.](screens/mac-notes.png)

*The interface is primarily in Chinese. Screenshots use fictional papers and sample records.*

## Journal inbox

Add a journal in 收件箱 → 管理来源. Enter its print and online ISSNs together, separated by a comma. Choose 立即更新 to check Crossref by publication date, online publication date and registration date. The app groups matching DOIs and records which queries finished, so you can retry incomplete journals.

On Mac, review the list and abstract side by side, focus on a single article or browse by journal. On iPhone, tap a title to open the abstract and any existing translation. Revisit an earlier list by the day you received it, or add a record to a project before you have the PDF.

Choose 只补查摘要 to look up missing abstracts in the inbox and its history. Depending on the journal and DOI, the app checks Crossref, OpenAlex, supported publisher feeds and public abstract pages. It checks the DOI, title and text before filling a blank. Existing abstracts and translations stay in place. This action leaves journal search dates alone and runs without downloading PDFs or calling a translation service.

## Topics and projects

A topic groups papers about a research question. A project can link several topics and hold a research plan and progress log.

The model drafts reviews from existing abstracts, summary points and claims. Comparison tables use the claims recorded for each paper. If you only have PDFs, prepare those records first.

<details>
<summary><strong>Sample library · Comparison table and source figures</strong></summary>

The [sample library](Dawn-Notes) includes three fictional papers, bilingual manuscripts and hand-written claims. Open **对照表** in a topic to compare sample sizes, study designs, effect sizes and scope. [View the CSV](Dawn-Notes/comparison.csv)

![Mac comparison table](screens/mac-compare.png)

When a manuscript has page markers, click a page number to see the original figure. In *Before the First Tram*, click **p. 2** to open Figure 1. [View the PDF](Dawn-Notes/papers/dawn_light/pdfs/original.pdf)

![The passage with its page marker](screens/mac-eight.png)

![Figure 1 on the second page of the PDF](screens/mac-figure.png)

</details>

<details>
<summary><strong>Mac Reading Desk · History, progress and notes</strong></summary>

![A week of simulated reading history on the Mac Reading Desk](screens/mac-desk.png)

Click a date to see the papers you opened that day. Press ⇧⌘J to search highlights and notes and return to a passage. The Reading Desk stores activity history on this device. You can turn off the estimate of time spent reading in the foreground.

</details>

## Reading on iPhone

<p align="center">
  <img src="screens/iphone-library.png" width="30%" alt="Library on an iPhone simulator">
  <img src="screens/iphone-text.png" width="30%" alt="A bilingual manuscript">
  <img src="screens/iphone-speech.png" width="30%" alt="Narration and highlighting in the text selection menu">
</p>

<details>
<summary><strong>Starting narration and resuming playback</strong></summary>

In the iPhone **文本** view, touch and hold a word, tap the selection and choose **从这一句开始朗读**. On Mac, right-click a word to start from its sentence or the blank space in a paragraph to start from that paragraph.

Reading and playback have separate bookmarks. With sync enabled and the matching manuscript on both devices, you can return to a reading paragraph. PDF positions are page numbers. Play resumes the audio bookmark or starts from the beginning. Missing audio segments may incur synthesis charges.

</details>

This is a personal source release for people who want to build it themselves. Updates follow personal use, with no fixed schedule.

## Build for Mac

On macOS 26 or later with Xcode installed, run `zsh macnative/build.sh` at the repository root. Open the locally signed app next to the ZIP printed at the end. Use ⌘O to import a PDF, or select a PDF folder in settings. The app stores its database under `~/Library/Application Support/PaperReader-Open`.

To reproduce the example, unzip [Dawn Notes](https://github.com/ALPSIYH/paper-reader/releases/download/v1.4.0/Dawn-Notes.zip). Choose the folder containing `papers` via **选择 Paper Library…** and restart the app. [Step-by-step guide](Dawn-Notes)

## iPhone and iPad

Open `ios/PaperReader.xcodeproj` in Xcode with the iOS 27 SDK. Select **PaperReader-Demo** and an iOS 27 simulator. Run the Debug build. Tap 文献库 (Library) and choose the sample with the bilingual manuscript. The bundled Debug demo has two introductory papers and works without an API key. Dawn Notes is a separate download. To open the three papers pictured here, use the **PaperReader** scheme, tap **连接书库…** on first launch and select the unzipped **Dawn-Notes** folder. Choose a unique bundle identifier and your own signing team for a physical device.

## Sync and data

The Mac and iOS apps share [ReaderCore](../swiftcore/ReaderCore) and [ReaderSync](../swiftcore/ReaderSync). A regular PDF folder works for local reading. Optional sync requires a shared, structured Paper Library with consistent paper IDs on both devices. See the [sample layout](../ios/Resources/DemoLibrary). Choose a separate, private iCloud Drive parent folder on the Mac and select its `PaperReader-Open-Sync` child folder on iOS. Check a sample annotation in both directions before using your own library.

Sync may write notes, highlights, questions, project records, inbox metadata, abstracts, screening decisions and optionally manuscripts or audio to iCloud. The sync switch excludes original PDFs and service credentials. Storing a separate library in iCloud Drive can still upload the PDFs in it. Keep backups and keep personal files out of this repository.

Online recognition, translation, summaries, speech and Q&A can send content to providers you configure and incur charges. Manual inbox updates and abstract lookups send relevant journal identifiers, search terms or DOIs to external services. Check scans, figures and numbers against the original document.

[Build and test commands](Development.md) · [MIT license](../LICENSE) · [Third-party notices](../ThirdParty/NOTICES.txt)
