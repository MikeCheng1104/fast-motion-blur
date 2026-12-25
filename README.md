# Fast Motion Blur

English | [简体中文](README.zh-CN.md)

![Quarter-speed comparison: no blur, Fast Motion Blur, RSMB](docs/images/no-blur-vs-fast-motion-blur-vs-rsmb.webp)

*The same clip played at quarter speed: no blur, Fast Motion Blur, RSMB (ReelSmart Motion Blur). All three are Premiere Pro exports of a 120 fps recording, cropped to the middle of the picture; both effects at Blur Amount 1.5 (RSMB: Motion Sensitivity 70). Game footage: VALORANT, property of Riot Games.*

A native motion blur effect for Adobe Premiere Pro on Apple Silicon Macs, made for fast FPS montages. You drag it onto a clip and set one slider. It estimates motion between neighbouring frames with Apple's VideoToolbox optical flow and draws the blur on the GPU with Metal. Everything runs on your Mac.

## Speed

Export times measured on one Mac: MacBook Pro, M5 Pro, 48 GB; Premiere Pro 2026; 2560×1440 at 120 fps; ProRes 422 HQ export; both effects at Blur Amount 1.5 (RSMB: Motion Sensitivity 70, GPU on). Each time is the middle one of three runs.

| Test timeline | Fast Motion Blur | RSMB |
| --- | --- | --- |
| Plain clips, 1,600 frames (13 s at 120 fps) | 57 s | 174 s |
| Mixed clips (speed change, Lumetri), 2,057 frames | 66 s | 171 s |

On plain clips, where both effects blur every frame, that is about 3 times faster on my Mac.

The mixed row is not a like-for-like comparison: one of its clips (457 of the 2,057 frames) has a Transform effect above Fast Motion Blur, so those frames are passed through without blur (see [below](#if-you-use-the-transform-effect)), while RSMB blurred every frame.

Other Macs were not measured. Do not expect these numbers on a Mac with less memory.

## Requirements

- A Mac with Apple Silicon
- macOS 15.4 or newer
- Adobe Premiere Pro (tested with Premiere Pro 2026 only)

There is no Windows or Intel Mac version.

## Install from the prebuilt zip

The download is **ad-hoc signed and not notarized by Apple**. macOS marks downloaded files as quarantined, so you have to clear that mark yourself. Only do this if you trust the download; you can also build from source.

1. Download `FastMotionBlur-<version>-macOS-arm64.zip` from the [Releases page](https://github.com/MikeCheng1104/fast-motion-blur/releases/latest) and unzip it.
2. Quit Premiere Pro.
3. In Terminal, `cd` into the unzipped folder and run:

```sh
DIR="/Library/Application Support/Adobe/Common/Plug-ins/7.0/MediaCore/FastMotionBlur"
sudo mkdir -p "$DIR"
sudo rm -rf "$DIR/FastMotionBlur.plugin"
sudo cp -R FastMotionBlur.plugin "$DIR/"
sudo xattr -dr com.apple.quarantine "$DIR/FastMotionBlur.plugin"
```

4. Start Premiere Pro.

## How to use

1. In the Effects panel, search for **Fast Motion Blur**.
2. Drag it onto a clip.
3. In Effect Controls, set **Blur Amount** from 0 (off) to 2.0. The default is 1.5.

### If you use the Transform effect

Put Fast Motion Blur **above** Transform (Video Effects > Distort > Transform) in Effect Controls. If Transform moves, scales or rotates the picture above Fast Motion Blur, the clip cannot be blurred: it is shown and exported sharp, and the slider's name changes to **"Put above Transform!"**. Drag Fast Motion Blur above Transform and the blur is back at once. Premiere updates the slider's name only when you select a clip or edit its effects, so select the clip again if the name looks out of date.

Premiere's own Motion settings (Position, Scale, Rotation) are not affected, keyframed or not. Lumetri Color works above or below.

## Uninstall

Quit Premiere Pro, then:

```sh
sudo rm -rf "/Library/Application Support/Adobe/Common/Plug-ins/7.0/MediaCore/FastMotionBlur"
```

Projects that used the effect will report it as missing.

## Build from source

You need Xcode (tested with Xcode 27.3) and the **After Effects SDK**, which you download from Adobe yourself ([developer.adobe.com/after-effects](https://developer.adobe.com/after-effects/)). Adobe's licence does not allow it to be shipped here.

Unzip the SDK and place it so that the repository looks like this:

```
sdk/
└── AfterEffectsSDK/
    └── Examples/
        ├── Headers/        (with Headers/SP/ inside)
        ├── Resources/
        └── Util/
```

Then:

```sh
plugin/build.sh
scripts/plugin-install.sh out/plugin/FastMotionBlur.plugin
```

`build.sh` writes the bundle to `out/plugin/`. The install script checks it first, never runs `sudo` itself, and prints the command to run if the plug-in folder is not writable yet. `scripts/plugin-uninstall.sh` removes the effect.

Tests: `swift test` (blur engine), `swift test --package-path plugin/bridge`, `plugin/tests/run.sh`, and `plugin/tools/check_bundle.sh out/plugin/FastMotionBlur.plugin` (needs the SDK).

## How it works

- For each frame the effect asks Premiere for the frames before and after it. On clips with a constant speed change it asks for the frames that are actually shown; on speed ramps this is best effort.
- VideoToolbox estimates how each part of the picture moved. A Metal step smears every pixel along that motion.
- Pixels that stay the same across three frames and sit on an edge, such as a HUD or crosshair, are kept sharp.
- The motion between two frames is computed once and shared by both.

`Sources/BlurEngine` is the blur engine, `plugin/bridge` connects it to C++, `plugin/src` is the effect Premiere loads, and `Sources/blurtest` runs the engine on a video file outside Premiere.

## Known limits

- Tested on one Mac with 48 GB of memory. Nothing was measured with less. The effect works on fewer frames at once on smaller Macs (by design), so it will be slower there.
- Memory during export is high. Premiere peaked at about 23.5 GB with this effect, about 18 GB with RSMB and about 6 GB with no effect.
- Adjustment layers are not supported.
- Movement you animate with the clip's Motion settings is not blurred.
- Preview playback at Full size is not real time. While playback drops frames, a few preview frames can get a wider blur.
- Speed ramps are best effort.
- In 1 of 19 exports of the mixed test timeline one frame came out unblurred. The cause was not found. Please report any frame that looks sharp when it should not.
- A very thin object moving very fast over a detailed still background could lose its trail (a side effect of keeping the HUD sharp).
- Not tested in After Effects or Media Encoder.

## Licence and trademarks

MIT, see [LICENSE](LICENSE). The licence covers this project's code, not the Adobe SDK.

This is an independent project. It is not affiliated with or endorsed by Adobe, RE:Vision Effects, Apple or Riot Games. Adobe, Premiere Pro and After Effects are trademarks of Adobe. RSMB (ReelSmart Motion Blur) is a product of RE:Vision Effects.
