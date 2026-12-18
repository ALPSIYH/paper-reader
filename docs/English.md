# Paper Reader

**Follow a sentence back to the original figure. Compare three papers in one table.**

[Source release 1.3.3](https://github.com/ALPSIYH/paper-reader/releases/tag/v1.3.3) · [Download the sample library](https://github.com/ALPSIYH/paper-reader/releases/download/v1.3.3/Dawn-Notes.zip) · [中文](../README.md) · [Build and test](Development.md)

A blackbird sang outside a tram depot at 4:52. A recorder across the canal picked up the first song at 5:00. **Can we say that streetlights made the birds sing eight minutes earlier?**

![The Mac app shows three papers on the left, the highlighted bilingual passage in the center and notes linked to the text on the right.](screens/mac-notes.png)

*Paper Reader on macOS. The interface is primarily in Chinese. All three articles, figures and notes are fictional.*

## Check the eight minutes

In the bilingual manuscript, find *Eight minutes earlier*. Click **p. 2** in the margin to open Figure 1 in the original PDF. The differences across six pairs of streets range from five to eleven minutes. The next line adds a complication. Delivery vans reached the brighter streets earlier, too.

![The original PDF in the Mac app, with a bar for each pair of streets and a line at the mean.](screens/mac-figure.png)

<details>
<summary><strong>See the exact passage and its page marker</strong></summary>

![The matching passage with a page marker, highlight and question.](screens/mac-eight.png)

Page links require a manuscript with page markers. You can also switch to the PDF with ⌘2 and back to the text with ⌘1.

</details>

What if the lights changed on the *same* street? What if only the noise in a recording changed? Collect the three studies in a topic and open **对照表** to see what each measured.

<details>
<summary><strong>Compare the papers · Eight minutes, two minutes and twelve seconds</strong></summary>

![Mac comparison table with sample sizes, designs, effect sizes, page references and scope.](screens/mac-compare.png)

- **Eight minutes** separated the recordings on paired streets. Traffic and lighting both varied.
- **Two minutes** was the average delay when researchers dimmed the lamps on a different set of streets.
- **Twelve seconds** separated median button presses in the loudest and quietest mixes of the same recording.

The first study found an eight-minute gap in *recorded* birdsong. These comparisons cannot tell us how much of that gap came from the lights.

The table reads existing claim records. This sample includes hand-written records for all three papers. A folder of raw PDFs alone will not populate these columns. [View the CSV](Dawn-Notes/comparison.csv)

</details>

[Explore the three papers](Dawn-Notes) · [Read the original PDF](Dawn-Notes/papers/dawn_light/pdfs/original.pdf) · [Download Dawn Notes](https://github.com/ALPSIYH/paper-reader/releases/download/v1.3.3/Dawn-Notes.zip)

<details>
<summary><strong>Back at the Mac · Find a paper by the day you opened it</strong></summary>

![A week of simulated reading history on the Mac Reading Desk.](screens/mac-desk.png)

Click a bar to see the papers you opened that day. Press ⇧⌘J to search highlights and notes, then return to the passage you marked. The Reading Desk keeps activity history on this device. Foreground reading time is an estimate and you can turn timing off.

</details>

## Start listening from a sentence

In the iPhone **文本** view, touch and hold a word. If you see only selection handles, tap the selected text. Choose **从这一句开始朗读** to start there. On Mac, right-click a word to start from its sentence, or the blank space in a paragraph to start from that paragraph.

<p align="center">
  <img src="screens/iphone-library.png" width="30%" alt="The three fictional papers on an iPhone simulator">
  <img src="screens/iphone-text.png" width="30%" alt="Before the First Tram in English and Chinese">
  <img src="screens/iphone-speech.png" width="30%" alt="The selection menu offering narration from the selected sentence">
</p>

**Reading and playback have separate bookmarks.** With sync enabled and the matching manuscript on both devices, you can return to a reading paragraph. Play resumes the audio bookmark or starts from the beginning. PDF positions are page numbers. Starting from a selected sentence requires the text manuscript. Cached audio can be reused when settings and content match. Missing segments may incur synthesis charges.

The screenshots show the Mac app and an iPhone simulator using the same sample material. They do not demonstrate a live iCloud transfer.

This is a personal source release for people who want to build it themselves. Updates follow personal use, with no fixed schedule.

## Build for Mac

On macOS 26 or later with Xcode installed, run `zsh macnative/build.sh` at the repository root. Open the locally signed app next to the ZIP printed at the end. Use ⌘O to import a PDF, or select a PDF folder in settings. The app stores its database under `~/Library/Application Support/PaperReader-Open`.

To reproduce the example, unzip [Dawn Notes](https://github.com/ALPSIYH/paper-reader/releases/download/v1.3.3/Dawn-Notes.zip). Choose the folder containing `papers` via **选择 Paper Library…** and restart the app. [Step-by-step guide](Dawn-Notes)

## iPhone and iPad

Open `ios/PaperReader.xcodeproj` in Xcode with the iOS 27 SDK. Select **PaperReader-Demo** and an iOS 27 simulator. Run the Debug build. Tap 文献库 (Library) and choose the sample with the bilingual manuscript. The bundled Debug demo has two introductory papers and works without an API key. Dawn Notes is a separate download. To open the three papers pictured here, use the **PaperReader** scheme, tap **连接书库…** on first launch and select the unzipped **Dawn-Notes** folder. Choose a unique bundle identifier and your own signing team for a physical device.

## Sync and data

The Mac and iOS apps share [ReaderCore](../swiftcore/ReaderCore) and [ReaderSync](../swiftcore/ReaderSync). A regular PDF folder works for local reading. Optional sync requires a shared, structured Paper Library with consistent paper IDs on both devices. See the [sample layout](../ios/Resources/DemoLibrary). Choose a separate, private iCloud Drive parent folder on the Mac and select its `PaperReader-Open-Sync` child folder on iOS. Check a sample annotation in both directions before using your own library.

Sync may write notes, highlights, questions, project records and optionally manuscripts or audio to iCloud. The sync switch excludes original PDFs and service credentials. Storing a separate library in iCloud Drive can still upload the PDFs in it. Keep backups and keep personal files out of this repository.

Online recognition, translation, summaries, speech and Q&A can send content to providers you configure and incur charges. Feed refreshes contact external sites. Check scans, figures and numbers against the original document.

[Build and test commands](Development.md) · [MIT license](../LICENSE) · [Third-party notices](../ThirdParty/NOTICES.txt)
