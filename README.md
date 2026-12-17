# AudioBridge Leaf (macOS)

AudioBridge Node 协议 v1 的 macOS 端 Leaf 实现。Windows 端作 Hub 采集分发，本程序在 Mac 上接收并播放到系统默认输出设备。

构建：GitHub Actions 的 `macos-15-intel` runner 编译并打包 dmg（Intel x86_64），产物发布在 Releases。

版本：1.5.3。内核 `src/abnd-leaf.cpp` 与外壳 `ui/main.m` 均按 SHA256 指纹校验，指纹不符即构建失败（见 `ci/build.sh` 顶部 SRC_SHA / UI_SHA）。
