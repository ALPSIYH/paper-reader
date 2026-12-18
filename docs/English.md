# Paper Reader 1.3.3

[中文说明与界面截图](../README.md)

Paper Reader is a personal reading app for academic PDFs on macOS, iPhone and iPad. It combines original PDFs, English–Chinese manuscripts, speech, annotations, reading history and project notes. Most controls are in Chinese.

This is a source snapshot. Updates follow personal use, with no scheduled releases or support commitment.

## Try the bundled demo

Open `ios/PaperReader.xcodeproj` in Xcode with the iOS 27 SDK. Select **PaperReader-Demo** and an iOS 27 simulator. Run the Debug build. Tap 文献库 (Library) and choose the sample with the bilingual manuscript. No API key is needed. Switch to the **PaperReader** scheme for regular use. Choose a unique bundle identifier and your own signing team for a physical device.

## Build for Mac

On macOS 26 or later with Xcode installed, run `zsh macnative/build.sh` at the repository root. Open the locally signed app next to the ZIP printed at the end. Use ⌘O to import a PDF, or select a PDF folder in settings. The app stores its database under `~/Library/Application Support/PaperReader-Open`.

## Sync and data

A regular PDF folder works for local reading. Optional sync requires a shared, structured Paper Library with consistent paper IDs on both devices. See the [sample layout](../ios/Resources/DemoLibrary). Choose a separate, private iCloud Drive parent folder on the Mac and select its `PaperReader-Open-Sync` child folder on iOS. Check a sample annotation in both directions before using your own library.

Sync may write notes, highlights, questions, project records and optionally manuscripts or audio to iCloud. The sync switch excludes original PDFs and service credentials. Storing a separate library in iCloud Drive can still upload the PDFs in it. Keep backups and keep personal files out of this repository.

Online recognition, translation, summaries, speech and Q&A can send content to providers you configure and incur charges. Feed refreshes contact external sites. Check scans, figures and numbers against the original document.

[Build and test commands](Development.md) · [MIT license](../LICENSE) · [Third-party notices](../ThirdParty/NOTICES.txt)
