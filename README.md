# 红果独立版

红果短剧的非官方客户端。iOS 版支持发现与搜索、选集、续播、本机收藏和渐进播放。

本项目基于 OOIUa 的 [hongguo-ios](https://github.com/OOIUa/hongguo-ios) 在 GPL-3.0 下分叉，由本仓库独立维护。感谢 OOIUa 和上游贡献者完成原生移植与后续维护。派生代码沿用 [GNU GPL v3.0](LICENSE)，仓库保留上游归属和提交历史。

## iOS 编译与安装

准备 macOS、完整的 Xcode 和 iOS 27.1 或更新的 SDK。构建脚本按 `ios/Configuration/Release.json` 校验 SDK。应用部署目标为 iOS 17.0。

```sh
bash ios/scripts/build-unsigned.sh
```

在 `ios/dist/` 取得无签名 IPA 和 SHA-256 校验文件。用自己的签名工具签名后安装到 iPhone。也可以执行 `python3 ios/scripts/generate_project.py`，打开 `ios/Hongguo.xcodeproj`，在 Xcode 中配置自己的签名团队并选择设备运行。

检查更新使用本项目的清单地址。首个正式版本发布前可从源码构建，软件源暂无安装包。

## 安卓规划

安卓移植处于规划阶段。参见[安卓计划](android/README.md)和[接口与播放说明](docs/protocol-and-playback.md)。

## 版权与使用

本项目是独立维护的非官方客户端，与红果短剧及其运营方无隶属关系。第三方商标、剧集及其他媒体的权利归各权利人所有，源码的 GPL-3.0 许可仅适用于其授权范围。请在服务条款和适用法律允许的范围内使用。
