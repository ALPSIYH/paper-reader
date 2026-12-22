# 从源码构建

[返回首页](../README.md)

本次快照基于 1.4.0，Mac 构建号 163，iOS 构建号 44。在 Apple Silicon Mac、macOS 26.6.2 和 Xcode 27.3 下检查。下面的命令均在仓库根目录执行。

## 目录和依赖

| 目录 | 作用 |
| --- | --- |
| [macnative](../macnative) | macOS 窗口、阅读器、资料目录保护与构建脚本 |
| [ios](../ios) | iPhone 和 iPad 应用、WebKit 阅读界面、演示书库 |
| [ReaderCore](../swiftcore/ReaderCore) | 书库、阅读稿、PDF 处理、语音、研究和本地存储 |
| [ReaderSync](../swiftcore/ReaderSync) | 增量记录、冲突合并、离线重放和文件同步 |

保持这三个顶层源码目录的相对位置。Swift 包使用本地路径，手机工程还引用 Mac 端的 DeskLedger.swift。应用运行时不要求旧版 Python 后端。iOS 的网页阅读脚本和提示词已经随包提供，部分源码注释和生成清单仍会提到早期开发工具。此快照不含旧转换器、开发者本机部署脚本和个人书库。

## Mac

```sh
zsh macnative/build.sh
```

脚本构建 Release，使用本地临时签名，核对签名并以临时书库执行 `--verify-install`，随后打包并生成 SHA-256 校验值。它不执行公证或上传。编译缓存位于 `~/Library/Caches/PaperReader-Open-build`。也可自选一个新的输出目录，例如

```sh
zsh macnative/build.sh "$HOME/Desktop/PaperReader-$(date +%Y%m%d-%H%M%S)"
```

安装检查会导入程序生成的 PDF，检查题录、检索、批注和备份等流程。它不能验证在线模型实际返回的内容。

## iOS

```sh
open ios/PaperReader.xcodeproj
```

工程包含 PaperReader 和 PaperReader-Demo 两个 scheme。建议在模拟器上单独试用演示模式。仅编译模拟器版本时，可用

```sh
xcodebuild -project ios/PaperReader.xcodeproj -scheme PaperReader-Demo \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO build
```

若修改了源文件列表，可运行 `python3 ios/tools/project.py` 重新生成工程。脚本会保留本机的签名选择。公开提交前应检查差异，剔除个人签名信息。

## 收件箱

两端共享 [期刊检索](../swiftcore/ReaderCore/Sources/ReaderCore/Core/JournalFetch.swift)、[补查顺序](../swiftcore/ReaderCore/Sources/ReaderCore/Core/JournalSupplement.swift)和 [RSS 解析](../swiftcore/ReaderCore/Sources/ReaderCore/Core/JournalRSS.swift)。[刊源目录](../swiftcore/ReaderCore/Sources/ReaderCore/Core/JournalAbstractRoutes.swift)只保存公开的期刊标识和摘要订阅地址。用户自行添加订阅。目录外的期刊可以按 DOI 查询元数据。

查询进度和失败记录留在发起更新的设备上。开启同步后，文献题录、已核验的摘要、初筛决定和项目关联可以跨设备传递。两端都应更新到同一版本。手动更新会检查部分缺失摘要，单独补查可处理更多历史记录。

## 离线回归检查

```sh
swift test --package-path swiftcore/ReaderSync --build-system native
swift test --package-path swiftcore/ReaderCore --build-system native
swift test --package-path macnative --build-system native
zsh ios/Tests/run_library_tests.zsh
bash ios/tools/test_mobile_sync.sh
bash ios/tools/test_mobile_research.sh
```

默认跳过需要联网的期刊实测和个人 iCloud 读写测试。移动端脚本使用临时目录和合成数据，覆盖文献筛选、同步重放、双向离线编辑、批注和项目记录。安装演示中的阅读足迹来自模拟器生成的样例记录。

这些结果不代表已经在你的设备、云盘或模型服务上完成验证。当前工具链会提示部分返回值未使用、Swift 语言模式覆盖和构建选项弃用。若新版本的 Swift 移除了 `--build-system native`，需要调整测试命令和依赖构建目录的脚本。
