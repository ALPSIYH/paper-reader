# 文献阅读器 · Paper Reader

在 Mac 上整理文献、对照 PDF 做笔记，出门后用 iPhone 接着读或听。支持双语阅读稿、段落朗读、PDF 批注、文献筛选和研究项目。

A bilingual research reader for macOS and iOS. Read PDFs, annotate papers and listen to bilingual manuscripts. The interface is primarily in Chinese. [English setup guide](docs/English.md)

<p align="center">
  <img src="docs/desk.png" width="30%" alt="阅读桌，最近七天的阅读足迹与最近阅读">
  <img src="docs/library.png" width="30%" alt="文献库，显示演示文献、进度和离线状态">
  <img src="docs/reading.png" width="30%" alt="同一篇演示文献的英文原文和中文译文">
</p>

上图来自 iPhone 模拟器。文献和阅读记录均为演示数据。

**1.3.3 个人项目源码快照** · [下载源码](https://github.com/ALPSIYH/paper-reader/releases/tag/v1.3.3) · [Mac 使用说明](macnative/ReaderGuide.txt) · [编译与测试](docs/Development.md)

这个仓库供自行构建、使用和修改。更新按个人需求进行，没有固定维护或技术支持计划。没有预签名的应用、内置的付费账户或研究资料。

## 第一次试用

推荐先用内置演示书库，或导入一个本地 PDF。查看原文和已有的双语稿无需 API 密钥。

### iPhone 和 iPad

在装有 iOS 27 SDK 的 Xcode 中打开 [PaperReader.xcodeproj](ios/PaperReader.xcodeproj)。选择 **PaperReader-Demo** 和一台 iOS 27 模拟器，按 ⌘R。点「文献库」，打开「让阅读在设备之间继续」，切换文字和 PDF。演示模式仅在 Debug 构建中生效。

日常使用请选择 **PaperReader**。真机运行需要在 Signing & Capabilities 选择自己的开发团队和唯一的 Bundle Identifier。手机最低系统为 iOS 或 iPadOS 27。

### Mac

需要 macOS 26 或更新版本，以及完整安装的 Xcode。在仓库根目录执行

```sh
zsh macnative/build.sh
```

脚本在本机构建和签名，自动执行安装检查，最后打印 ZIP 路径。在相同目录打开「文献阅读器 Open.app」，按 ⌘O 导入 PDF，选择「只导入原件」。也可在「设置 → 文件与数据」选择普通 PDF 文件夹，按提示重启。

开源版使用独立的应用标识、钥匙串服务和本机目录 `~/Library/Application Support/PaperReader-Open`。构建脚本不会覆盖已安装的应用。

## 阅读与研究

- **阅读桌** 记录本机足迹和阅读时长，最近阅读可以回到上次的位置。
- **文献库** 可组合标签、年份、研究方法和项目条件。打开文献后可切换题录、目录、笔记和问答。
- **阅读页** 支持 PDF、双语稿、速读稿、朗读和段落定位。扫描件的双栏顺序、统计量及脚注仍需对照原文核实。
- **研究** 可用主题与项目组织文献，维护进展、综述、对照表和订阅。部分检索和引用功能依赖可选的 Paper Library 索引。

## 两端同步

同步默认关闭。普通 PDF 文件夹适合单机阅读，**跨设备同步需要两端连接同一份结构化 Paper Library**。可查看[示例目录](ios/Resources/DemoLibrary)，每篇文献有固定目录名、题录文件和 PDF。将书库放入云盘会使其中的原文随云盘同步。

1. 两端先选择同一份书库，确认能打开相同文献。
2. Mac 在「设置 → 同步」选择个人 iCloud 云盘中的一个独立父目录。应用会在其中创建 `PaperReader-Open-Sync`。
3. 手机上在「设置 → 同步 → 连接 Mac」选择刚创建的子目录。等待下载后，分别执行「立即同步」。给演示文献加一条笔记，再从另一台设备核对。

同步目录可以包含进度、高亮、笔记、PDF 批注、问答、清单、研究资料等。阅读稿和音频可按需共享。原始 PDF、单机私人导入和 API 密钥不会由此开关写入同步目录。不要把同步目录公开或放入代码仓库。合并重要资料前请先备份。

## 联网、费用与隐私

模型和语音服务由使用者自行配置。在线 OCR 可能发送页面图像，翻译、速读、朗读和问答可能发送文献内容或提问，语音输入可能发送录音。订阅刷新会访问外部站点。服务商可能留存数据并计费，请勿发送未经许可的材料。

Mac 版的付费服务需在「设置 → 通用」为本次运行开启。手机端单独管理密钥和服务设置。问答中的远程图片需主动点开，避免在查看回答时自动访问外部图片地址。

## 许可

自有代码按 [MIT](LICENSE) 发布。思源宋体采用 [SIL OFL 1.1](ThirdParty/SourceHanSerif.LICENSE.txt)，OpenCC 转换字典采用 [Apache 2.0](ThirdParty/OpenCC.LICENSE.txt)。[第三方来源及改动](ThirdParty/NOTICES.txt)
