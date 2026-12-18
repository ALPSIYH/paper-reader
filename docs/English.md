# Paper Reader

**Start a paper on your Mac. Pick up the next paragraph on your commute.**

[Source release 1.3.3](https://github.com/ALPSIYH/paper-reader/releases/tag/v1.3.3) · [中文](../README.md) · [Build and test](Development.md)

<p align="center">
  <img src="desk.png" width="30%" alt="Reading history and recent papers">
  <img src="library.png" width="30%" alt="A two-paper sample library">
  <img src="reading.png" width="30%" alt="An English passage paired with its Chinese translation">
</p>

Screen a stack of papers with short summaries. Read a key passage in English and Chinese, then switch to the original PDF to check a number or annotate a table. Listen by paragraph when you leave your desk. Group related papers by topic and compare their methods and findings.

The screenshots use fictional papers and sample reading history on an iPhone simulator. The interface is primarily in Chinese. Mac and iPhone share two Swift packages, ReaderCore and ReaderSync.

This is a personal source release for people who want to build it themselves. Updates follow personal use, with no fixed schedule.

## Try the bundled demo

Open `ios/PaperReader.xcodeproj` in Xcode with the iOS 27 SDK. Select **PaperReader-Demo** and an iOS 27 simulator. Run the Debug build. Tap 文献库 (Library) and choose the sample with the bilingual manuscript. No API key is needed. Switch to the **PaperReader** scheme for regular use. Choose a unique bundle identifier and your own signing team for a physical device.

## Build for Mac

On macOS 26 or later with Xcode installed, run `zsh macnative/build.sh` at the repository root. Open the locally signed app next to the ZIP printed at the end. Use ⌘O to import a PDF, or select a PDF folder in settings. The app stores its database under `~/Library/Application Support/PaperReader-Open`.

## Sync and data

A regular PDF folder works for local reading. Optional sync requires a shared, structured Paper Library with consistent paper IDs on both devices. See the [sample layout](../ios/Resources/DemoLibrary). Choose a separate, private iCloud Drive parent folder on the Mac and select its `PaperReader-Open-Sync` child folder on iOS. Check a sample annotation in both directions before using your own library.

Sync may write notes, highlights, questions, project records and optionally manuscripts or audio to iCloud. The sync switch excludes original PDFs and service credentials. Storing a separate library in iCloud Drive can still upload the PDFs in it. Keep backups and keep personal files out of this repository.

Online recognition, translation, summaries, speech and Q&A can send content to providers you configure and incur charges. Feed refreshes contact external sites. Check scans, figures and numbers against the original document.

[Build and test commands](Development.md) · [MIT license](../LICENSE) · [Third-party notices](../ThirdParty/NOTICES.txt)
