<p align="center"><img src="ios/Design/AppIcon-SI.png" width="70" alt=""></p>
<h1 align="center">Paper Reader · 文献阅读器</h1>
<p align="center"><strong>从一句话找到原图，把几篇论文放到同一张表里。</strong></p>
<p align="center">macOS　·　iOS　·　iPadOS　　|　　Swift　·　MIT</p>
<p align="center"><a href="https://github.com/ALPSIYH/paper-reader/releases/tag/v1.3.3">获取源码 1.3.3</a>　·　<a href="https://github.com/ALPSIYH/paper-reader/releases/download/v1.3.3/Dawn-Notes.zip">下载演示书库</a>　·　<a href="macnative/ReaderGuide.txt">Mac 使用说明</a>　·　<a href="docs/Development.md">编译与测试</a>　·　<a href="docs/English.md">English</a></p>

凌晨 4:52，电车库外的乌鸫唱了起来。运河对岸的录音机到了 5:00 才录到第一声。**这就能写成「路灯让鸟早唱了八分钟」吗？**

![Mac 双语阅读。左边是同一主题的三篇文献，中间是逐段对照的原文和译文，右边是带原句的笔记。](docs/screens/mac-notes.png)

<p align="center"><sub>Mac 实际界面 · 《第一班电车之前》等三篇文章、数据和笔记均为虚构演示。</sub></p>

## 这八分钟是怎么算出来的？

在双语稿里标出「早八分钟录到」，点页边的 **p. 2**，直接回到 PDF 的图 1。六对街道的差值从 5 到 11 分钟不等。再往下读一句，送货车也更早开进了亮街。

![Mac 阅读器打开第二页，图 1 逐一列出六对街道的差值，虚线标出平均八分钟。](docs/screens/mac-figure.png)

<details>
<summary><strong>看双语稿里的原句和页码</strong></summary>

![第二节的页边标有 p. 2，原句被高亮，右边记着对同一条街调暗路灯的追问。](docs/screens/mac-eight.png)

页码来自阅读稿和 PDF 的对应关系。没有页码标记时，也可以按 ⌘2 打开 PDF，按 ⌘1 回到文字。

</details>

## 只改变灯光，结果还一样吗？

第二篇在同一条街上轮换灯光亮度，第三篇把同一段鸟鸣混入不同音量的车流声。把三篇收进同一个主题，点「对照表」，就能并排看样本量、证据类型、结果和适用范围。基础列来自书库已有的论断记录，演示书库已手工备好。

<details>
<summary><strong>展开三篇对照表 · 8 分钟、2 分钟和 12 秒分别测了什么？</strong></summary>

![Mac 主题对照表展示配对观察、随机交叉试验和录音回放校准，以及各自的效应量与原页。](docs/screens/mac-compare.png)

- **8 分钟**是六对街道之间的平均差距。照明、送货时间都不同。
- **2 分钟**是另一组街道调暗路灯后，平均晚录到鸟鸣的时间。
- **12 秒**是听音员按键时间的中位数之差。录音里的鸟在同一时刻开口。

第一篇可以写成「较亮的街道平均早八分钟录到鸟鸣」。三项比较无法把这八分钟拆成灯光和车流各自的贡献。

</details>

[**试读这三篇文章**](docs/Dawn-Notes)　·　[直接看第一篇 PDF](docs/Dawn-Notes/papers/dawn_light/pdfs/original.pdf)　·　[查看导出的 CSV](docs/Dawn-Notes/comparison.csv)

## 下次打开，从哪儿看起？

Mac 的**阅读桌**把最近阅读放在足迹下方。记得是星期三读的？点那天的柱子。只记得当时写过「先开口」？按 ⇧⌘J 搜笔记和高亮，点一条回到原段。拿不定主意读哪篇，就点「抽一篇」。

<details>
<summary><strong>查看 Mac 阅读桌 · 一周的阅读节奏、打开时段和进度</strong></summary>

![Mac 阅读桌的七天活动图、时段钟和阅读进度，使用模拟记录。](docs/screens/mac-desk.png)

足迹只保存在本机，时长按前台活动估算。可以在「阅读节奏」里关闭计时。

</details>

## 想从这句话开始听？

在 iPhone 打开阅读稿的「文本」，长按选中一句里的几个字，再点「**从这一句开始朗读**」。只看到选区时，轻点一下选中的文字。在 Mac 上右键点文字，选「从本句开始朗读」。右键点段落里的空白处，选「从本段开始朗读」。

<p align="center">
  <img src="docs/screens/iphone-library.png" width="30%" alt="iPhone 上的同一组三篇演示文献">
  <img src="docs/screens/iphone-text.png" width="30%" alt="《第一班电车之前》的双语正文">
  <img src="docs/screens/iphone-speech.png" width="30%" alt="选中 blackbird，弹出从这一句开始朗读和高亮所选菜单">
</p>
<p align="center"><sub>iPhone 模拟器 · 同一组文献，从书库到选句朗读菜单。</sub></p>

**阅读位置和朗读书签分开保存。** 两端连接同一份结构化书库、开启同步且都有对应阅读稿时，可以回到上次读的段落。直接按播放会沿用朗读书签，没有书签时可能从头开始。PDF 只同步页码，选句起读需要切到「文本」。匹配的语音缓存可以复用，缺少的片段可能需要在线合成并计费。

## 第一次试用

**这是需要自行编译的源码版。** 阅读本地 PDF、已有双语稿和这套演示材料均无需 API 密钥。生成新稿和在线朗读可能产生费用。

### Mac

需要 macOS 26 或更新版本，以及完整安装的 Xcode。在仓库根目录执行

```sh
zsh macnative/build.sh
```

脚本在本机构建和签名，自动执行安装检查，最后打印 ZIP 路径。在同一目录打开「文献阅读器 Open.app」。

- **试读截图里的文献**　解压[演示书库](https://github.com/ALPSIYH/paper-reader/releases/download/v1.3.3/Dawn-Notes.zip)，首次引导时点「选择 Paper Library…」，选中包含 `papers` 的 `Dawn-Notes` 文件夹，按提示重启。也可从「设置 → 文件与数据 → 更换书库」进入。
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

同步目录可以包含进度、高亮、笔记、PDF 批注、问答、清单、研究资料等。阅读稿和音频可按需共享。原始 PDF、单机私人导入和 API 密钥不会由此开关写入同步目录。不要把同步目录公开或放入代码仓库。合并重要资料前请先备份。

## 联网、费用与隐私

模型和语音服务由使用者自行配置。在线 OCR 可能发送页面图像，翻译、速读、朗读和问答可能发送文献内容或提问，语音输入可能发送录音。订阅刷新会访问外部站点。服务商可能留存数据并计费，请勿发送未经许可的材料。

Mac 版的付费服务需在「设置 → 通用」为本次运行开启。手机端单独管理密钥和服务设置。问答中的远程图片需主动点开，避免在查看回答时自动访问外部图片地址。

扫描件请特别核对双栏顺序、统计符号和脚注。部分全文检索与引用功能依赖 Paper Library 索引。

## 项目与许可

这是个人研究工具的源码快照，随自用需求更新，没有固定维护计划。仓库不含私人书库、付费账户或预签名的应用。

自有代码按 [MIT](LICENSE) 发布。思源宋体采用 [SIL OFL 1.1](ThirdParty/SourceHanSerif.LICENSE.txt)，OpenCC 转换字典采用 [Apache 2.0](ThirdParty/OpenCC.LICENSE.txt)。[第三方来源及改动](ThirdParty/NOTICES.txt)

---

**同系列**　[SI Journal Rank](https://github.com/ALPSIYH/journal-rank) 在搜索页看期刊分区　·　[Translate DS](https://github.com/ALPSIYH/translate-ds) 在网页上读双语原文
