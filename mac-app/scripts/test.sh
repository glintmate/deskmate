#!/usr/bin/env bash
# 运行 SoketCore 单元测试（swift-testing）。
# 只装了 Command Line Tools 时，Testing.framework 不在默认搜索路径里，需要手动指定。
set -euo pipefail
cd "$(dirname "$0")/.."

EXTRA=()
CLT_FW="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
CLT_LIB="/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
if ! xcodebuild -version >/dev/null 2>&1 && [ -d "$CLT_FW/Testing.framework" ]; then
  EXTRA=(
    -Xswiftc -F -Xswiftc "$CLT_FW"
    -Xlinker -F -Xlinker "$CLT_FW"
    -Xlinker -rpath -Xlinker "$CLT_FW"
    -Xlinker -rpath -Xlinker "$CLT_LIB"
  )
fi

swift test ${EXTRA[@]+"${EXTRA[@]}"} "$@"
