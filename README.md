<p align="center"><img src="app/Icon/Preview-purple.png" width="120" alt=""></p>
<h1 align="center">Shallot</h1>
<p align="center">iPad 上的 3D 打印切片软件 · A 3D printing slicer for iPad</p>

Shallot 把 [Bambu Studio](https://github.com/bambulab/BambuStudio) 的开源切片内核搬到 iPad 上，界面重新设计，手指、鼠标和键盘都能用。切片全部在 iPad 本机完成。

> 独立项目，与 Bambu Lab（拓竹科技）没有关联，也未获其认可。Bambu Lab、Bambu Studio 和 MakerWorld 是各自所有者的商标，这里只用来说明兼容的设备和服务。

**In English:** Shallot brings the open source slicing core of Bambu Studio to iPadOS 26 with a new interface for touch, mouse and keyboard. It slices on the device, prints to Bambu Lab printers over the local network and opens models from MakerWorld. The interface is available in English, German, French, Spanish, Japanese, Korean and Chinese. It is an independent project, not affiliated with or endorsed by Bambu Lab. Licensed under the GNU AGPL v3.

![切片页](docs/images/prepare.png)
![预览](docs/images/preview.png)

## 功能

- **导入** STL、OBJ、3MF，也能从「文件」App 或 MakerWorld 打开；所选模型可以导出为 STL
- **编辑**：移动、旋转、缩放、放平、镜像、复制、组合与拆分、自动摆放、多盘、撤销；逐件打印时显示每个模型的避让范围
- **绘制**：手动支撑、接缝、多色，画笔或油漆桶
- **参数**：Bambu Studio 的全部官方预设和工艺、耗材、打印机参数，可按对象单独设置
- **预览**：和编辑是同一个画面，按层查看刀路、时间和耗材用量
- **打印**：局域网直接发送，自动匹配 AMS 料盘，余量可能不够时提醒；型号或喷嘴不一致时拒绝发送
- **设备页**：状态、摄像头、温度、AMS
- **语言**：简体中文、繁體中文、English、日本語、한국어、Deutsch、Français、Español，跟随系统，也可以在系统设置里单独选
- **入门**：首次启动有引导，还有一份用示例模型实际操作的教程
- **诊断日志**：在帮助菜单里，只存在本机，由你决定要不要分享；访问码、序列号和地址会遮掉

还没有：云打印、账号里的预设同步、打印中途跳过对象、STEP 导入。

## 安装

需要 iPadOS 26 或更新的 iPad。发布页里的 IPA 没有签名，要用 AltStore、Sideloadly 之类的工具以自己的 Apple 账号签名安装。目前没有上架 App Store。

局域网打印需要打印机开启局域网模式和开发者模式。第一次请打小件，并在旁边看着第一层。真机上确认过的项目见 [清单](docs/device-checklist.md)。

## 从源码构建

在 Linux 上构建，不需要 Mac。需要 clang、lld、llvm、cmake、ninja、make、python3、git、curl、rsync、zip、unzip，以及 [xtool](https://github.com/xtool-org/xtool)（按它的说明用 Xcode 27 的安装包运行一次 `xtool setup`）。

```sh
core/fetch-upstream.sh        # 下载 Bambu Studio 02.09.02.62 并打补丁
core/build-deps.sh ios        # 依赖库
core/build-core.sh ios        # 切片内核
scripts/build-app.sh          # app；加 --simulator 是模拟器版
scripts/package-ipa.sh        # 未签名的 IPA
```

下载和编译的内容都在 `build/`，约 5 GB；用环境变量 `SHALLOT_BUILD` 可以放到别处。前三步只需要做一次。

### 测试

同一套引擎可以在本机编译成命令行程序，不经过 iPad：

```sh
core/build-deps.sh host && core/build-core.sh host
tests/build-session.sh
build/session-test "$PWD/build/resources" /tmp/shallot add:tests/fixtures/cube20.stl slice:0:/tmp/cube.gcode state
tests/check-slicing.sh        # 每个样例切两次，结果必须一致
```

升级内核后请再跑一遍带内存检查的版本：`core/build-core.sh host asan && tests/build-session.sh asan && KIND=asan tests/check-slicing.sh`。

`tests/fake-printer.py` 假扮一台 P1S，用来测试连接。`simulator/` 里是 Linux 上操作 iPad 模拟器的脚本。

### 翻译

代码里直接写中文，中文原文就是键。其他语言在 `app/Languages/<语言>.lproj/Localizable.strings`。`scripts/check-languages.py` 会列出缺少、多余和占位符不一致的条目，构建时也会检查。切片参数和切片器消息用的是 Bambu Studio 自带的翻译，构建时从它的 `.po` 文件里取。

除中文外，界面文字目前都是 AI 翻译，还没有母语者校对。欢迎指正，直接改对应的 `Localizable.strings` 就行。要加一种语言：新建一个 `.lproj` 文件夹，把 `en.lproj` 里的两个文件复制过去翻译。

*Translations other than Chinese were made by AI and have not been reviewed by native speakers yet. Corrections are welcome: edit `app/Languages/<language>.lproj/Localizable.strings`, or copy `en.lproj` to add a language.*

## 结构

| 位置 | 内容 |
|---|---|
| `app/Sources/SliceEngine` | C++ 引擎层，`slice_engine.h` 是唯一入口：一个文档会话，用 JSON 命令操作 |
| `app/Sources/Shallot/Document` | 文档状态 |
| `…/Viewport` | Metal 视图：相机、手柄、拾取、模型和刀路 |
| `…/Workspace` | 切片页 |
| `…/Help` | 首次启动的引导、操作指南、示例教程 |
| `…/Printer` | 局域网通信：MQTT、FTPS、摄像头 |
| `…/MakerWorld` | 模型库 |
| `app/Languages` | 界面翻译 |
| `core` | 内核的补丁和构建脚本 |

几点约定：

- 切片和预览是同一页的两种状态，相机和盘面不变。
- 3D 视图一直持有键盘焦点。否则接了硬件键盘时，系统会遍历所有参数列表找焦点，界面会停好几秒。
- 菜单栏里同一个快捷键出现两次，UIKit 会在启动时抛异常，见 `Menus.swift`。
- 打印机访问码存在钥匙串里，不写进日志和代码。

## 协议

Copyright © 2026 lyu-gd 与 Shallot 贡献者

[GNU AGPL 第 3 版](LICENSE)，没有任何担保。内核来自 Bambu Studio（Bambu Lab）、PrusaSlicer（Prusa Research）和 Slic3r（Alessandro Ranellucci 与贡献者），都是 AGPL 第 3 版；我们对它的改动在 `core/bambustudio.patch`。`SettingsRules.cpp` 移植自 Bambu Studio 的 `ConfigManipulation.cpp`。第三方组件及其协议列在 app 的「关于」页。

## 致谢

- **lyu-gd**：产品设计、测试与维护
- **DeepSeek**：内核的 iOS 移植、局域网通信、摄像头
- **Claude**：引擎接口、界面与交互、MakerWorld

最重要的部分来自 Slic3r、PrusaSlicer 和 Bambu Studio 多年来的贡献者。
