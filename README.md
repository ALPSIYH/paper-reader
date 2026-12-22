<p align="center"><img src="ios/Design/AppIcon-SI.png" width="70" alt=""></p>
<h1 align="center">Paper Reader · 文献阅读器</h1>
<p align="center"><strong>一款用于整理文献、建立研究计划、翻译和阅读论文的开源工具。</strong></p>
<p align="center">macOS　·　iOS　·　iPadOS　　|　　Swift　·　MIT</p>
<p align="center"><a href="https://github.com/ALPSIYH/paper-reader/releases/tag/v1.4.0">获取源码 1.4.0</a>　·　<a href="https://github.com/ALPSIYH/paper-reader/releases/download/v1.4.0/Dawn-Notes.zip">下载演示书库</a>　·　<a href="macnative/ReaderGuide.txt">Mac 使用说明</a>　·　<a href="docs/Development.md">编译与测试</a>　·　<a href="docs/English.md">English</a></p>

- **期刊收件箱**　手动查新，按刊筛选论文，补查缺失的英文摘要，把选中的题录加入项目。
- **文献整理**　导入 PDF，按主题和项目归类，用年份、标签和研究方法筛选文献。
- **研究计划**　新建项目，写下研究计划，关联文献主题，设置目标期刊并记录进展。
- **翻译与阅读**　将英文论文译成中文，逐段对照原文和译文。阅读时可以高亮、记笔记、查看原始 PDF 或选句朗读。
- **文献汇整**　按主题生成文献综述，用对照表比较各篇的样本量、证据类型和结果，支持导出 CSV。

![Mac 版左侧是同一主题的文献，中间是中英对照稿，右侧是与原文关联的笔记。](docs/screens/mac-notes.png)

<p align="center"><sub>Mac 版 · 主题文献、双语阅读稿与笔记。截图使用虚构文献和示例记录。</sub></p>

## 期刊收件箱

在「收件箱」的「管理来源」里添加期刊。印刷版和电子版的 ISSN 可以放在一起，用逗号隔开。点「立即更新」后，应用分别按出版、在线发表和登记日期查询 Crossref，再按 DOI 合并。遇到限流时，可以从更新记录继续补查未完成的部分。

Mac 可以并排看清单和摘要，也可以切到「专注」或「按刊」。手机上先浏览原题，点开文章再看原摘要和已有译文。把文章标为「想读」「稍后」或「略过」，以后可以按收录日期回到当时的清单。「加入项目」先保存题录，有唯一匹配的 DOI 时关联书库中的文献。

选择「只补查摘要」会检查历史记录里的空白，按刊源和 DOI 查询 Crossref、OpenAlex、支持的期刊 RSS 或出版方摘要页。应用核对题名、DOI 和文本完整性，只填空白，保留已有译文。未能核实的内容留待下次补查。这个操作不会下载 PDF、调用付费翻译或推进期刊检索日期。

## 主题与项目

用「主题」收集讨论同一问题的论文。一个研究项目可以关联多个主题。你可以在项目的「备忘与计划」中写下研究安排，在「进展记录」里按日期记录完成的工作。

生成综述时，模型读取书库里已有的摘要、要点和论断。对照表的基础列取自各篇的论断记录。只导入 PDF 时，需要先准备这些资料。

<details>
<summary><strong>演示书库 · 查看三篇文献的对照表与原始图表</strong></summary>

[演示书库](docs/Dawn-Notes)包含三篇虚构论文、双语稿和手工整理的论断记录。在主题页点「对照表」，可以查看各篇的样本量、证据类型、效应量和适用范围。[查看导出的 CSV](docs/Dawn-Notes/comparison.csv)

![Mac 主题对照表](docs/screens/mac-compare.png)

阅读稿带有页码标记时，点页边的页码可以回到 PDF 对应页。以《第一班电车之前》为例，点 **p. 2** 即可查看图 1。[打开示例 PDF](docs/Dawn-Notes/papers/dawn_light/pdfs/original.pdf)

![带页码标记和高亮的双语稿](docs/screens/mac-eight.png)

![Mac 阅读器显示原始 PDF 第 2 页的图表](docs/screens/mac-figure.png)

</details>

<details>
<summary><strong>Mac 阅读桌 · 阅读记录、进度与摘记</strong></summary>

![Mac 阅读桌的七天活动图、时段钟和阅读进度，使用模拟记录。](docs/screens/mac-desk.png)

点图表中的日期可查看当天打开的论文。按 ⇧⌘J 搜索笔记和高亮，点搜索结果可回到对应段落。阅读足迹保存在本机，时长按前台活动估算，可在「阅读节奏」里关闭计时。

</details>

## iPhone 阅读界面

<p align="center">
  <img src="docs/screens/iphone-library.png" width="30%" alt="iPhone 文献库">
  <img src="docs/screens/iphone-text.png" width="30%" alt="中英逐段对照阅读">
  <img src="docs/screens/iphone-speech.png" width="30%" alt="选中文字后的朗读和高亮菜单">
</p>
<p align="center"><sub>iPhone 模拟器 · 文献库、双语正文和选句菜单。</sub></p>

<details>
<summary><strong>选句朗读与播放进度</strong></summary>

在 iPhone 的「文本」中长按选字，轻点选区，选择「从这一句开始朗读」。在 Mac 上右键点文字，选择「从本句开始朗读」。右键点段落内的空白处可选择「从本段开始朗读」。

阅读位置和朗读书签分开保存。两端连接同一份结构化书库、开启同步且都有对应阅读稿时，可以回到上次读的段落。PDF 只同步页码。按播放会沿用朗读书签，没有书签时可能从头开始。缺少匹配的语音缓存时，在线合成可能计费。

</details>

## 第一次试用

**这是需要自行编译的源码版。** 阅读本地 PDF、已有双语稿和这套演示材料均无需 API 密钥。生成新稿和在线朗读可能产生费用。

### Mac

需要 macOS 26 或更新版本，以及完整安装的 Xcode。在仓库根目录执行

```sh
zsh macnative/build.sh
```

脚本在本机构建和签名，自动执行安装检查，最后打印 ZIP 路径。在同一目录打开「文献阅读器 Open.app」。

- **试读截图里的文献**　解压[演示书库](https://github.com/ALPSIYH/paper-reader/releases/download/v1.4.0/Dawn-Notes.zip)，首次引导时点「选择 Paper Library…」，选中包含 `papers` 的 `Dawn-Notes` 文件夹，按提示重启。也可从「设置 → 文件与数据 → 更换书库」进入。
- **读自己的 PDF**　首次引导时可选「稍后再说」。完成引导后按 ⌘O，选择「只导入原件」。也可在「更换书库」中选普通 PDF 文件夹。

开源版使用独立的应用标识、钥匙串服务和本机目录 `~/Library/Application Support/PaperReader-Open`。构建脚本不会覆盖已安装的应用。

### iPhone 和 iPad

在装有 iOS 27 SDK 的 Xcode 中打开 [PaperReader.xcodeproj](ios/PaperReader.xcodeproj)。选择 **PaperReader-Demo** 和一台 iOS 27 模拟器，按 ⌘R。点「文献库」，打开「让阅读在设备之间继续」，切换文字和 PDF。这个 Debug 演示模式内置两篇入门示例。

要打开上图的三篇文献，选 **PaperReader**，首次启动时点「连接书库…」，选择解压后的 `Dawn-Notes` 文件夹。真机运行需要在 Signing & Capabilities 选择自己的开发团队和唯一的 Bundle Identifier。手机最低系统为 iOS 或 iPadOS 27。

## 两端同步

Mac 和 iPhone 共用 [ReaderCore](swiftcore/ReaderCore) 与 [ReaderSync](swiftcore/ReaderSync) 两个 Swift 包。同步默认关闭。普通 PDF 文件夹适合单机阅读，**跨设备同步需要两端连接同一份结构化 Paper Library**。可查看[示例目录](ios/Resources/DemoLibrary)，每篇文献有固定目录名、题录文件和 PDF。将书库放入云盘会使其中的原文随云盘同步。

1. 两端先选择同一份书库，确认能打开相同文献。
2. Mac 在「设置 → 同步」选择个人 iCloud 云盘中的一个独立父目录。应用会在其中创建 `PaperReader-Open-Sync`。
3. 手机上在「设置 → 同步 → 连接 Mac」选择刚创建的子目录。等待下载后，分别执行「立即同步」。给演示文献加一条笔记，再从另一台设备核对。

同步目录可以包含进度、高亮、笔记、PDF 批注、问答、清单、研究资料、收件箱题录与摘要、筛选决定和初筛笔记等。阅读稿和音频可按需共享。原始 PDF、单机私人导入和 API 密钥不会由此开关写入同步目录。不要把同步目录公开或放入代码仓库。合并重要资料前请先备份。

## 联网、费用与隐私

模型和语音服务由使用者自行配置。在线 OCR 可能发送页面图像，翻译、速读、朗读和问答可能发送文献内容或提问，语音输入可能发送录音。手动更新和摘要补查会向相应站点发送刊号、检索词或 DOI。服务商可能留存数据并计费，请勿发送未经许可的材料。

Mac 版的付费服务需在「设置 → 通用」为本次运行开启。手机端单独管理密钥和服务设置。问答中的远程图片需主动点开，避免在查看回答时自动访问外部图片地址。

扫描件请特别核对双栏顺序、统计符号和脚注。部分全文检索与引用功能依赖 Paper Library 索引。

## 项目与许可

这是个人研究工具的源码快照，随自用需求更新，没有固定维护计划。仓库不含私人书库、付费账户或预签名的应用。

自有代码按 [MIT](LICENSE) 发布。思源宋体采用 [SIL OFL 1.1](ThirdParty/SourceHanSerif.LICENSE.txt)，OpenCC 转换字典采用 [Apache 2.0](ThirdParty/OpenCC.LICENSE.txt)。[第三方来源及改动](ThirdParty/NOTICES.txt)

---

**同系列**　[SI Journal Rank](https://github.com/ALPSIYH/journal-rank) 根据本地数据标注期刊分区　·　[Translate DS](https://github.com/ALPSIYH/translate-ds) 逐段翻译网页并保留原文
