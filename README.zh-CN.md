# Fast Motion Blur

[English](README.md) | 简体中文

![四分之一速度对比：无模糊、Fast Motion Blur、RSMB](docs/images/no-blur-vs-fast-motion-blur-vs-rsmb.webp)

*同一段素材，放慢到四分之一速度：从左到右是无模糊、Fast Motion Blur、RSMB（ReelSmart Motion Blur）。三份都是 Premiere Pro 导出的 120 fps 画面，只裁了中间部分；两个效果的 Blur Amount 都是 1.5（RSMB：Motion Sensitivity 70）。游戏画面来自 VALORANT（无畏契约），版权归 Riot Games 所有。*

给 Apple 芯片 Mac 上的 Adobe Premiere Pro 做的原生动态模糊效果，面向节奏很快的 FPS 游戏集锦。拖到片段上，调一个滑块就行。它用苹果 VideoToolbox 的光流估算相邻帧之间的运动，再用 Metal 在 GPU 上画出模糊。所有处理都在你自己的电脑上完成。

## 速度

导出时间只在一台 Mac 上测过：MacBook Pro，M5 Pro，48 GB；Premiere Pro 2026；2560×1440、120 fps；导出 ProRes 422 HQ；两个效果的 Blur Amount 都是 1.5（RSMB：Motion Sensitivity 70，开启 GPU）。每个时间取三次运行的中间值。

| 测试时间线 | Fast Motion Blur | RSMB |
| --- | --- | --- |
| 纯素材片段，1,600 帧（120 fps 下 13 秒） | 57 秒 | 174 秒 |
| 混合片段（变速 + Lumetri），2,057 帧 | 66 秒 | 171 秒 |

纯素材片段里两个效果每一帧都加了模糊，在我的 Mac 上快约 3 倍。

混合时间线这一行不是同等条件的比较：其中一个片段（2,057 帧中的 457 帧）在 Fast Motion Blur 上面放了“变换”效果，这些帧是原样输出、没有加模糊的（见[下文](#如果你用了变换transform效果)），而 RSMB 每一帧都加了。

其他 Mac 没有测过。内存更小的电脑不要指望达到这组数字。

## 系统要求

- Apple 芯片（M 系列）的 Mac
- macOS 15.4 或更高版本
- Adobe Premiere Pro（只在 Premiere Pro 2026 上测过）

没有 Windows 版，也不支持 Intel Mac。

## 用预编译压缩包安装

下载的插件**只做了临时（ad-hoc）签名，没有经过苹果公证**。macOS 会给下载的文件打上隔离标记，需要你自己用命令清除。请确认信任这个下载来源再操作；也可以自己从源码编译。

1. 在 [Releases 页面](https://github.com/MikeCheng1104/fast-motion-blur/releases/latest)下载 `FastMotionBlur-<version>-macOS-arm64.zip` 并解压。
2. 退出 Premiere Pro。
3. 打开“终端”，`cd` 进入解压出来的文件夹，运行：

```sh
DIR="/Library/Application Support/Adobe/Common/Plug-ins/7.0/MediaCore/FastMotionBlur"
sudo mkdir -p "$DIR"
sudo rm -rf "$DIR/FastMotionBlur.plugin"
sudo cp -R FastMotionBlur.plugin "$DIR/"
sudo xattr -dr com.apple.quarantine "$DIR/FastMotionBlur.plugin"
```

4. 启动 Premiere Pro。

## 使用方法

1. 在“效果”面板里搜索 **Fast Motion Blur**。
2. 把它拖到片段上。
3. 在“效果控件”里调 **Blur Amount**：0（关闭）到 2.0，默认 1.5。

### 如果你用了“变换”（Transform）效果

在“效果控件”里，把 Fast Motion Blur 放在“变换”（视频效果 > 扭曲 > 变换）的**上面**。如果“变换”在它上面移动、缩放或旋转了画面，这个片段就加不了模糊：预览和导出都是清晰的原画面，滑块的名字会变成 **“Put above Transform!”**。把 Fast Motion Blur 拖到“变换”上面，模糊马上就回来。Premiere 只在选中片段或修改效果时更新滑块的名字，如果名字看起来没变，重新选中一次片段即可。

Premiere 自带的“运动”（位置、缩放、旋转）不受影响，打不打关键帧都可以。Lumetri 颜色放在上面或下面都行。

## 卸载

退出 Premiere Pro，然后运行：

```sh
sudo rm -rf "/Library/Application Support/Adobe/Common/Plug-ins/7.0/MediaCore/FastMotionBlur"
```

用过这个效果的项目会提示效果缺失。

## 从源码编译

需要 Xcode（在 Xcode 27.3 上测过）和 **After Effects SDK**。SDK 要你自己从 Adobe 下载（[developer.adobe.com/after-effects](https://developer.adobe.com/after-effects/)），Adobe 的许可不允许我们把它放在仓库里。

解压 SDK，按下面的结构放进仓库：

```
sdk/
└── AfterEffectsSDK/
    └── Examples/
        ├── Headers/        （里面包含 Headers/SP/）
        ├── Resources/
        └── Util/
```

然后运行：

```sh
plugin/build.sh
scripts/plugin-install.sh out/plugin/FastMotionBlur.plugin
```

`build.sh` 把插件生成到 `out/plugin/`。安装脚本会先检查插件，它自己从不运行 `sudo`；如果插件目录还不可写，会把需要你执行的命令打印出来。卸载用 `scripts/plugin-uninstall.sh`。

测试：`swift test`（模糊引擎）、`swift test --package-path plugin/bridge`、`plugin/tests/run.sh`，以及 `plugin/tools/check_bundle.sh out/plugin/FastMotionBlur.plugin`（需要 SDK）。

## 工作原理

- 处理每一帧时，向 Premiere 要它的前一帧和后一帧。匀速变速的片段会取实际显示的前后帧；曲线变速（时间重映射）只能尽量做到准确。
- VideoToolbox 估算画面各部分的运动，Metal 沿着运动方向把每个像素拖开。
- 连续三帧都不变、又位于边缘上的像素（比如 HUD 和准星）保持清晰。
- 两帧之间的运动只计算一次，两帧共用。

`Sources/BlurEngine` 是模糊引擎，`plugin/bridge` 负责和 C++ 对接，`plugin/src` 是 Premiere 加载的效果本体，`Sources/blurtest` 可以在 Premiere 之外用引擎处理视频文件。

## 已知限制

- 只在一台 48 GB 内存的 Mac 上测过，更小的内存没有测过。内存较小时，插件会按设计减少同时处理的帧数，所以会更慢。
- 导出时内存占用高。Premiere 的峰值：用本插件约 23.5 GB，用 RSMB 约 18 GB，不加效果约 6 GB。
- 不支持调整图层。
- 用片段的“运动”属性做的动画不会产生模糊。
- “完整”分辨率下预览达不到实时。播放掉帧时，少数预览帧的模糊可能偏宽。
- 曲线变速只能尽量做到准确。
- 混合测试时间线导出了 19 次，其中 1 次有一帧没有加上模糊，原因没有查到。如果发现本该模糊的帧是清晰的，请反馈。
- 很细的物体在细节丰富的静止背景前高速移动时，拖影可能丢失（保护 HUD 的副作用）。
- 没有在 After Effects 或 Media Encoder 里测过。

## 许可与商标

MIT 许可，见 [LICENSE](LICENSE)。该许可只覆盖本项目的代码，不包括 Adobe SDK。

这是一个独立项目，与 Adobe、RE:Vision Effects、Apple、Riot Games 均无关联，也未获得它们的认可。Adobe、Premiere Pro、After Effects 是 Adobe 的商标；RSMB（ReelSmart Motion Blur）是 RE:Vision Effects 的产品。
