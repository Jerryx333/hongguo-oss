#!/bin/bash
set -euo pipefail
if [[ "${1:-}" != "--live" ]]; then
  echo "Run with --live to read one anonymous episode and verify progressive decoding."
  exit 2
fi
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-progressive-live.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
cd "$project_dir"
if [[ "${2:-}" == "--feed" ]]; then
  if [[ $# != 3 ]]; then
    echo '用法：scripts/test-progressive-live.sh --live --feed <专用模拟器 UDID>' >&2
    exit 2
  fi
  export TEST_RUNNER_HONGGUO_LIVE_FEED=1
  result_bundle="${HONGGUO_FEED_RESULT:-$test_dir/Feed.xcresult}"
  xcodebuild -project Hongguo-QA.xcodeproj -scheme HongguoQA \
    -destination "platform=iOS Simulator,id=$3" -derivedDataPath "$test_dir/DerivedData" \
    -resultBundlePath "$result_bundle" -jobs 2 -parallel-testing-enabled NO \
    -only-testing:HongguoQATests/LiveProgressiveSmoke/testFeed \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY='' test | tee "$test_dir/feed.log"
  for dwell in 3.0 1.0; do
    if [[ "$(awk -v dwell="feed_dwell_s=$dwell" '$1 == dwell {n++} END {print n+0}' "$test_dir/feed.log")" != 10 ]]; then
      echo "推荐流停留 ${dwell} 秒组未输出十部结果。" >&2
      exit 1
    fi
  done
  exit 0
fi
if [[ "${2:-}" == "--switches" ]]; then
  if [[ $# != 3 ]]; then
    echo '用法：scripts/test-progressive-live.sh --live --switches <专用模拟器 UDID>' >&2
    exit 2
  fi
  export TEST_RUNNER_HONGGUO_LIVE_SWITCHES=1
  result_bundle="${HONGGUO_SWITCH_RESULT:-$test_dir/Switches.xcresult}"
  xcodebuild -project Hongguo-QA.xcodeproj -scheme HongguoQA \
    -destination "platform=iOS Simulator,id=$3" -derivedDataPath "$test_dir/DerivedData" \
    -resultBundlePath "$result_bundle" -jobs 2 -parallel-testing-enabled NO \
    -only-testing:HongguoQATests/LiveProgressiveSmoke/testSwitches \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY='' test | tee "$test_dir/switches.log"
  if [[ "$(awk '/^switch_after_s=.*mode=/{n++} END {print n+0}' "$test_dir/switches.log")" != 4 ]]; then
    echo '切集自测未输出四组结果。' >&2
    exit 1
  fi
  exit 0
fi
xcrun swiftc -swift-version 5 -O -suppress-warnings \
  Sources/Core/Models.swift Sources/Core/HGCrypto.swift Sources/Networking/*.swift Sources/Media/*.swift \
  Tests/LiveProgressiveSmoke.swift -lz -o "$test_dir/progressive-live"
"$test_dir/progressive-live" "$@" "$project_dir/Sources/Networking"
