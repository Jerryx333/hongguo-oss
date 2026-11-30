# 本机发布

先更新 `Configuration/Release.json` 中的版本、构建号和说明，再运行 `python3 scripts/generate_project.py`。从本目录准备对应版本的发布材料。

```sh
bash scripts/release.sh v0.1.40
python3 scripts/generate-feeds.py --tag v0.1.40 --check
```

发布需要配置本项目的 GitHub 仓库及指向该仓库的 `origin`，并确认版本标签对应已验证的源码。发布时使用 `scripts/release-publish.sh` 上传材料，然后用 `scripts/release-sync-feeds.sh` 同步清单。清单同步失败时可带 `--from-release` 从已发布的安装包恢复。源地址位于 GitHub 仓库的 `ios/distribution/`。
