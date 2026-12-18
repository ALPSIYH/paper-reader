<p align="center"><img src="ios/Design/AppIcon-SI.png" width="82" alt=""></p>
<h1 align="center">Paper Reader · 文献阅读器</h1>
<p align="center"><strong>在 Mac 上读到一半，出门接着听。</strong></p>
<p align="center"><a href="https://github.com/ALPSIYH/paper-reader/releases/tag/v1.3.3">下载源码 1.3.3</a>　·　<a href="macnative/ReaderGuide.txt">Mac 使用说明</a>　·　<a href="docs/Development.md">编译与测试</a>　·　<a href="docs/English.md">English</a></p>

一篇论文，可以先看速读稿，再逐段对照中英文，路上换成朗读。碰到一句 *is associated with*，想知道作者凭什么这么说？切回 PDF，检查回归表，把问题写在那一行旁边。

<p align="center">
  <img src="docs/desk.png" width="30%" alt="阅读桌，最近七天的阅读足迹与最近阅读">
  <img src="docs/library.png" width="30%" alt="文献库，显示演示文献、进度和离线状态">
  <img src="docs/reading.png" width="30%" alt="同一篇演示文献的英文原文和中文译文">
</p>

<p align="center"><sub>阅读桌　·　文献库　·　双语阅读　｜　iPhone 模拟器，使用虚构文献和阅读记录</sub></p>

## 一篇论文，三种读法

| 什么时候 | 打开什么 | 可以做什么 |
| --- | --- | --- |
| 在一批新论文里挑下一篇 | 速读稿 | 先看研究问题、方法和发现，把值得精读的文章加入待读 |
| 读到一个关键论断 | 双语稿和 PDF | 逐段对照，回到原页检查引文、图表和数字，留下高亮和批注 |
| 在路上只有十分钟 | 朗读 | 选语言和声音，从一段开始听，按需跳过引用或参考文献 |

**读完一篇，再把它放回研究问题里。** 用年份、标签、方法和项目交叉筛选，把一组论文收进主题，整理综述和对照表。阅读桌保留本机的阅读足迹，最近读过的文章就在图表下面。

Mac 和 iPhone 共用 [ReaderCore](swiftcore/ReaderCore) 和 [ReaderSync](swiftcore/ReaderSync) 两个 Swift 包。连接同一份结构化书库后，可以通过个人 iCloud 同步进度、笔记和批注。也可以只在一台 Mac 上使用普通 PDF 文件夹。

## 第一次试用

**这是需要自行编译的源码版。** 先打开演示书库或导入本地 PDF，查看原文和已有双语稿无需 API 密钥。生成新稿和在线朗读可能产生费用。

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

## 两端同步

同步默认关闭。普通 PDF 文件夹适合单机阅读，**跨设备同步需要两端连接同一份结构化 Paper Library**。可查看[示例目录](ios/Resources/DemoLibrary)，每篇文献有固定目录名、题录文件和 PDF。将书库放入云盘会使其中的原文随云盘同步。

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
