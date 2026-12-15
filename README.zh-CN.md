<p align="center">
  <img src="docs/icon-256.png" width="128" height="128" alt="epicz · 镜中暮色">
</p>

# epicz

[English](README.md) · 简体中文

**epicz 是一款为 Mac 设计的看图和选片工具。** 照片放在移动硬盘里，直接打开 Finder 文件夹就能挑片。平时用「照片」管理相簿，也可以从 epicz 进入系统照片图库。

一组连拍里，可以把几张相近的画面并排放大，看清哪一张对焦最准。等修好的照片回来，再把原片和成片叠在一起，拖动分割线看差别。

[下载 macOS 版 1.0.73](https://github.com/kains2866/epicz/releases/download/epicz-v1.0.73/epicz-1.0.73-universal-development.dmg) · [查看版本说明和校验值](https://github.com/kains2866/epicz/releases/tag/epicz-v1.0.73) · [反馈问题](https://github.com/kains2866/epicz/issues)

## 第一次打开

支持 macOS 13 及以上版本，Apple 芯片和 Intel 机型使用同一个安装包。打开 DMG，把 **epicz** 拖进「应用程序」。

1.0.73 使用 Apple Development 证书签名，尚未经过 Apple 公证。如果首次启动被系统拦截，请先核实下载来源，再到「系统设置 → 隐私与安全性」选择「仍要打开」。[Apple 的说明](https://support.apple.com/zh-cn/102445)

把一张照片或整个文件夹拖进窗口，按 `←`、`→` 翻页。鼠标滚轮默认翻页，按住 `⌘` 滚动可以缩放。想从相簿开始，在启动页选择「打开系统照片图库」。

## 从一组照片里挑出几张

1. **先过一遍。** 看到值得再看的照片就按 `P`，需要分级时再加星或颜色标签。按 `I` 查看拍摄信息。一次拍摄分散在多个目录时，按 `⌥⌘B` 打开工作台，分别记录各目录的选片进度。
2. **把相似的放在一起看。** 在缩略图栏选中 2 至 9 张照片，按 `⌥C` 并排显示。按 `⇧L` 同步缩放和移动，方便比较同一处细节。按 `Esc` 回到单张，查看人像时按 `E` 放大到双眼，再按一次回到原来的视野。
3. **核对要留下的文件。** 相机同时记录了 JPG 和 RAW，可以在「照片」菜单打开「合并显示 JPG 和 RAW」。同目录下能唯一配对的文件会显示为一项，按 `V` 在两者之间切换。磁盘上仍保留两个文件。

按 `⇧⌘K` 打开或关闭清理模式，检查重复照片、相似连拍、闭眼或模糊的画面。在文件夹中，移入废纸篓前请核对文件名和星级。在系统照片图库中，此快捷键打开只读的「复查照片质量」，检查当前相簿或搜索结果的前 2,000 项，只读取本地可用的图像。

## 找照片、修图和交付

| 手头的任务 | 在 epicz 里怎么做 |
| --- | --- |
| 只记得画面里的招牌 | 按 `⌘F`，选「文字」输入招牌上的字。想按画面类别找，切到「内容」。 |
| 收到一串选片编号 | 在文件夹里打开「照片 → 按文件名清单挑图…」，粘贴 `IMG_0021.JPG, 0042` 这样的清单。保留编号开头的零，预览匹配结果后再选中。 |
| 把选中的原片交给修图软件 | 按 `⌘E`。如果选中的 JPEG 有唯一配对的 RAW，epicz 会优先打开 RAW。 |
| 检查修图前后差异 | 按 `B`。同目录里的 `IMG_0021.jpg` 和 `IMG_0021-edited.jpg` 可以自动配对。找不到唯一对应项时，可手动指定两张照片。 |
| 经常要交付相同规格的照片 | 在「文件 → 导出预设…」保存尺寸、格式、色彩空间、水印和滤镜等设置。下次在导出面板按 `⌥⌘1` 至 `⌥⌘9` 选用预设，再确认输出位置。 |
| 想保留原件和随附文件 | 在「文件 → 常用文件夹」添加目标目录，再选择它来复制照片。确认时可一并带上能识别归属的配对文件和附属文件。 |

以上是默认按键。按 `⌘/` 可以查看和改键，也可以在「设置 → 使用指南」里按功能名搜索。界面支持 14 种语言。

## 在系统照片图库里编辑

查看静态照片时，按 `⇧F` 导入 `.cube` 滤镜并调整强度。试色时可以来回翻看，图库里的照片仍保持原样。选定效果后，点「应用到当前照片」，还可以继续旋转、裁剪或拉直。

| 想保留什么 | 选择 | 结果 |
| --- | --- | --- |
| 当前照片的新版本 | 保存 | 更新图库中的这张照片。再次打开时，如果基图和滤镜校验通过，可以接着调整参数。 |
| 原来的照片和成片各一张 | 另存为新照片 | 在图库中新增一张 JPEG，效果已经写入画面，无法逐项撤销。 |
| 一份发给别人的文件 | 导出到文件… | 把当前效果写到磁盘，保留编辑草稿，图库里的版本不变。 |

使用默认快捷键时，编辑静态照片按 `⌘S` 保存，按 `⌥⌘S` 导出副本。浏览时按 `⌘S` 打开导出面板。按 `⌘Z` 撤销已应用的调整，按 `⇧⌘Z` 重做。如果编辑期间图库中的照片发生变化，仍有访问权限时可将草稿导出到文件。

**「放弃修改」只丢弃本次未保存的操作。「恢复图库原片」会移除所有已保存的编辑，包括其他应用做过的修改。** 从图库分享或拷贝时，使用的是已保存的版本。

实况照片有独立的曝光调整入口。用「文件 → 分享完整实况照片」时，若系统无法整组分享，可以确认后分别发送静态照片和视频。两份文件可能包含位置或声音。

## 哪些数据会留在 Mac 上

epicz 调用 Apple Vision 在本机识别画面和文字，无需上传照片。为方便下次搜索，本地索引会保存识别出的文字和分类，不保存照片像素、搜索词或搜索历史。

索引默认从上次打开相应文件夹或图库起保留 30 天。在「设置 → 通用 → 搜索索引保留」中选择「不存储索引」，已有索引会移到废纸篓。1.0.73 未预设更新检查、反馈或崩溃报告服务器。

## 开发与验证

epicz 使用 Swift 和 AppKit。运行应用需要 macOS 13 或更新版本，编译则需要带 macOS 26 SDK 或更新 SDK 的工具链，例如 Xcode 26。

```bash
git clone https://github.com/kains2866/epicz.git
cd epicz
bash build.sh
bash scripts/test_app_identity.sh build/epicz.app
open build/epicz.app
```

<details>
<summary>开发构建、回归测试和打包</summary>

用 `swift build` 编译调试程序。习惯使用 Xcode 的开发者可以安装 XcodeGen，运行 `xcodegen generate` 从 [project.yml](project.yml) 生成工程。

```bash
swift test
bash scripts/run_photos_regression.sh --list
bash scripts/run_photos_regression.sh lut-core photo-search-index library-picks-core
bash scripts/run_photos_regression.sh --fixtures /path/to/fixtures
```

回归脚本需要 Python 3。指定套件名可单独验证某项功能，省略套件名会依次运行核心测试、隔离环境中的应用自测和打包检查。日志路径会打印在终端。原生导出面板测试需要给测试运行程序授予辅助功能权限。

媒体样本包括 `independent-video.mp4`、`LIVE_0001.jpg`、`LIVE_0001.mov` 和 `pair.dng`。默认目录为 `../assets/photos-library-acceptance`，关联工作树也会查找主仓库旁的同名目录。请使用独立副本，脚本会拒绝读取「照片」图库包内的样本。

运行 `bash scripts/release_preflight.sh` 可构建通用 Release 包并检查内容。`bash scripts/run_photos_regression.sh packaging` 还会启动应用，确认窗口和测试图片正常显示，需要图形会话。正式签名和公证使用 [build_devid.sh](scripts/build_devid.sh)，凭据配置见[示例](scripts/devid.env.example)。

图标「镜中暮色」的 [1024 × 1024 母版](scripts/icon/epicz-lens.png) 随源码提供。安装 uv 后，在 macOS 上运行 `uv run scripts/icon/make_icon.py` 可重新生成应用和文档图标。

</details>

## 项目来源与许可

epicz 在 **[xmasdong](https://github.com/xmasdong)** 开源的 **[Flipic Lens](https://github.com/xmasdong/flipic)** 基础上独立开发和维护。感谢原作者提供的图像浏览器实现。

原项目版权 © 2026 xmasdong。epicz 沿用 [MIT 许可证](LICENSE)，源码和应用包均保留原版权声明及许可全文。
