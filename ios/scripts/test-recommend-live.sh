#!/bin/bash
# 编译并运行书城推荐实网实验。依赖 Xcode 和 macOS。
set -euo pipefail
if [[ $# != 2 || "$1" != "--live" || ( "$2" != "compare" && "$2" != "personalize" ) ]]; then
  echo '用法：ios/scripts/test-recommend-live.sh --live compare|personalize' >&2
  exit 2
fi
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-recommend-live.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT
profile_dir="${HONGGUO_RECOMMEND_PROFILES:-$HOME/Library/Application Support/Hongguo/RecommendationExperiment}"
umask 077
mkdir -p "$profile_dir"
profile_dir="$(cd "$profile_dir" && pwd)"
if ! mkdir "$profile_dir/.running" 2>/dev/null; then
  echo '同一档案目录已有实验锁，请先核对运行状态。' >&2
  exit 1
fi
trap 'rmdir "$profile_dir/.running"; rm -rf "$work_dir"' EXIT
cd "$project_dir"
xcrun swiftc -swift-version 5 -O -j 2 \
  Sources/Core/Models.swift Sources/Core/HGCrypto.swift Sources/Networking/*.swift Sources/Media/*.swift \
  Tests/LiveRecommendationExperiment.swift -lz -o "$work_dir/recommend-live"
"$work_dir/recommend-live" "$@" "$project_dir/Sources/Networking" "$profile_dir" "$work_dir"
