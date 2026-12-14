<p align="center">
  <img src="docs/icon-256.png" width="128" height="128" alt="epicz 图标">
</p>

# epicz

[English](README.md) · 简体中文

epicz 是一款原生 macOS 看图软件，可以浏览、挑选和导出 Finder 文件夹与 Mac 系统照片图库里的照片。

[下载 epicz 1.0.71](https://github.com/kains2866/epicz/releases/download/epicz-v1.0.71/epicz-1.0.71-arm64-development.dmg) · [发布说明](https://github.com/kains2866/epicz/releases/tag/epicz-v1.0.71) · [提交问题](https://github.com/kains2866/epicz/issues)

## 安装

此 DMG 适用于运行 macOS 13 或更高版本的 Apple 芯片 Mac。登录有私有仓库访问权限的 GitHub 账号，打开 DMG，把 **epicz** 拖入「应用程序」。

1.0.71 使用 Apple Development 证书签名，尚未经过 Apple 公证。如果首次启动时 macOS 提示无法验证开发者，先尝试打开一次，再前往「系统设置 → 隐私与安全性」点按「仍要打开」并确认。[Apple 安装说明](https://support.apple.com/zh-cn/102445)

把照片或文件夹拖进窗口，或使用「文件 → 打开」，即可开始浏览。也可以在设置里将 epicz 设为常见图片格式的默认看图软件。要浏览「照片」里的相簿，请选择「文件 → 打开系统照片图库」。

## 照片工作流

| 功能 | 用法 |
| --- | --- |
| 连拍挑片 | 在清理模式查看相似照片。系统图库结合拍摄时间和画面相似度分组，标出推荐帧、闭眼和模糊候选。没有拍摄时间时按邻近照片找相似项。 |
| 按星级复制 | 在「照片 → 按星级分到子文件夹」预览当前列表。唯一配对的 RAW/JPEG 取较高星级，整组无星时跳过。复制到常用目录时，可在确认框勾选归属明确的 `.dop` 和 `.pp3`。 |
| 清理前核对 | 在「工具」选择未标记、未评星或多选以外的照片，核对文件名和评级后再移入废纸篓。仅支持本地可写的 APFS/HFS 卷，保留多选、隐藏、配对和无法核实的项目。按 `⌘Z` 可恢复最近一批。 |
| 管理文件夹项目 | 在「窗口 → 工作台」添加目录，设置分组、颜色和状态。进度按已标记或已评星的照片去重计算。在查看器编辑后刷新统计，目录离线或被替换时手动重新定位。 |
| 分享实况 | 选中一张实况照片，选择「文件 → 分享完整实况照片」。原生分享不可用时，可另行确认是否分享两个文件。文件可能包含位置和声音。 |
| 调整实况曝光 | 在系统图库中选择「显示 → 编辑实况照片」，预览 −2 至 +2 EV 的效果再保存。还原会移除全部编辑，恢复原始照片和视频。 |
| 对比交付成片 | 选择「文件 → 常用文件夹 → 修图前后对比」及交付目录。以当前照片为原片，匹配同主名或带修图后缀的成片。找不到唯一匹配时手动选择成片。 |
| 批量送入编辑器 | 按 `⌘E` 发送选区。JPEG 有唯一配对时优先使用 RAW，存在歧义时使用所选文件。去重后超过 20 项会先询问。 |
| 快速应用导出预设 | 在导出面板按 `⌥⌘1` 到 `⌥⌘9`，按菜单顺序应用预设，导出前仍需确认目的地。 |
| 复制原件到常用文件夹 | 浏览 Finder 文件夹时，选择「文件 → 常用文件夹 → 添加常用文件夹…」。点选已保存的目录，核对路径和数量后复制当前项或胶片条多选项。合并配对与已识别的附属文件一并复制，重名自动编号。移出常用列表只会移除快捷入口。磁盘离线时请重新连接，目录迁移后请重新添加。 |
| 检查人眼对焦 | 在文件夹或系统照片图库中查看静态照片时，按 `E` 放大到双眼之间，再按一次恢复原视图。多人照片优先选择能识别双眼的最大人脸。识别只在本机使用当前画面。如果 `E` 已分配给其他操作，可选「照片 → 放大到眼睛」或在设置中改键。 |
| 按文件名清单挑图 | 在文件夹中选择「照片 → 按文件名清单挑图…」，粘贴文件名或完整尾号，例如 `IMG_0021.JPG, 0042`。保留开头的零。只匹配当前列表中的照片，跳过有多个候选的条目，合并显示的 RAW/JPEG 只计一次。核对预览后选中照片，即可沿用现有导出操作。 |
| 翻页和缩放 | 在大图上滚动鼠标滚轮切换照片，按住 `⌘` 滚动缩放。触控板手势沿用原有设置。也可以用左右方向键翻页。 |
| 按内容或文字找图 | 按 `⌘F`，选择「全部」「内容」或「文字」，搜索当前文件夹中符合筛选条件的照片。开启 RAW＋JPG 合并时，只搜索当前显示的成员。内容搜索识别常见类别，文字搜索使用本机 OCR。清空搜索后恢复原来的浏览视图。 |
| 并排对比 2–9 张照片 | 在文件夹或系统照片图库的缩略图栏多选后按 `⌥C`，按顺序对比最多 9 张。用「照片 → 对比 2–9」或 `⌃⌘2` 到 `⌃⌘9` 指定格数。`C`、`⇧C` 默认打开两格、四格。按 `Tab` 切换当前格，`⇧L` 切换同步缩放和拖动，`Esc` 退出。 |
| 对比修图前后 | 按 `B`，用分割线或透明度对照。epicz 会在同目录下匹配带 `-edited`、`_edited`、`-编辑` 或 `_编辑` 后缀的唯一成片。找不到唯一匹配时，可以手动选择两张图。 |
| RAW＋JPG 合并展示 | 打开「照片 → 合并显示 JPG 和 RAW」，同目录、同主文件名且唯一配对的照片会合为一项。浏览时默认显示 JPG，按 `V` 切换两个文件。 |
| 导入 LUT 和保存滤镜 | 按 `⇧F` 导入 `.cube` 3D LUT、调整强度并保存命名滤镜预设。支持 17、33、64、65 级文件。 |
| 复用导出预设 | 单选或多选照片后，打开「文件 → 导出预设…」。预设可保存格式、质量、尺寸、色彩空间、元数据选项、边框、水印和 LUT。导出前由用户确认目的地。 |

- **挑片和质检。** 支持星级评分、颜色标签和 `P` 键标记。清理模式（`⇧⌘K`）可检查重复、连拍相似、闭眼或模糊的照片。按 `I` 查看照片信息。
- **自定义快捷键。** 在「设置 → 快捷键」中改键；合并显示和导出预设也可以单独绑定。主图和胶片条的右键菜单可进入照片工作流。
- **切换界面语言。** 在「设置 → 通用」选择「跟随系统」或 14 种界面语言之一，退出并重新打开 epicz 后生效。

## 数据与隐私

照片搜索通过 Apple Vision 在本机完成分类和 OCR。文件夹和系统照片图库的识别文字和内容分类保存在本机索引中。可以在「设置 → 通用 → 搜索索引保留」选择保留期限，默认从上次打开该文件夹或图库起保留 30 天。选择「不存储索引」会把现有索引移到废纸篓。索引不记录搜索词、历史记录或照片像素。照片不会上传用于识别。

RAW＋JPG 合并只改变列表中的展示方式。已有的 `Flipic` Finder 标签继续用于识别挑片标记。

应用使用独立的 Bundle ID `io.github.kains2866.epicz` 存放应用数据和偏好。发布包没有预设更新检查、反馈或崩溃报告服务器。

## 从源码构建

从源码构建需要包含 macOS 26 SDK 或更高版本的 Swift 工具链，例如 Xcode 26 或更新版本。应用使用 Swift 和 AppKit，部署目标为 macOS 13 或更高版本。

```bash
git clone https://github.com/kains2866/epicz.git
cd epicz
bash build.sh
open build/epicz.app
bash scripts/test_app_identity.sh build/epicz.app
```

安装 XcodeGen 后，可运行 `xcodegen generate` 从 `project.yml` 生成 Xcode 工程。`swift build` 可编译开发用可执行文件。持有 Developer ID 证书和 Apple 公证凭据时，可用 `scripts/build_devid.sh` 打包，配置见 [`scripts/devid.env.example`](scripts/devid.env.example)。单独运行 `bash scripts/release_preflight.sh` 可在不具备签名凭据时构建通用 Release 应用并检查包内容。

### 运行图库回归测试

在安装了 Swift 工具链和 Python 3 的 macOS 上运行 `bash scripts/run_photos_regression.sh`。脚本串行执行 SwiftPM 测试、隔离 Debug 应用内的图库与查看器自测，以及打包检查，并打印日志和夹具所在的临时目录。原生导出面板测试需要为测试运行环境授予辅助功能访问权限。

媒体测试默认使用仓库同级 `assets/photos-library-acceptance` 中的 `independent-video.mp4`、`LIVE_0001.jpg`、`LIVE_0001.mov` 和 `pair.dng`。在 Git 关联工作树中，脚本也会到主检出目录旁查找夹具。可用 `--fixtures /path/to/fixtures` 指定独立媒体样本目录。脚本会拒绝解析后位于 Photos 图库包内的文件。用 `--list` 查看可运行的测试名称，也可指定名称只运行部分测试。单项失败后脚本继续运行，最后列出失败项并以状态码 1 退出。

用 `swift test --filter EpiczLUTCoreTests` 运行 LUT 解析、渲染和预设存储测试。回归脚本中的对应入口是 `lut-core`。用 `epicz-lut-viewer-test` 验证 AppKit 查看器和导出路径中的渲染。

用 `swift test --filter PhotoSearchIndexCoreTests` 验证搜索索引持久化、保留期限和 Photos 删除同步。回归脚本中的对应入口是 `photo-search-index`。`epicz-photo-search-test` 覆盖文件夹搜索、图库搜索和 OCR 的集成行为。

用 `swift test --filter LibraryPicksCoreTests` 验证图库本地挑片、颜色标签、评分和筛选规则。回归脚本中的对应入口是 `library-picks-core`。

用 `library-batch-core` 验证批量任务取消与交付校验，用 `photokit-protocol-core` 验证资源标识与摘要，用 `export-preset-core` 验证导出预设存储。`epicz-export-preset-test` 在隔离应用中覆盖预设面板与批量导出。

`packaging` 套件运行 `scripts/release_preflight.sh` 构建并检查通用 Release 应用，再在隔离目录中启动成品、打开测试图片并确认查看器窗口和清晰图出现。需要 macOS 图形会话。macOS CI 运行 SwiftPM 测试和这项打包检查，并保存日志与 XCTest 报告。

## 鸣谢

感谢原作者 **xmasdong** 开发 [Flipic Lens](https://github.com/xmasdong/flipic) 并开放源码，为 epicz 提供了基础。沿用的图标以 Wikimedia Commons 上一张采用 CC0 授权的阳朔山形照片为参考。

epicz 按 [MIT 许可证](LICENSE) 分发。仓库和构建出的应用均保留原版权声明与许可证。
